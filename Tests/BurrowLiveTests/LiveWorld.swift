import BurrowCore
@testable import BurrowLive
import BurrowTestWorld
import Foundation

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
    static func live(_ live: Bool = false, timing: LiveTiming = LiveTiming()) -> World {
        World(live: live) { parts in
            LiveNode(area: LiveArea(me: parts.local.peer, router: parts.router, engine: parts.engine, circle: parts.circle, hub: parts.hub, directory: parts.directory, addresses: parts.addresses, timing: timing, now: parts.now))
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
