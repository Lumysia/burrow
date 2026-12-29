import BurrowCore
import Foundation
import Synchronization

final class GuestVoice: VoiceLine {
    private struct State {
        var line: MediaLine?
        var seats: [MediaSeat] = []
        var isMuted = false
        var isEnded = false
    }

    private let room: RoomID
    private let timing: LiveTiming
    private let dial: @Sendable () async -> (any LinkChannel)?
    private let device: @Sendable (UInt16) -> PeerDevice?
    private let blocks: @Sendable (PeerDevice) -> Bool
    private let inbox = VoiceInbox()
    private let state = Mutex(State())
    private let answers: AsyncStream<Result<Void, BurrowError>>
    private let answer: AsyncStream<Result<Void, BurrowError>>.Continuation
    private let running = Mutex<Task<Void, Never>?>(nil)

    init(room: RoomID, timing: LiveTiming, dial: @escaping @Sendable () async -> (any LinkChannel)?, device: @escaping @Sendable (UInt16) -> PeerDevice?, blocks: @escaping @Sendable (PeerDevice) -> Bool) {
        self.room = room
        self.timing = timing
        self.dial = dial
        self.device = device
        self.blocks = blocks
        (answers, answer) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(1))
    }

    var people: AsyncStream<[VoicePerson]> { inbox.people.updates }
    var packets: AsyncStream<VoicePacket> { inbox.packets }

    func start() async throws(BurrowError) {
        running.withLock { $0 = Task { await run() } }
        let late = Task { [answer, timing] in
            try await Task.sleep(for: timing.answer)
            answer.yield(.failure(.unreachable))
        }
        defer { late.cancel() }
        var first = answers.makeAsyncIterator()
        guard let answered = await first.next() else {
            end()
            throw .unreachable
        }
        do { try answered.get() } catch {
            end()
            throw error
        }
    }

    func send(_ frame: VoiceFrame) {
        guard frame.bytes.count <= VoiceFrame.payloadLimit, let line = state.withLock({ $0.isMuted ? nil : $0.line }) else { return }
        try? line.channel.sendDatagram(frame.datagram(from: RoomFrame.host))
    }

    func setMuted(_ muted: Bool) {
        state.withLock { state in
            guard state.isMuted != muted else { return }
            state.isMuted = muted
            state.line?.post(.muted(muted))
        }
    }

    func leave() async {
        end()
    }

    func end() {
        let line = state.withLock { state in
            state.isEnded = true
            defer { state.line = nil }
            return state.line
        }
        running.withLock { $0?.cancel() }
        line?.finish()
        answer.finish()
        inbox.finish()
    }

    func showPeople() {
        let seats = state.withLock { $0.seats }
        inbox.people.show(seats.compactMap { seat in
            device(seat.slot).map { VoicePerson(peer: $0, isMuted: seat.muted, isSilenced: seat.silenced) }
        })
    }

    private func run() async {
        var pause = timing.firstRetry
        while !Task.isCancelled {
            if let channel = await dial(), await talk(on: channel) { pause = timing.firstRetry }
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: pause)
            pause = min(pause * 2, timing.longestRetry)
        }
    }

    private func talk(on channel: any LinkChannel) async -> Bool {
        let isMuted = state.withLock { $0.isMuted }
        guard let hello = try? Wire.encode(MediaFrame.hello(version: MediaFrame.version, place: .room(room), muted: isMuted)),
              (try? await channel.send(hello)) != nil
        else {
            await channel.close()
            return false
        }
        let line = MediaLine(channel)
        let isOpen = state.withLock { state in
            guard !state.isEnded else { return false }
            state.line = line
            if state.isMuted != isMuted { line.post(.muted(state.isMuted)) }
            return true
        }
        defer {
            line.finish()
            state.withLock { if $0.line === line { $0.line = nil } }
        }
        guard isOpen else { return false }
        let hearing = Task { [weak self] in
            for await datagram in channel.datagrams { self?.hear(datagram) }
        }
        defer { hearing.cancel() }
        var isIn = false
        do {
            for try await bytes in channel.messages {
                switch try? Wire.decode(MediaFrame.self, from: bytes, limit: MediaFrame.maximumBytes) {
                case .people(let seats) where seats.count <= RoomFrame.seats:
                    isIn = true
                    state.withLock { $0.seats = seats }
                    showPeople()
                    answer.yield(.success(()))
                case .refused:
                    answer.yield(.failure(.notAllowed))
                    end()
                default:
                    break
                }
            }
        } catch {}
        return isIn
    }

    private func hear(_ datagram: Data) {
        guard let (slot, frame) = VoiceFrame.split(datagram), state.withLock({ $0.seats.contains { $0.slot == slot && !$0.silenced } }), let speaker = device(slot), !blocks(speaker) else { return }
        inbox.deliver(VoicePacket(from: speaker, frame: frame))
    }
}
