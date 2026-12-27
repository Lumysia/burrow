import BurrowCore
import Foundation
import Synchronization

package struct LiveTiming: Sendable {
    package let grace: Duration
    package let answer: Duration
    package let firstRetry: Duration
    package let longestRetry: Duration
    package let listing: Duration
    package let patience: Duration

    package init(grace: Duration = .seconds(60), answer: Duration = .seconds(10), firstRetry: Duration = .milliseconds(250), longestRetry: Duration = .seconds(4), listing: Duration = .seconds(20), patience: Duration = .seconds(20)) {
        self.grace = grace
        self.answer = answer
        self.firstRetry = firstRetry
        self.longestRetry = longestRetry
        self.listing = listing
        self.patience = patience
    }
}

package actor LiveSession {
    static let ackEvery = 16
    static let ackBytes = 1 << 20
    static let window = LiveFrame.maximumBytes + ackBytes

    package enum Outcome: Sendable {
        case accepted
        case refused
        case full
        case lost
    }

    enum Phase {
        case opening(CheckedContinuation<Outcome, Never>)
        case resuming(CheckedContinuation<Outcome, Never>)
        case live
    }

    struct Attachment {
        let generation: Int
        let writer: FrameWriter
        var phase: Phase
        let forwarders: [Task<Void, Never>]
    }

    nonisolated let id: Data
    nonisolated let peer: PeerDevice
    nonisolated let purpose: LivePurpose
    nonisolated let datagrams: AsyncStream<Data>
    nonisolated let paths: AsyncStream<[NetworkPath]>
    private nonisolated let live = Mutex<(channel: (any Channel)?, closed: Bool)>((nil, false))
    private nonisolated let arrived: AsyncThrowingStream<Data, any Error>
    private let inbox: AsyncThrowingStream<Data, any Error>.Continuation
    private let datagramInbox: AsyncStream<Data>.Continuation
    private let pathUpdates: AsyncStream<[NetworkPath]>.Continuation
    private let dial: (@Sendable () async -> (any Channel)?)?
    private let timing: LiveTiming
    private let patience: Duration?
    private let ended: @Sendable (LiveSession) async -> Void
    private var attachment: Attachment?
    private var generation = 0
    private var sent: UInt64 = 0
    private var acked: UInt64 = 0
    private var unacked: [UInt64: Data] = [:]
    private var unackedBytes = 0
    private var freedBytes = 0
    private var received: UInt64 = 0
    private var read: UInt64 = 0
    private var unreadBytes = 0
    private var sinceAck = 0
    private var sinceAckBytes = 0
    private var roomWaiters: [CheckedContinuation<Void, Never>] = []
    private var closingWaiters: [CheckedContinuation<Void, Never>] = []
    private var stall: Task<Void, Never>?
    private var grace: Task<Void, Never>?
    private var redialing: Task<Void, Never>?
    private var closed = false

    package init(id: Data, peer: PeerDevice, purpose: LivePurpose, timing: LiveTiming, patience: Duration? = nil, dial: (@Sendable () async -> (any Channel)?)?, ended: @escaping @Sendable (LiveSession) async -> Void) {
        self.id = id
        self.peer = peer
        self.purpose = purpose
        self.timing = timing
        self.patience = patience
        self.dial = dial
        self.ended = ended
        (arrived, inbox) = AsyncThrowingStream.makeStream()
        (datagrams, datagramInbox) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
        (paths, pathUpdates) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    nonisolated var messages: AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { [arrived, self] in
            for try await message in arrived {
                await took(Self.cost(message))
                return message
            }
            return nil
        }
    }

    nonisolated var isClosed: Bool { live.withLock { $0.closed } }

    static func cost(_ message: Data) -> Int { message.count + LiveFrame.overhead }

    package static func read(_ channel: any Channel, bound: (LiveSession, Int)?, bind: (@Sendable (LiveFrame) async -> (LiveSession, Int)?)?) async {
        var bound = bound
        do {
            for try await bytes in channel.messages {
                guard let frame = try? Wire.decode(LiveFrame.self, from: bytes, limit: bound == nil ? LiveFrame.openingBytes : LiveFrame.maximumBytes) else { break }
                if let (session, generation) = bound {
                    await session.handle(frame, generation: generation)
                    continue
                }
                guard let bind, let next = await bind(frame) else { break }
                bound = next
            }
        } catch {}
        if let (session, generation) = bound { await session.lost(generation) } else { await channel.close() }
    }

    package func open(on channel: any Channel) async -> Outcome {
        let generation = attach(channel, reading: true)
        let outcome = await withCheckedContinuation { answer in
            attachment?.phase = .opening(answer)
            attachment?.writer.post(.open(id: id, purpose: purpose))
            deadline(generation)
        }
        if outcome != .accepted { await finish(error: nil) }
        return outcome
    }

    package func accept(on channel: any Channel) async -> Int {
        let generation = attach(channel, reading: false)
        attachment?.writer.post(.opened)
        goLive(peerReceived: 0)
        resumeClosing()
        return generation
    }

    package func resume(on channel: any Channel, peerReceived: UInt64) async -> Int? {
        guard !closed else { return nil }
        let generation = attach(channel, reading: false)
        attachment?.writer.post(.resumed(received: read))
        goLive(peerReceived: peerReceived)
        return generation
    }

    package func handle(_ frame: LiveFrame, generation: Int) async {
        guard let attachment, attachment.generation == generation else { return }
        switch (frame, attachment.phase) {
        case (.opened, .opening(let answer)):
            goLive(peerReceived: 0)
            answer.resume(returning: .accepted)
        case (.resumed(let theirs), .resuming(let answer)):
            goLive(peerReceived: theirs)
            answer.resume(returning: .accepted)
        case (.refused, .opening(let answer)), (.refused, .resuming(let answer)):
            detach()
            await attachment.writer.finish()
            answer.resume(returning: .refused)
        case (.full, .opening(let answer)):
            detach()
            await attachment.writer.finish()
            answer.resume(returning: .full)
        case (.message(let sequence, let bytes), .live):
            guard sequence == received + 1 else {
                if sequence > received { await lost(generation) }
                return
            }
            unreadBytes += Self.cost(bytes)
            guard unreadBytes <= Self.window else { return await finish(error: ChannelError.closed) }
            received = sequence
            if case .terminated = inbox.yield(bytes) { took(Self.cost(bytes)) }
        case (.datagram(let bytes), .live):
            datagramInbox.yield(bytes)
        case (.received(let through), .live):
            trim(through)
        case (.end, _):
            await finish(error: nil)
        default:
            break
        }
    }

    package func lost(_ generation: Int) async {
        guard let attachment, attachment.generation == generation, !closed else { return }
        detach()
        await attachment.writer.finish()
        switch attachment.phase {
        case .opening(let answer):
            return answer.resume(returning: .lost)
        case .resuming(let answer):
            return answer.resume(returning: .lost)
        case .live:
            break
        }
        pathUpdates.yield([])
        if patience != nil, !roomWaiters.isEmpty { return await finish(error: ChannelError.closed) }
        if grace == nil {
            grace = Task { [weak self, timing] in
                try? await Task.sleep(for: timing.grace)
                guard !Task.isCancelled else { return }
                await self?.finish(error: ChannelError.closed)
            }
        }
        if dial != nil, redialing == nil {
            redialing = Task { [weak self] in await self?.redial() }
        }
    }

    package func send(_ message: Data) async throws(ChannelError) {
        guard message.count <= LiveFrame.messageLimit else { throw .tooLarge(limit: LiveFrame.messageLimit) }
        let cost = Self.cost(message)
        while !closed, unackedBytes + cost > Self.window {
            guard await isWorthWaiting() else { break }
            await withCheckedContinuation { roomWaiters.append($0) }
        }
        guard !closed else { throw .closed }
        sent += 1
        unacked[sent] = message
        unackedBytes += cost
        guard let attachment, case .live = attachment.phase else { return }
        attachment.writer.post(.message(sent, message))
    }

    private func isWorthWaiting() async -> Bool {
        guard let patience else { return true }
        guard attachment != nil else {
            await finish(error: ChannelError.closed)
            return false
        }
        guard stall == nil else { return true }
        freedBytes = 0
        stall = Task { [weak self] in
            repeat { try? await Task.sleep(for: patience) } while await self?.keepsUp() == true
        }
        return true
    }

    private func keepsUp() async -> Bool {
        guard !closed, unackedBytes > Self.window / 2 else {
            stall = nil
            return false
        }
        guard freedBytes >= Self.ackBytes else {
            await finish(error: ChannelError.closed)
            return false
        }
        freedBytes = 0
        return true
    }

    private func took(_ bytes: Int) {
        read += 1
        unreadBytes -= bytes
        sinceAck += 1
        sinceAckBytes += bytes
        guard sinceAck >= Self.ackEvery || sinceAckBytes >= Self.ackBytes, let attachment, case .live = attachment.phase else { return }
        sinceAck = 0
        sinceAckBytes = 0
        attachment.writer.post(.received(read))
    }

    package nonisolated func sendDatagram(_ datagram: Data) throws(ChannelError) {
        guard datagram.count <= LiveFrame.datagramLimit else { throw .tooLarge(limit: LiveFrame.datagramLimit) }
        let (channel, closed) = live.withLock { ($0.channel, $0.closed) }
        guard !closed else { throw .closed }
        guard let channel else { return }
        do {
            try channel.sendDatagram(datagram)
        } catch .tooLarge {
            Task { await self.carry(datagram) }
        } catch {}
    }

    package func close() async {
        if !closed, dial == nil, generation == 0 { await withCheckedContinuation { closingWaiters.append($0) } }
        guard !closed else { return }
        if let attachment, case .live = attachment.phase {
            let farewell = Task { [timing] in
                try await Task.sleep(for: timing.answer)
                await abandon()
            }
            await attachment.writer.write(.end)
            farewell.cancel()
        }
        await finish(error: nil)
    }

    func abandon() async {
        await finish(error: nil)
    }

    private func resumeClosing() {
        for waiter in closingWaiters { waiter.resume() }
        closingWaiters = []
    }

    private func carry(_ datagram: Data) {
        guard let attachment, case .live = attachment.phase else { return }
        attachment.writer.offer(.datagram(datagram))
    }

    private func attach(_ channel: any Channel, reading: Bool) -> Int {
        if let old = attachment {
            for task in old.forwarders { task.cancel() }
            Task { await old.writer.finish() }
        }
        generation += 1
        let datagramInbox = datagramInbox
        let pathUpdates = pathUpdates
        let forwarders = [
            Task {
                for await datagram in channel.datagrams { datagramInbox.yield(datagram) }
            },
            Task {
                for await paths in channel.paths { pathUpdates.yield(paths) }
            },
        ]
        attachment = Attachment(generation: generation, writer: FrameWriter(channel), phase: .live, forwarders: forwarders)
        live.withLock { $0.channel = nil }
        if reading {
            let bound = (self, generation)
            Task { await Self.read(channel, bound: bound, bind: nil) }
        }
        return generation
    }

    private func goLive(peerReceived: UInt64) {
        guard var attachment else { return }
        attachment.phase = .live
        self.attachment = attachment
        grace?.cancel()
        grace = nil
        trim(peerReceived)
        for sequence in acked..<sent {
            if let bytes = unacked[sequence + 1] { attachment.writer.post(.message(sequence + 1, bytes)) }
        }
        live.withLock { $0.channel = attachment.writer.channel }
    }

    private func detach() {
        guard let attachment else { return }
        for task in attachment.forwarders { task.cancel() }
        self.attachment = nil
        live.withLock { $0.channel = nil }
    }

    private func trim(_ through: UInt64) {
        guard through > acked else { return }
        let end = min(through, sent)
        for sequence in acked..<end {
            guard let bytes = unacked.removeValue(forKey: sequence + 1) else { continue }
            unackedBytes -= Self.cost(bytes)
            freedBytes += Self.cost(bytes)
        }
        acked = end
        let waiters = roomWaiters
        roomWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func deadline(_ generation: Int) {
        Task { [weak self, timing] in
            try? await Task.sleep(for: timing.answer)
            await self?.timedOut(generation)
        }
    }

    private func timedOut(_ generation: Int) async {
        guard let attachment, attachment.generation == generation else { return }
        switch attachment.phase {
        case .opening, .resuming: await lost(generation)
        case .live: break
        }
    }

    private func redial() async {
        var wait = timing.firstRetry
        while !closed, grace != nil {
            if let dial, let channel = await dial(), !closed {
                let generation = attach(channel, reading: true)
                let outcome = await withCheckedContinuation { answer in
                    attachment?.phase = .resuming(answer)
                    attachment?.writer.post(.resume(id: id, received: read))
                    deadline(generation)
                }
                switch outcome {
                case .accepted:
                    redialing = nil
                    return
                case .refused, .full:
                    redialing = nil
                    return await finish(error: ChannelError.closed)
                case .lost:
                    break
                }
            }
            try? await Task.sleep(for: wait)
            wait = min(wait * 2, timing.longestRetry)
        }
        redialing = nil
    }

    private func finish(error: (any Error)?) async {
        guard !closed else { return }
        closed = true
        live.withLock { $0 = (nil, true) }
        grace?.cancel()
        redialing?.cancel()
        stall?.cancel()
        if let attachment {
            if case .opening(let answer) = attachment.phase { answer.resume(returning: .lost) }
            if case .resuming(let answer) = attachment.phase { answer.resume(returning: .lost) }
            for task in attachment.forwarders { task.cancel() }
            await attachment.writer.finish()
        }
        attachment = nil
        if let error { inbox.finish(throwing: error) } else { inbox.finish() }
        datagramInbox.finish()
        pathUpdates.finish()
        for waiter in roomWaiters { waiter.resume() }
        roomWaiters = []
        resumeClosing()
        await ended(self)
    }
}
