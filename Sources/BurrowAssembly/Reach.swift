import BurrowCore
import BurrowNetwork
import BurrowPeople
import Synchronization

final class Reach: Sendable {
    private let membership: PeopleMembership
    private let keeper: LinkKeeper
    private let events: AsyncStream<BurrowEvent>
    private let first: @Sendable () async -> Void
    private let task = Mutex<Task<Void, Never>?>(nil)

    init(membership: PeopleMembership, keeper: LinkKeeper, events: AsyncStream<BurrowEvent>, first: @escaping @Sendable () async -> Void) {
        self.membership = membership
        self.keeper = keeper
        self.events = events
        self.first = first
    }

    func start() {
        task.withLock { task in
            task = Task { [membership, keeper, events, first] in
                await keeper.keep(await Self.wanted(membership))
                await first()
                for await event in events {
                    switch event {
                    case .devicesChanged, .friendAccepted, .friendRemoved, .groupChanged, .identityChanged:
                        await keeper.keep(await Self.wanted(membership))
                    default:
                        continue
                    }
                }
            }
        }
    }

    func stop() async {
        task.withLock { $0?.cancel() }
        await keeper.stop()
    }

    private static func wanted(_ membership: PeopleMembership) async -> Set<PeerDevice> {
        var peers = Set<PeerDevice>()
        for scope in await membership.scopes() {
            for device in await membership.devices(in: scope) where device.isActive && device.peer != membership.me {
                peers.insert(device.peer)
            }
        }
        return peers
    }
}
