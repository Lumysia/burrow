import BurrowCore
import BurrowNetwork
import Foundation
import Synchronization

package struct RoomNotice: Hashable, Sendable, Codable {
    package let ticket: Data
    package let details: Data
    package let guests: UInt32
    package let limit: UInt32?

    package init(ticket: Data, details: Data, guests: UInt32, limit: UInt32?) {
        self.ticket = ticket
        self.details = details
        self.guests = guests
        self.limit = limit
    }
}

extension RoomID {
    static func announced(by author: Data) -> RoomID? {
        try? RoomID(bytes: Suite.one.digest(.announcedRoom, author).bytes)
    }
}

actor RoomAnnouncer {
    static let lifetime: TimeInterval = 300
    static let refresh: Duration = .seconds(120)

    let room: RoomID
    private let board: any RoomBoard
    private let topics: [Data]
    private let author: Data
    private var details: Data
    private var wanted: (notice: RoomNotice, expires: Date)?
    private var posting: Task<Void, Never>?

    init(board: any RoomBoard, topics: [RoomTopic], details: Data) throws(BurrowError) {
        author = Randomness.bytes(32)
        guard let room = AnnouncementBoard.authorKey(author).flatMap(RoomID.announced) else { throw .invalid }
        self.board = board
        self.room = room
        self.topics = topics.map(\.bytes)
        self.details = details
    }

    func update(_ details: Data, for core: RoomHost) async {
        self.details = details
        await post(for: core)
    }

    func post(for core: RoomHost) async {
        let notice = RoomNotice(ticket: core.ticket.bytes, details: details, guests: UInt32(clamping: core.guestCount), limit: core.guestLimit.map(UInt32.init(clamping:)))
        wanted = (notice, core.isOpen ? Date.now.addingTimeInterval(Self.lifetime) : .now)
        let drain = posting ?? Task { await self.announceWanted() }
        posting = drain
        await drain.value
    }

    private func announceWanted() async {
        while let next = wanted {
            wanted = nil
            guard let content = try? Wire.encode(next.notice) else { continue }
            try? await board.announce(content, room: room.description, topics: topics, author: author, until: next.expires)
        }
        posting = nil
    }
}

package final class StrangerRoom: PublicRoomHost {
    let core: RoomHost
    private let identity: OneTimeIdentity
    private let announcer: RoomAnnouncer
    private let refresher: Task<Void, Never>

    init(core: RoomHost, identity: OneTimeIdentity, announcer: RoomAnnouncer) {
        self.core = core
        self.identity = identity
        self.announcer = announcer
        refresher = Task { [weak core] in
            while !Task.isCancelled {
                try? await Task.sleep(for: RoomAnnouncer.refresh)
                guard let core, core.isOpen else { return }
                await announcer.post(for: core)
            }
        }
    }

    package var id: RoomID { core.id }
    package var members: AsyncStream<[RoomMember]> { core.members }
    package var messages: AsyncStream<RoomPacket> { core.messages }
    package var datagrams: AsyncStream<RoomPacket> { core.datagrams }
    package var requests: AsyncStream<JoinRequest> { core.requests }

    package func send(_ message: Data, to recipient: RoomRecipient) async throws(ChannelError) {
        try await core.send(message, to: recipient)
    }

    package func sendDatagram(_ datagram: Data, to recipient: RoomRecipient) throws(ChannelError) {
        try core.sendDatagram(datagram, to: recipient)
    }

    package func block(_ member: PeerDevice) async {
        await core.block(member)
    }

    package func joinVoice() async throws(BurrowError) -> any VoiceLine {
        try await core.joinVoice()
    }

    package func setVoiceAllowed(_ allowed: Bool) async {
        await core.setVoiceAllowed(allowed)
    }

    package func silence(_ guest: PeerDevice, _ silenced: Bool) async {
        await core.silence(guest, silenced)
    }

    package func approve(_ request: JoinRequest) async throws(BurrowError) {
        try await core.approve(request)
    }

    package func deny(_ request: JoinRequest) async {
        await core.deny(request)
    }

    package func update(details: Data) async throws(BurrowError) {
        guard details.count <= Limits.roomDetailsBytes else { throw .tooLarge(limit: Limits.roomDetailsBytes) }
        guard core.isOpen else { throw .notAllowed }
        await announcer.update(details, for: core)
    }

    package func setGuestLimit(_ limit: Int?) async throws(BurrowError) {
        try await core.setGuestLimit(limit)
        await announcer.post(for: core)
    }

    package func remove(_ guest: PeerDevice) async {
        await core.remove(guest)
    }

    package func close() async {
        refresher.cancel()
        guard core.isOpen else { return }
        await core.close()
        await identity.close()
    }
}

