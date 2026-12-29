import BurrowCore
import BurrowNetwork
import Foundation
import Synchronization

package final class RoomHost: FriendRoom {
    struct Seat {
        let line: SeatLine
        var admitted: Bool
        var away = false
        var path: RoomPath?

        var device: PeerDevice { line.session.peer }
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
        var lastSlot = RoomFrame.host
    }

    package let id: RoomID
    let me: PeerDevice
    let requests: AsyncStream<JoinRequest>
    private let asking: AsyncStream<JoinRequest>.Continuation?
    private let inbox: RoomInbox
    private let voice: RoomVoice
    private let state: Mutex<State>
    private let hub: EventHub
    private let address: @Sendable () async -> DeviceAddress?
    private let changed: @Sendable (RoomHost) async -> Void

    static let pathsEvery: Duration = .seconds(2)
    static let requestLimit = 64

    init(content: RoomTicketContent, access: RoomAccess, guestLimit: Int?, approving: Bool = false, hub: EventHub, address: @escaping @Sendable () async -> DeviceAddress?, changed: @escaping @Sendable (RoomHost) async -> Void) {
        id = content.room
        me = content.host
        let inbox = RoomInbox()
        self.inbox = inbox
        voice = RoomVoice(me: content.host, isAllowed: !approving) { inbox.blocks($0) }
        self.hub = hub
        self.address = address
        self.changed = changed
        state = Mutex(State(content: content, access: access, guestLimit: guestLimit))
        let (requests, asking) = AsyncStream<JoinRequest>.makeStream(bufferingPolicy: .bufferingNewest(Self.requestLimit))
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
        let admission = state.withLock { state -> (LiveSession.Outcome, SeatLine?, LiveSession?) in
            guard !state.closed, presented == state.content.ticket, !state.removed.contains(peer.person) else { return (.refused, nil, nil) }
            if let (slot, seat) = state.seats.first(where: { $0.value.device == peer }) {
                let line = SeatLine(slot: slot, session: session)
                state.seats[slot] = Seat(line: line, admitted: seat.admitted)
                if seat.admitted { showRoster(state) }
                return (.accepted, line, seat.line.session)
            }
            if approving ? state.requests.count >= Self.requestLimit : Self.isFull(state) { return (.full, nil, nil) }
            guard let slot = Self.slot(after: state.lastSlot, free: { state.seats[$0] == nil }) else { return (.full, nil, nil) }
            state.lastSlot = slot
            let line = SeatLine(slot: slot, session: session)
            state.seats[slot] = Seat(line: line, admitted: !approving)
            if !approving { showRoster(state) }
            return (.accepted, line, nil)
        }
        if let replaced = admission.2 { Task { await replaced.close() } }
        guard let line = admission.1 else { return admission.0 }
        if approving, admission.2 == nil {
            let request = JoinRequest(guest: peer)
            state.withLock { $0.requests[request.id] = line.slot }
            asking?.yield(request)
        }
        serve(line)
        return admission.0
    }

    func approve(_ request: JoinRequest) async throws(BurrowError) {
        try state.withLock { state throws(BurrowError) in
            guard let slot = state.requests[request.id], var seat = state.seats[slot] else { throw .notFound }
            guard !Self.isFull(state) else { throw .full }
            state.requests[request.id] = nil
            seat.admitted = true
            state.seats[slot] = seat
            showRoster(state)
        }
        await seatsChanged()
    }

    func deny(_ request: JoinRequest) async {
        let seat = state.withLock { state -> Seat? in
            guard let slot = state.requests.removeValue(forKey: request.id) else { return nil }
            return state.seats.removeValue(forKey: slot)
        }
        if let seat { await seat.line.finish(with: .removed) }
    }

    static func slot(after last: UInt16, free: (UInt16) -> Bool) -> UInt16? {
        let slots = (1..<UInt16(RoomFrame.seats))
        return slots.first { $0 > last && free($0) } ?? slots.first(where: free)
    }

    private static func isFull(_ state: State) -> Bool {
        guard let limit = state.guestLimit else { return false }
        return state.seats.values.count(where: \.admitted) >= limit
    }

    var guestCount: Int { state.withLock { $0.seats.values.count(where: \.admitted) } }
    var guestLimit: Int? { state.withLock { $0.guestLimit } }

    package func send(_ message: Data, to recipient: RoomRecipient) async throws(ChannelError) {
        guard message.count <= RoomFrame.messageLimit else { throw .tooLarge(limit: RoomFrame.messageLimit) }
        guard let frame = try? Wire.encode(RoomFrame.say(slot: RoomFrame.host, bytes: message)) else { return }
        let waiting = try state.withLock { state throws(ChannelError) in
            let targets = try lines(to: recipient, state)
            for line in targets { line.put(frame) }
            return targets
        }
        for line in waiting { await line.settled() }
    }

    package func sendDatagram(_ datagram: Data, to recipient: RoomRecipient) throws(ChannelError) {
        guard datagram.count <= RoomFrame.datagramLimit else { throw .tooLarge(limit: RoomFrame.datagramLimit) }
        let framed = RoomFrame.datagram(datagram, slot: RoomFrame.host)
        for line in try state.withLock({ state throws(ChannelError) in try lines(to: recipient, state) }) { try? line.session.sendDatagram(framed) }
    }

    package func block(_ member: PeerDevice) async {
        inbox.block(member)
    }

    package func joinVoice() async throws(BurrowError) -> any VoiceLine {
        try voice.join()
    }

    package func setVoiceAllowed(_ allowed: Bool) async {
        voice.setAllowed(allowed)
    }

    package func silence(_ guest: PeerDevice, _ silenced: Bool) async {
        voice.silence(guest.person, silenced)
    }

    func serveVoice(_ channel: any LinkChannel, isMuted: Bool) async {
        guard let slot = seated.first(where: { $0.value == channel.peer })?.key else { return MediaLine(channel).finish(with: .refused) }
        await voice.serve(channel, slot: slot, isMuted: isMuted) { [weak self] in self?.seated ?? [:] }
    }

    private var seated: [UInt16: PeerDevice] {
        state.withLock { $0.seats.filter(\.value.admitted).mapValues(\.device) }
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
        let leaving = state.withLock { state -> [SeatLine] in
            state.removed.insert(guest.person)
            let leaving = state.seats.filter { $0.value.device.person == guest.person }
            for slot in leaving.keys { state.seats[slot] = nil }
            state.requests = state.requests.filter { !leaving.keys.contains($0.value) }
            showRoster(state)
            return leaving.values.map(\.line)
        }
        await seatsChanged()
        await Self.finish(leaving, with: .removed)
    }

    package func close() async {
        let lines = state.withLock { state -> [SeatLine] in
            guard !state.closed else { return [] }
            state.closed = true
            defer { state.seats = [:] }
            return state.seats.values.map(\.line)
        }
        await Self.finish(lines, with: .closed)
        asking?.finish()
        voice.close()
        inbox.finish()
        hub.publish(.roomGuestsChanged(id, []))
        await changed(self)
    }

    private static func finish(_ lines: [SeatLine], with frame: RoomFrame) async {
        await withTaskGroup(of: Void.self) { group in
            for line in lines { group.addTask { await line.finish(with: frame) } }
        }
    }

    private func lines(to recipient: RoomRecipient, except sender: UInt16? = nil, _ state: borrowing State) throws(ChannelError) -> [SeatLine] {
        guard !state.closed else { throw .closed }
        switch recipient {
        case .everyone:
            return state.seats.values.filter { $0.admitted && $0.line.slot != sender }.map(\.line)
        case .member(let peer):
            guard let seat = state.seats.values.first(where: { $0.device == peer && $0.admitted }) else {
                if peer == me { return [] }
                throw .unreachable
            }
            return seat.line.slot == sender ? [] : [seat.line]
        }
    }

    private func recipient(at slot: UInt16, _ state: borrowing State) -> RoomRecipient? {
        if slot == RoomFrame.everyone { return .everyone }
        if slot == RoomFrame.host { return .member(me) }
        return state.seats[slot].flatMap { $0.admitted ? .member($0.device) : nil }
    }

    private func route(from line: SeatLine, to target: UInt16, _ state: borrowing State) -> (isForMe: Bool, lines: [SeatLine])? {
        guard let seat = state.seats[line.slot], seat.line === line, seat.admitted,
              let recipient = recipient(at: target, state), let targets = try? lines(to: recipient, except: line.slot, state)
        else { return nil }
        return (recipient == .everyone || recipient == .member(me), targets)
    }

    private func forward(_ bytes: Data, from line: SeatLine, to target: UInt16) async {
        guard let frame = try? Wire.encode(RoomFrame.say(slot: line.slot, bytes: bytes)) else { return }
        let taken = state.withLock { state in
            let found = route(from: line, to: target, state)
            for other in found?.lines ?? [] { other.put(frame) }
            return found
        }
        guard let taken else { return }
        if taken.isForMe { await inbox.deliver(RoomPacket(from: line.session.peer, bytes: bytes), through: line.session) }
        for other in taken.lines { await other.settled() }
    }

    private func forward(datagram bytes: Data, from line: SeatLine, to target: UInt16) {
        guard let route = state.withLock({ route(from: line, to: target, $0) }) else { return }
        if route.isForMe { inbox.deliver(datagram: RoomPacket(from: line.session.peer, bytes: bytes)) }
        let framed = RoomFrame.datagram(bytes, slot: line.slot)
        for other in route.lines { try? other.session.sendDatagram(framed) }
    }

    private func serve(_ line: SeatLine) {
        let session = line.session
        Task { [weak self] in
            do {
                for try await bytes in session.messages {
                    guard case .say(let target, let payload) = try? Wire.decode(RoomFrame.self, from: bytes, limit: LiveFrame.maximumBytes) else { continue }
                    await self?.forward(payload, from: line, to: target)
                }
            } catch {}
            await self?.vacate(line)
        }
        Task { [weak self] in
            for await datagram in session.datagrams {
                guard let (target, payload) = RoomFrame.split(datagram) else { continue }
                self?.forward(datagram: payload, from: line, to: target)
            }
        }
        Task { [weak self] in
            for await paths in session.paths { await self?.moved(line, along: paths) }
            self?.inbox.recheck()
        }
        Task { await seatsChanged() }
    }

    private func vacate(_ line: SeatLine) async {
        let vacated = state.withLock { state in
            guard let seat = state.seats[line.slot], seat.line === line else { return false }
            state.seats[line.slot] = nil
            state.requests = state.requests.filter { $0.value != line.slot }
            if seat.admitted { showRoster(state) }
            return true
        }
        if vacated { await seatsChanged() }
    }

    private func moved(_ line: SeatLine, along paths: [NetworkPath]) async {
        let path = paths.first(where: \.isSelected).map(RoomPath.init)
        let waits = state.withLock { state in
            guard var seat = state.seats[line.slot], seat.line === line else { return false }
            let wasAway = seat.away
            seat.away = paths.isEmpty
            seat.path = path ?? seat.path
            state.seats[line.slot] = seat
            if wasAway != seat.away {
                showRoster(state)
                return false
            }
            inbox.show(roster(state).map(\.member))
            guard !state.pathsPending else { return false }
            state.pathsPending = true
            return true
        }
        guard waits else { return }
        try? await Task.sleep(for: Self.pathsEvery)
        state.withLock { state in
            state.pathsPending = false
            showRoster(state)
        }
    }

    private func seatsChanged() async {
        voice.keep(seated)
        state.withLock { state in hub.publish(.roomGuestsChanged(id, roster(state).dropFirst().map(\.device))) }
        await changed(self)
    }

    private func showRoster(_ state: borrowing State) {
        let seats = roster(state)
        inbox.show(seats.map(\.member))
        for seat in state.seats.values where seat.admitted { seat.line.show(seats) }
    }

    private func roster(_ state: borrowing State) -> [RoomSeat] {
        [RoomSeat(slot: RoomFrame.host, device: me, away: false, path: nil)] + state.seats.values.filter(\.admitted).sorted { $0.line.slot < $1.line.slot }.map {
            RoomSeat(slot: $0.line.slot, device: $0.device, away: $0.away, path: $0.path)
        }
    }
}
