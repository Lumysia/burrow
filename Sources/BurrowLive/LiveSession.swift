import BurrowCore
import Foundation
import Synchronization

package struct LiveTiming: Sendable {
    package let grace: Duration
    package let answer: Duration
    package let firstRetry: Duration
    package let longestRetry: Duration
    package let listing: Duration

    package init(grace: Duration = .seconds(60), answer: Duration = .seconds(10), firstRetry: Duration = .milliseconds(250), longestRetry: Duration = .seconds(4), listing: Duration = .seconds(20)) {
        self.grace = grace
        self.answer = answer
        self.firstRetry = firstRetry
        self.longestRetry = longestRetry
        self.listing = listing
    }
}

package actor LiveSession {
    static let ackEvery = 16
    static let ackBytes = 1 << 20
    static let unackedBytes = LiveFrame.messageLimit + ackBytes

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
    nonisolated let messages: AsyncThrowingStream<Data, any Error>
    nonisolated let paths: AsyncStream<[NetworkPath]>
    private nonisolated let live = Mutex<(channel: (any Channel)?, closed: Bool)>((nil, false))
    private let inbox: AsyncThrowingStream<Data, any Error>.Continuation
    private let datagramInbox: AsyncStream<Data>.Continuation
    private let pathUpdates: AsyncStream<[NetworkPath]>.Continuation
    private let dial: (@Sendable () async -> (any Channel)?)?
    private let timing: LiveTiming
    private let ended: @Sendable (LiveSession) async -> Void
    private var attachment: Attachment?
    private var generation = 0
    private var sent: UInt64 = 0
    private var unacked: [(sequence: UInt64, bytes: Data)] = []
    private var received: UInt64 = 0
    private var sinceAck = 0
    private var sinceAckBytes = 0
    private var roomWaiters: [CheckedContinuation<Void, Never>] = []
    private var grace: Task<Void, Never>?
    private var redialing: Task<Void, Never>?
    private var closed = false

    package init(id: Data, peer: PeerDevice, purpose: LivePurpose, timing: LiveTiming, dial: (@Sendable () async -> (any Channel)?)?, ended: @escaping @Sendable (LiveSession) async -> Void) {
        self.id = id
        self.peer = peer
        self.purpose = purpose
        self.timing = timing
        self.dial = dial
        self.ended = ended
        (messages, inbox) = AsyncThrowingStream.makeStream()
        (datagrams, datagramInbox) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
        (paths, pathUpdates) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    package static func read(_ channel: any Channel, bound: (LiveSession, Int)?, bind: (@Sendable (LiveFrame) async -> (LiveSession, Int)?)?) async {
        var bound = bound
        do {
            for try await bytes in channel.messages {
                guard let frame = try? Wire.decode(LiveFrame.self, from: bytes, limit: LiveFrame.maximumBytes) else { break }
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
        return generation
    }

    package func resume(on channel: any Channel, peerReceived: UInt64) async -> Int? {
        guard !closed else { return nil }
        let generation = attach(channel, reading: false)
        attachment?.writer.post(.resumed(received: received))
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
            received = sequence
            inbox.yield(bytes)
            sinceAck += 1
            sinceAckBytes += bytes.count
            if sinceAck >= Self.ackEvery || sinceAckBytes >= Self.ackBytes {
                sinceAck = 0
                sinceAckBytes = 0
                attachment.writer.post(.received(received))
            }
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
        while !closed, unacked.reduce(0, { $0 + $1.bytes.count }) + message.count > Self.unackedBytes {
            await withCheckedContinuation { roomWaiters.append($0) }
        }
        guard !closed else { throw .closed }
        sent += 1
        unacked.append((sent, message))
        guard let attachment, case .live = attachment.phase else { return }
        await attachment.writer.write(.message(sent, message))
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
        guard !closed else { return }
        if let attachment, case .live = attachment.phase { await attachment.writer.write(.end) }
        await finish(error: nil)
    }

    private func carry(_ datagram: Data) {
        guard let attachment, case .live = attachment.phase else { return }
        attachment.writer.post(.datagram(datagram))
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
        for (sequence, bytes) in unacked { attachment.writer.post(.message(sequence, bytes)) }
        live.withLock { $0.channel = attachment.writer.channel }
    }

    private func detach() {
        guard let attachment else { return }
        for task in attachment.forwarders { task.cancel() }
        self.attachment = nil
        live.withLock { $0.channel = nil }
    }

    private func trim(_ through: UInt64) {
        guard let first = unacked.first, first.sequence <= through else { return }
        unacked.removeAll { $0.sequence <= through }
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
                    attachment?.writer.post(.resume(id: id, received: received))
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
        await ended(self)
    }
}