package actor PublicRooms {
    private let strangers: Strangers
    private let hub: EventHub
    private let timing: LiveTiming
    private let now: @Sendable () -> UInt64
    private var hosted: [StrangerRoom] = []
    private var joined: [PersonID: OneTimeIdentity] = [:]
    private let listings = Mutex<[UUID: AsyncStream<[PublicRoom]>.Continuation]?>([:])

    nonisolated var board: any RoomBoard { strangers.board }

    init(strangers: Strangers, hub: EventHub, timing: LiveTiming, now: @escaping @Sendable () -> UInt64) {
        self.strangers = strangers
        self.hub = hub
        self.timing = timing
        self.now = now
    }

    package func open(topics: [RoomTopic], details: Data, guestLimit: Int?) async throws(BurrowError) -> StrangerRoom {
        guard details.count <= Limits.roomDetailsBytes else { throw .tooLarge(limit: Limits.roomDetailsBytes) }
        if let guestLimit, guestLimit < 1 { throw .invalid }
        let announcer = try RoomAnnouncer(board: strangers.board, topics: topics, details: details)
        let identity = try await OneTimeIdentity.start(strangers, timing: timing, at: now())
        let content = RoomTicketContent(room: announcer.room, host: identity.me, address: identity.network.address)
        let address = identity.network.address
        let core = RoomHost(content: content, access: .inviteOnly, guestLimit: guestLimit, approving: true, hub: hub, address: { address }) { core in
            await announcer.post(for: core)
        }
        await identity.channels.host(core)
        let room = StrangerRoom(core: core, identity: identity, announcer: announcer)
        hosted.removeAll { !$0.core.isOpen }
        hosted.append(room)
        await announcer.post(for: core)
        return room
    }

    package func join(_ room: PublicRoom) async throws(BurrowError) -> RoomGuest {
        guard let content = RoomTicketContent(room.ticket) else { throw .invalid }
        let identity = try await OneTimeIdentity.start(strangers, timing: timing, at: now())
        if let address = content.address { identity.addresses.learn(address, for: content.host) }
        joined[identity.me.person] = identity
        return try await RoomGuest.join(content, with: room.ticket, through: identity.channels) { await self.left(identity.me.person) }
    }

    private func left(_ me: PersonID) async {
        await joined.removeValue(forKey: me)?.close()
    }

    package func close() async {
        let (rooms, identities) = (hosted, joined.values)
        hosted = []
        joined = [:]
        let listed = listings.withLock { listings in
            defer { listings = nil }
            return listings ?? [:]
        }
        for listing in listed.values { listing.finish() }
        await withTaskGroup(of: Void.self) { group in
            for room in rooms { group.addTask { await room.close() } }
            for identity in identities { group.addTask { await identity.close() } }
        }
    }

    package nonisolated func list(in topics: [RoomTopic]) -> AsyncStream<[PublicRoom]> {
        let (board, every) = (board, timing.listing)
        let (stream, continuation) = AsyncStream<[PublicRoom]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            while !Task.isCancelled {
                continuation.yield(await Self.rooms(in: topics, on: board))
                try? await Task.sleep(for: every)
            }
        }
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            task.cancel()
            self?.listings.withLock { _ = $0?.removeValue(forKey: id) }
        }
        let isOpen = listings.withLock { listings in
            listings?[id] = continuation
            return listings != nil
        }
        if !isOpen { continuation.finish() }
        return stream
    }

    static func rooms(in topics: [RoomTopic], on board: any RoomBoard) async -> [PublicRoom] {
        var found: [RoomID: PublicRoom] = [:]
        var order: [RoomID] = []
        for topic in topics {
            for announcement in await board.list(topic.bytes, now: .now) {
                guard let notice = try? Wire.decode(RoomNotice.self, from: announcement.content, limit: AnnouncementBoard.contentLimit),
                      notice.details.count <= Limits.roomDetailsBytes,
                      let content = RoomTicketContent(RoomTicket(bytes: notice.ticket)),
                      content.room == .announced(by: announcement.author), content.room.description == announcement.room
                else { continue }
                let known = found[content.room]
                if known == nil { order.append(content.room) }
                found[content.room] = PublicRoom(id: content.room, topics: (known?.topics ?? []) + [topic], details: notice.details, guests: Int(notice.guests), guestLimit: notice.limit.map(Int.init), expires: announcement.expires, ticket: RoomTicket(bytes: notice.ticket))
            }
        }
        return order.compactMap { found[$0] }
    }
}
