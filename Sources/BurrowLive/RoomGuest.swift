import BurrowCore
import Foundation
import Synchronization

package final class RoomGuest: JoinedRoom {
    private struct State {
        var seats: [RoomSeat] = []
        var disconnected = false
        var end: RoomEnd?
        var finished = false
        var waiters: [CheckedContinuation<RoomEnd, Never>] = []
    }

    package let id: RoomID
    package let host: PeerDevice
    private let session: LiveSession
    private let inbox = RoomInbox()
    private let state = Mutex(State())

    init(room: RoomID, host: PeerDevice, session: LiveSession) {
        id = room
        self.host = host
        self.session = session
        inbox.show([RoomMember(peer: host, isHost: true)])
        Task { [weak self] in
            var lost = false
            do {
                for try await bytes in session.messages {
                    guard let frame = try? Wire.decode(RoomFrame.self, from: bytes, limit: LiveFrame.maximumBytes) else { continue }
                    self?.handle(frame)
                }
            } catch {
                lost = true
            }
            self?.finish(lost ? .unreachable : .closed)
        }
        Task { [weak self] in
            for await datagram in session.datagrams {
                guard let self, let (slot, payload) = RoomFrame.split(datagram), let sender = device(at: slot) else { continue }
                inbox.deliver(RoomPacket(from: sender, bytes: payload), datagram: true)
            }
        }
        Task { [weak self] in
            for await paths in session.paths { self?.connected(!paths.isEmpty) }
        }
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

    package func leave() async {
        state.withLock { $0.end = $0.end ?? .left }
        await session.close()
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

    private func handle(_ frame: RoomFrame) {
        switch frame {
        case .say(let slot, let bytes):
            guard let sender = device(at: slot) else { return }
            inbox.deliver(RoomPacket(from: sender, bytes: bytes), datagram: false)
        case .roster(_, let seats):
            state.withLock { $0.seats = seats }
            show()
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
    }

    private func finish(_ fallback: RoomEnd) {
        let (end, waiters) = state.withLock { state in
            state.end = state.end ?? fallback
            state.finished = true
            defer { state.waiters = [] }
            return (state.end ?? fallback, state.waiters)
        }
        inbox.finish()
        for waiter in waiters { waiter.resume(returning: end) }
    }
}
