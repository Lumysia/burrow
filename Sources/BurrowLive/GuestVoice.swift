import BurrowCore
import Foundation
import Synchronization

final class GuestVoice: VoiceLine {
    private struct State {
        var line: MediaLine?
        var seats: [MediaSeat] = []
        var sharers: [UInt16: PeerDevice] = [:]
        var isMuted = false
        var isEnded = false
    }

    private let room: RoomID
    private let timing: LiveTiming
    private let dial: @Sendable () async -> MediaLine?
    private let device: @Sendable (UInt16) -> PeerDevice?
    private let blocks: @Sendable (PeerDevice) -> Bool
    private let inbox = VoiceInbox()
    private let desk: ShareDesk
    private let state = Mutex(State())
    private let answers: AsyncStream<Result<Void, BurrowError>>
    private let answer: AsyncStream<Result<Void, BurrowError>>.Continuation
    private let running = Mutex<Task<Void, Never>?>(nil)

    init(room: RoomID, timing: LiveTiming, dial: @escaping @Sendable () async -> MediaLine?, device: @escaping @Sendable (UInt16) -> PeerDevice?, blocks: @escaping @Sendable (PeerDevice) -> Bool) {
        self.room = room
        self.timing = timing
        self.dial = dial
        self.device = device
        self.blocks = blocks
        desk = ShareDesk(blocks: blocks)
        (answers, answer) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(1))
    }

    var people: AsyncStream<[VoicePerson]> { inbox.people.updates }
    var packets: AsyncStream<VoicePacket> { inbox.packets }
    var shares: AsyncStream<[GameShare]> { desk.shares }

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

    func share(_ details: Data) throws(BurrowError) -> any ShareLine {
        try desk.share(details)
    }

    func watch(_ sharer: PeerDevice) -> any WatchedShare {
        desk.watch(sharer)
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
        desk.finish()
        running.withLock { $0?.cancel() }
        line?.finish()
        answer.finish()
        inbox.finish()
    }

    func showPeople() {
        let (seats, line) = state.withLock { ($0.seats, $0.line) }
        let present = seats.compactMap { seat in device(seat.slot).map { (peer: $0, slot: seat.slot) } }
        let routes = line.map { line in present.map { ($0.peer, ShareRoute(line: line, slot: $0.slot)) } } ?? []
        desk.update(present: present.map(\.peer), routes: Dictionary(routes) { _, last in last })
        inbox.people.show(seats.compactMap { seat in
            device(seat.slot).map { VoicePerson(peer: $0, isMuted: seat.muted, isSilenced: seat.silenced) }
        })
    }

    private func run() async {
        var pause = timing.firstRetry
        while !Task.isCancelled {
            if let line = await dial(), await talk(on: line) { pause = timing.firstRetry }
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: pause)
            pause = min(pause * 2, timing.longestRetry)
        }
    }

    private func talk(on line: MediaLine) async -> Bool {
        let channel = line.channel
        let isMuted = state.withLock { $0.isMuted }
        guard let hello = try? Wire.encode(MediaFrame.hello(version: MediaFrame.version, place: .room(room), muted: isMuted)),
              (try? await channel.send(hello)) != nil
        else {
            line.finish()
            return false
        }
        let isOpen = state.withLock { state in
            guard !state.isEnded else { return false }
            state.line = line
            if state.isMuted != isMuted { line.post(.muted(state.isMuted)) }
            return true
        }
        defer {
            line.finish()
            state.withLock { if $0.line === line { $0.line = nil } }
            showPeople()
        }
        guard isOpen else { return false }
        let hearing = line.hear { [weak self] in
            self?.hear($0)
        } pictures: { [weak self] picture in
            guard let self, let sharer = device(Track.slot(of: picture)) else { return }
            desk.take(picture: picture, from: sharer)
        }
        defer { for task in hearing { task.cancel() } }
        var isIn = false
        do {
            for try await bytes in channel.messages {
                switch try? Wire.decode(MediaFrame.self, from: bytes, limit: MediaFrame.maximumBytes) {
                case .people(let seats) where seats.count <= RoomFrame.seats:
                    isIn = true
                    state.withLock { $0.seats = seats }
                    showPeople()
                    answer.yield(.success(()))
                case .share(let slot, let note):
                    if let peer = sharer(at: slot, saying: note) { desk.take(note, from: peer) }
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

    private func sharer(at slot: UInt16, saying note: ShareNote) -> PeerDevice? {
        let seated = device(slot)
        return state.withLock { state in
            switch note {
            case .offered: state.sharers[slot] = seated
            case .ended: return state.sharers.removeValue(forKey: slot) ?? seated
            case .watch, .refresh, .pad: break
            }
            return seated
        }
    }

    private func hear(_ datagram: Data) {
        if let track = Track(of: datagram), track != .voice, let peer = device(Track.slot(of: datagram)) { desk.take(datagram: datagram, from: peer) }
        guard let (slot, frame) = VoiceFrame.split(datagram), state.withLock({ $0.seats.contains { $0.slot == slot && !$0.silenced } }), let speaker = device(slot), !blocks(speaker) else { return }
        inbox.deliver(VoicePacket(from: speaker, frame: frame))
    }
}
