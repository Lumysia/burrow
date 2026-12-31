import BurrowCore
@testable import BurrowLive
import BurrowNetwork
import BurrowTestSupport
import BurrowTestWorld
import Foundation
import Synchronization

struct LiveNode: ChatHolder {
    let area: LiveArea
    let chat: ChatModule
    let rung: Rung

    func start() async throws {
        try await chat.start()
        try await area.start()
    }

    func close() async {
        await area.close()
        await chat.close()
    }
}

final class Rung: Sendable {
    private let devices = Mutex<[PeerDevice]>([])

    var value: [PeerDevice] { devices.withLock { $0 } }

    func add(_ device: PeerDevice) { devices.withLock { $0.append(device) } }
}

extension World {
    static func live(_ live: Bool = false, timing: LiveTiming = LiveTiming(), relays: SharedRelays = SharedRelays(), strangers: Strangers = .memory(), callPeople: Int = Limits.callPeople) -> World {
        World(live: live, schemas: ChatModule.schemas) { parts in
            let chat = try await ChatModule(parts)
            let rung = Rung()
            return LiveNode(area: LiveArea(me: parts.local.peer, router: parts.router, engine: parts.engine, membership: parts.membership, conversations: chat.conversations, circle: parts.circle, people: parts.people, hub: parts.hub, directory: parts.directory, addresses: parts.addresses, strangers: strangers, timing: timing, relays: relays, callPeople: callPeople, now: parts.now) { rung.add($0) }, chat: chat, rung: rung)
        }
    }
}

extension World.Node {
    var live: LiveArea {
        guard let node = module as? LiveNode else { preconditionFailure("a live world builds a live node") }
        return node.area
    }

    var rung: [PeerDevice] { (module as? LiveNode)?.rung.value ?? [] }

    func presence(of person: PersonID) async -> Presence? {
        await MainActor.run { directory.person(person)?.presence }
    }

    func presence(ofDevice device: PeerDevice) async -> Presence? {
        let list = await people.devices
        return await MainActor.run { list.all.first { $0.id == device.device }?.presence }
    }

    func statuses(_ kind: KindDescriptor) async -> [StatusEntry<Data>] {
        await live.board.entries(of: kind.name)
    }
}

extension Presence {
    var activity: Activity? {
        if case .online(let activity) = self { activity } else { nil }
    }
}

extension Strangers {
    static func memory(board: MemoryRoomBoard = MemoryRoomBoard()) -> Strangers {
        let network = MemoryNetwork()
        return Strangers(board: board) { local, _, _ in
            OneTimeNetwork(network: network.node(for: local.peer), address: nil) { await network.setOnline(false, local.peer) }
        }
    }
}

final class MemoryRoomBoard: RoomBoard {
    private let posted = Mutex<[(announcement: Announcement, topics: [Data])]>([])
    private let holding = Mutex<(on: Bool, held: [CheckedContinuation<Void, Never>])>((false, []))

    var held: Int { holding.withLock { $0.held.count } }

    func hold() { holding.withLock { $0.on = true } }

    func release() {
        for post in holding.withLock({ state in defer { state = (false, []) }; return state.held }) { post.resume() }
    }

    func announce(_ content: Data, room: String, topics: [Data], author secret: Data, until expires: Date) async throws(BoardError) {
        await withCheckedContinuation { post in
            let held = holding.withLock { state in
                if state.on { state.held.append(post) }
                return state.on
            }
            if !held { post.resume() }
        }
        guard let author = AnnouncementBoard.authorKey(secret) else { throw .unreachable }
        let announcement = Announcement(id: UUID().uuidString, author: author, room: room, content: content, published: .now, expires: expires)
        posted.withLock { posted in
            posted.removeAll { $0.announcement.author == author && $0.announcement.room == room }
            posted.append((announcement, topics))
        }
    }

    func list(_ topic: Data, now: Date) async -> [Announcement] {
        posted.withLock { $0.filter { $0.topics.contains(topic) && $0.announcement.expires > now }.map(\.announcement) }
    }
}
