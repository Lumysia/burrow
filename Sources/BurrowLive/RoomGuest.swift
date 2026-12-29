import BurrowCore
import Foundation
import Synchronization

package final class RoomGuest: JoinedRoom {
    private struct State {
        var seats: [RoomSeat] = []
        var disconnected = false
        var end: RoomEnd?
        var finished = false
        var seated = false
        var waiters: [CheckedContinuation<RoomEnd, Never>] = []
        var arrivals: [CheckedContinuation<Bool, Never>] = []
        var voice: GuestVoice?
    }

    package let id: RoomID
    package let host: PeerDevice
    private let session: LiveSession
    private let channels: LiveChannels
    private let inbox = RoomInbox()
    private let state = Mutex(State())
    private let gone: @Sendable () async -> Void

    init(room: RoomID, host: PeerDevice, session: LiveSession, channels: LiveChannels, gone: @escaping @Sendable () async -> Void = {}) {
        id = room
        self.host = host
        self.session = session
        self.channels = channels
        self.gone = gone
        inbox.show([RoomMember(peer: host, isHost: true)])
        Task { [weak self] in
            var lost = false
            do {
                for try await bytes in session.messages {
                    guard let frame = try? Wire.decode(RoomFrame.self, from: bytes, limit: LiveFrame.maximumBytes) else { continue }
                    await self?.handle(frame)
                }
            } catch {
                lost = true
            }
            await self?.finish(lost ? .unreachable : .closed)
        }
        Task { [weak self] in
            for await datagram in session.datagrams {
                guard let self, let (slot, payload) = RoomFrame.split(datagram), let sender = device(at: slot) else { continue }
                inbox.deliver(datagram: RoomPacket(from: sender, bytes: payload))
            }
        }
        Task { [weak self] in
            for await paths in session.paths { self?.connected(!paths.isEmpty) }
            self?.inbox.recheck()
        }
    }

    static func join(_ content: RoomTicketContent, with ticket: RoomTicket, through channels: LiveChannels, gone: @escaping @Sendable () async -> Void = {}) async throws(BurrowError) -> RoomGuest {
        let session: LiveSession
        do {
            session = try await channels.session(to: content.host, for: .room(ticket: ticket.bytes))
        } catch {
            await gone()
            throw error
        }
        let guest = RoomGuest(room: content.room, host: content.host, session: session, channels: channels, gone: gone)
        let seated = await withTaskCancellationHandler { () async -> Result<Void, BurrowError> in
            do throws(BurrowError) {
                try await guest.seated()
                return .success(())
            } catch {
                return .failure(error)
            }
        } onCancel: {
            Task { await guest.leave() }
        }
        try seated.get()
        return guest
    }

    package var members: AsyncStream<[RoomMember]> { inbox.members }
    package var messages: AsyncStream<RoomPacket> { inbox.messages }
    package var datagrams: AsyncStream<RoomPacket> { inbox.datagrams }

    package func send(_ message: Data, to recipient: RoomRecipient) async throws(ChannelError) {
        guard message.count <= RoomFrame.messageLimit else { throw .tooLarge(limit: RoomFrame.messageLimit) }
        guard let slot = try slot(of: recipient), let frame = try? Wire.encode(RoomFrame.say(slot: slot, bytes: message)) else { return }
        try await session.send(frame)
    }

    package func sendDatagram(_ datagram: Data, to recipient: RoomRecipient) throws(ChannelError) {
        guard datagram.count <= RoomFrame.datagramLimit else { throw .tooLarge(limit: RoomFrame.datagramLimit) }
        guard let slot = try slot(of: recipient) else { return }
        try session.sendDatagram(RoomFrame.datagram(datagram, slot: slot))
    }

    package func block(_ member: PeerDevice) async {
        inbox.block(member)
    }

    package func joinVoice() async throws(BurrowError) -> any VoiceLine {
        let (channels, host, inbox) = (channels, host, inbox)
        let voice = GuestVoice(room: id, timing: channels.timing) {
            await channels.media(to: host)
        } device: { [weak self] slot in
            self?.device(at: slot)
        } blocks: { inbox.blocks($0) }
        let (isOpen, replaced) = state.withLock { state in
            guard !state.finished else { return (false, nil as GuestVoice?) }
            defer { state.voice = voice }
            return (true, state.voice)
        }
        guard isOpen else { throw .unreachable }
        replaced?.end()
        try await voice.start()
        return voice
    }

    package func leave() async {
        state.withLock { $0.end = $0.end ?? .left }
        await session.close()
    }

    func seated() async throws(BurrowError) {
        let seated = await withCheckedContinuation { arrival in
            let known = state.withLock { state -> Bool? in
                if state.seated || state.finished { return state.seated }
                state.arrivals.append(arrival)
                return nil
            }
            if let known { arrival.resume(returning: known) }
        }
        guard !seated else { return }
        throw await ended() == .removed ? .notAllowed : .unreachable
    }

    package func ended() async -> RoomEnd {
        await withCheckedContinuation { waiter in
            let finished = state.withLock { state -> RoomEnd? in
                guard state.finished else {
                    state.waiters.append(waiter)
                    return nil
                }
                return state.end
            }
            if let finished { waiter.resume(returning: finished) }
        }
    }

    private func slot(of recipient: RoomRecipient) throws(ChannelError) -> UInt16? {
        guard case .member(let peer) = recipient else { return RoomFrame.everyone }
        if peer == host { return RoomFrame.host }
        let seats = state.withLock { $0.seats }
        if let seat = seats.first(where: { $0.device == peer }) { return seat.device == session.peer ? nil : seat.slot }
        if peer == session.peer { return nil }
        throw .unreachable
    }

    private func device(at slot: UInt16) -> PeerDevice? {
        slot == RoomFrame.host ? host : state.withLock { $0.seats.first { $0.slot == slot }?.device }
    }

    private func handle(_ frame: RoomFrame) async {
        switch frame {
        case .say(let slot, let bytes):
            guard let sender = device(at: slot) else { return }
            await inbox.deliver(RoomPacket(from: sender, bytes: bytes), through: session)
        case .roster(let you, let seats):
            guard seats.count <= RoomFrame.seats else { return }
            let arrivals = state.withLock { state in
                state.seats = seats
                state.seated = state.seated || seats.contains { $0.slot == you }
                defer { if state.seated { state.arrivals = [] } }
                return state.seated ? state.arrivals : []
            }
            show()
            for arrival in arrivals { arrival.resume(returning: true) }
        case .removed:
            state.withLock { $0.end = $0.end ?? .removed }
        case .closed:
            state.withLock { $0.end = $0.end ?? .closed }
        }
    }

    private func connected(_ connected: Bool) {
        state.withLock { $0.disconnected = !connected }
        show()
    }

    private func show() {
        let (seats, away) = state.withLock { ($0.seats, $0.disconnected) }
        let members = seats.isEmpty ? [RoomMember(peer: host, isHost: true)] : seats.map(\.member)
        inbox.show(members.map { $0.isHost && away ? RoomMember(peer: $0.peer, isHost: true, isAway: true, path: $0.path) : $0 })
        state.withLock { $0.voice }?.showPeople()
    }

    private func finish(_ fallback: RoomEnd) async {
        let (end, waiters, arrivals, voice) = state.withLock { state in
            state.end = state.end ?? fallback
            state.finished = true
            defer { (state.waiters, state.arrivals, state.voice) = ([], [], nil) }
            return (state.end ?? fallback, state.waiters, state.arrivals, state.voice)
        }
        voice?.end()
        inbox.finish()
        for arrival in arrivals { arrival.resume(returning: false) }
        for waiter in waiters { waiter.resume(returning: end) }
        await gone()
    }
}
