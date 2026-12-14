import BurrowCore
import BurrowNetwork
import Foundation
import Synchronization

package final class RoomHost: FriendRoom {
    struct Seat {
        let device: PeerDevice
        let session: LiveSession
        var admitted: Bool
        var away = false
        var path: RoomPath?
    }

    private struct State {
        var content: RoomTicketContent
        var access: RoomAccess
        var guestLimit: Int?
        var seats: [UInt16: Seat] = [:]
        var removed: Set<PersonID> = []
        var requests: [UUID: UInt16] = [:]
        var closed = false
        var pathsPending = false
    }

    package let id: RoomID
    let me: PeerDevice
    let requests: AsyncStream<JoinRequest>
    private let asking: AsyncStream<JoinRequest>.Continuation?
    private let inbox = RoomInbox()
    private let state: Mutex<State>
    private let hub: EventHub
    private let address: @Sendable () async -> DeviceAddress?
    private let changed: @Sendable (RoomHost) async -> Void

    static let pathsEvery: Duration = .seconds(2)

    init(content: RoomTicketContent, access: RoomAccess, guestLimit: Int?, approving: Bool = false, hub: EventHub, address: @escaping @Sendable () async -> DeviceAddress?, changed: @escaping @Sendable (RoomHost) async -> Void) {
        id = content.room
        me = content.host
        self.hub = hub
        self.address = address
        self.changed = changed
        state = Mutex(State(content: content, access: access, guestLimit: guestLimit))
        let (requests, asking) = AsyncStream<JoinRequest>.makeStream()
        self.requests = requests
        self.asking = approving ? asking : nil
        if !approving { asking.finish() }
        inbox.show([RoomMember(peer: me, isHost: true)])
    }

    package var ticket: RoomTicket { state.withLock { $0.content.ticket } }
    package var access: RoomAccess { state.withLock { $0.access } }
    var isOpen: Bool { state.withLock { !$0.closed } }
    package var members: AsyncStream<[RoomMember]> { inbox.members }
    package var messages: AsyncStream<RoomPacket> { inbox.messages }
    package var datagrams: AsyncStream<RoomPacket> { inbox.datagrams }

    func admit(_ presented: RoomTicket, session: LiveSession) async -> LiveSession.Outcome {
        let peer = session.peer
        let approving = asking != nil
        let admission = state.withLock { state -> (LiveSession.Outcome, UInt16?, LiveSession?) in
            guard !state.closed, presented == state.content.ticket, !state.removed.contains(peer.person) else { return (.refused, nil, nil) }
            if let (slot, seat) = state.seats.first(where: { $0.value.device == peer }) {
                state.seats[slot] = Seat(device: peer, session: session, admitted: seat.admitted)
                return (.accepted, slot, seat.session)
            }
            if !approving, Self.isFull(state) { return (.full, nil, nil) }
            guard let slot = (1..<RoomFrame.everyone).first(where: { state.seats[$0] == nil }) else { return (.full, nil, nil) }
            state.seats[slot] = Seat(device: peer, session: session, admitted: !approving)
            return (.accepted, slot, nil)
        }
        if let replaced = admission.2 { await replaced.close() }
        guard let slot = admission.1 else { return admission.0 }
        serve(session, at: slot)
        if approving, admission.2 == nil {
            let request = JoinRequest(guest: peer)
            state.withLock { $0.requests[request.id] = slot }
            asking?.yield(request)
        }
        return admission.0
    }

    func approve(_ request: JoinRequest) async throws(BurrowError) {
        try state.withLock { state throws(BurrowError) in
            guard let slot = state.requests[request.id], var seat = state.seats[slot] else { throw .notFound }
            guard !Self.isFull(state) else { throw .full }
            state.requests[request.id] = nil
            seat.admitted = true
            state.seats[slot] = seat
        }
        await seatsChanged()
    }

    func deny(_ request: JoinRequest) async {
        let seat = state.withLock { state -> Seat? in
            guard let slot = state.requests.removeValue(forKey: request.id) else { return nil }
            return state.seats.removeValue(forKey: slot)
        }
        if let seat { await end(seat.session, with: .removed) }
    }

    private static func isFull(_ state: State) -> Bool {
        guard let limit = state.guestLimit else { return false }
        return state.seats.values.count(where: \.admitted) >= limit
    }

    var guestCount: Int { state.withLock { $0.seats.values.count(where: \.admitted) } }
    var guestLimit: Int? { state.withLock { $0.guestLimit } }

    package func send(_ message: Data, to recipient: RoomRecipient) async throws(ChannelError) {
        guard message.count <= RoomFrame.messageLimit else { throw .tooLarge(limit: RoomFrame.messageLimit) }
        let targets = try targets(of: recipient)
        guard let frame = try? Wire.encode(RoomFrame.say(slot: RoomFrame.host, bytes: message)) else { return }
        for (_, seat) in targets { try? await seat.session.send(frame) }
    }

    package func sendDatagram(_ datagram: Data, to recipient: RoomRecipient) throws(ChannelError) {
        guard datagram.count <= RoomFrame.datagramLimit else { throw .tooLarge(limit: RoomFrame.datagramLimit) }
        let framed = RoomFrame.datagram(datagram, slot: RoomFrame.host)
        for (_, seat) in try targets(of: recipient) { try? seat.session.sendDatagram(framed) }
    }

    package func block(_ member: PeerDevice) async {
        inbox.block(member)
    }

    package func setGuestLimit(_ limit: Int?) async throws(BurrowError) {
        if let limit, limit < 1 { throw .invalid }
        state.withLock { $0.guestLimit = limit }
    }

    package func setAccess(_ access: RoomAccess) async throws(BurrowError) {
        state.withLock { $0.access = access }
        await changed(self)
    }

    package func renewTicket() async throws(BurrowError) -> RoomTicket {
        let address = await address()
        let ticket = state.withLock { state in
            state.content = RoomTicketContent(room: id, host: me, address: address)
            return state.content.ticket
        }
        await changed(self)
        return ticket
    }

    package func remove(_ guest: PeerDevice) async {
        let seats = state.withLock { state -> [(UInt16, Seat)] in
            state.removed.insert(guest.person)
            let leaving = state.seats.filter { $0.value.device.person == guest.person }
            for slot in leaving.keys { state.seats[slot] = nil }
            state.requests = state.requests.filter { !leaving.keys.contains($0.value) }
            return Array(leaving)
        }
        for (_, seat) in seats { await end(seat.session, with: .removed) }
        await seatsChanged()
    }

    package func close() async {
        let seats = state.withLock { state -> [Seat] in
            guard !state.closed else { return [] }
            state.closed = true
            defer { state.seats = [:] }
            return Array(state.seats.values)
        }
        for seat in seats { await end(seat.session, with: .closed) }
        asking?.finish()
        inbox.finish()
        hub.publish(.roomGuestsChanged(id, []))
        await changed(self)
    }

    private func end(_ session: LiveSession, with frame: RoomFrame) async {
        if let bytes = try? Wire.encode(frame) { try? await session.send(bytes) }
        await session.close()
    }

    private func targets(of recipient: RoomRecipient, except sender: UInt16? = nil) throws(ChannelError) -> [(UInt16, Seat)] {
        try state.withLock { state throws(ChannelError) -> [(UInt16, Seat)] in
            guard !state.closed else { throw .closed }
            switch recipient {
            case .everyone:
                return state.seats.filter { $0.key != sender && $0.value.admitted }.sorted { $0.key < $1.key }
            case .member(let peer):
                guard let seat = state.seats.first(where: { $0.value.device == peer && $0.value.admitted }) else {
                    if peer == me { return [] }
                    throw .unreachable
                }
                return seat.key == sender ? [] : [seat]
            }
        }
    }

    private func recipient(of slot: UInt16) -> RoomRecipient? {
        if slot == RoomFrame.everyone { return .everyone }
        if slot == RoomFrame.host { return .member(me) }
        return state.withLock { $0.seats[slot].flatMap { $0.admitted ? $0.device : nil } }.map { .member($0) }
    }

    private func forward(_ bytes: Data, from slot: UInt16, of sender: PeerDevice, to target: UInt16, datagram: Bool) async {
        guard state.withLock({ $0.seats[slot]?.admitted == true }), let recipient = recipient(of: target), let targets = try? targets(of: recipient, except: slot) else { return }
        if recipient == .everyone || recipient == .member(me) {
            inbox.deliver(RoomPacket(from: sender, bytes: bytes), datagram: datagram)
        }
        if datagram {
            let framed = RoomFrame.datagram(bytes, slot: slot)
            for (_, seat) in targets { try? seat.session.sendDatagram(framed) }
        } else if let frame = try? Wire.encode(RoomFrame.say(slot: slot, bytes: bytes)) {
            for (_, seat) in targets { try? await seat.session.send(frame) }
        }
    }

    private func serve(_ session: LiveSession, at slot: UInt16) {
        let peer = session.peer
        Task { [weak self] in
            do {
                for try await bytes in session.messages {
                    guard case .say(let target, let payload) = try? Wire.decode(RoomFrame.self, from: bytes, limit: LiveFrame.maximumBytes) else { continue }
                    await self?.forward(payload, from: slot, of: peer, to: target, datagram: false)
                }
            } catch {}
            await self?.vacate(slot, of: session)
        }
        Task { [weak self] in
            for await datagram in session.datagrams {
                guard let (target, payload) = RoomFrame.split(datagram) else { continue }
                await self?.forward(payload, from: slot, of: peer, to: target, datagram: true)
            }
        }
        Task { [weak self] in
            for await paths in session.paths { await self?.moved(slot, of: session, along: paths) }
        }
        Task { await seatsChanged() }
    }

    private func vacate(_ slot: UInt16, of session: LiveSession) async {
        let vacated = state.withLock { state in
            guard state.seats[slot]?.session === session else { return false }
            state.seats[slot] = nil
            state.requests = state.requests.filter { $0.value != slot }
            return true
        }
        if vacated { await seatsChanged() }
    }

    private func moved(_ slot: UInt16, of session: LiveSession, along paths: [NetworkPath]) async {
        let path = paths.first(where: \.isSelected).map(RoomPath.init)
        let change = state.withLock { state -> PathChange in
            guard var seat = state.seats[slot], seat.session === session else { return .none }
            let wasAway = seat.away
            seat.away = paths.isEmpty
            seat.path = path ?? seat.path
            state.seats[slot] = seat
            if wasAway != seat.away { return .away }
            if state.pathsPending { return .none }
            state.pathsPending = true
            return .path
        }
        switch change {
        case .none:
            inbox.show(seated())
        case .away:
            await rosterChanged()
        case .path:
            inbox.show(seated())
            try? await Task.sleep(for: Self.pathsEvery)
            state.withLock { $0.pathsPending = false }
            await rosterChanged()
        }
    }

    private enum PathChange {
        case none
        case away
        case path
    }

    private func seatsChanged() async {
        let guests = state.withLock { seatList($0).dropFirst().map(\.device) }
        hub.publish(.roomGuestsChanged(id, guests))
        await rosterChanged()
        await changed(self)
    }

    private func rosterChanged() async {
        let (seats, sessions) = state.withLock { state in
            (seatList(state), state.seats.filter(\.value.admitted).map { ($0.key, $0.value.session) })
        }
        inbox.show(seats.map(\.member))
        for (slot, session) in sessions {
            guard let frame = try? Wire.encode(RoomFrame.roster(you: slot, seats: seats)) else { continue }
            try? await session.send(frame)
        }
    }

    private func seated() -> [RoomMember] {
        state.withLock { seatList($0).map(\.member) }
    }

    private func seatList(_ state: State) -> [RoomSeat] {
        [RoomSeat(slot: RoomFrame.host, device: me, away: false, path: nil)] + state.seats.filter(\.value.admitted).sorted { $0.key < $1.key }.map {
            RoomSeat(slot: $0.key, device: $0.value.device, away: $0.value.away, path: $0.value.path)
        }
    }
}
