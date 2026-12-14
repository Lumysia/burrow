import BurrowCore
@testable import BurrowLive
import BurrowNetwork
import BurrowTestSupport
import BurrowTestWorld
import Foundation
import Synchronization

struct LiveNode: WorldModule {
    let area: LiveArea

    func start() async throws {
        try await area.start()
    }

    func close() async {
        await area.close()
    }
}

extension World {
    static func live(_ live: Bool = false, timing: LiveTiming = LiveTiming(), strangers: Strangers = .memory()) -> World {
        World(live: live) { parts in
            LiveNode(area: LiveArea(me: parts.local.peer, router: parts.router, engine: parts.engine, circle: parts.circle, hub: parts.hub, directory: parts.directory, addresses: parts.addresses, strangers: strangers, timing: timing, now: parts.now))
        }
    }
}

extension World.Node {
    var live: LiveArea {
        guard let node = module as? LiveNode else { preconditionFailure("a live world builds a live node") }
        return node.area
    }

    func presence(of person: PersonID) async -> Presence? {
        await MainActor.run { directory.person(person)?.presence }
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
    static func memory() -> Strangers {
        let network = MemoryNetwork()
        return Strangers(board: MemoryRoomBoard()) { local, _, _ in
            OneTimeNetwork(network: network.node(for: local.peer), address: nil) { await network.setOnline(false, local.peer) }
        }
    }
}

final class MemoryRoomBoard: RoomBoard {
    private let posted = Mutex<[(announcement: Announcement, topics: [Data])]>([])

    func announce(_ content: Data, room: String, topics: [Data], author secret: Data, until expires: Date) async throws(BoardError) {
        let announcement = Announcement(id: UUID().uuidString, author: secret, room: room, content: content, published: .now, expires: expires)
        posted.withLock { posted in
            posted.removeAll { $0.announcement.author == secret && $0.announcement.room == room }
            posted.append((announcement, topics))
        }
    }

    func list(_ topic: Data, now: Date) async -> [Announcement] {
        posted.withLock { $0.filter { $0.topics.contains(topic) && $0.announcement.expires > now }.map(\.announcement) }
    }
}
