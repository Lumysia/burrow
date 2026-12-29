import BurrowCore
import BurrowNetwork
import BurrowPeople
import BurrowSync
import Synchronization

final class Reach: Sendable {
    private let membership: PeopleMembership
    private let keeper: LinkKeeper
    private let events: AsyncStream<BurrowEvent>
    private let learned: AsyncStream<PeerDevice>
    private let lost: AsyncStream<PeerDevice>
    private let written: AsyncStream<LogScope>
    private let source: IrohNetwork
    private let cutOffs: AsyncStream<Void>?
    private let moved: @Sendable () async -> Void
    private let first: @Sendable () async -> Void
    private let tasks = Mutex<[Task<Void, Never>]>([])

    init(membership: PeopleMembership, keeper: LinkKeeper, events: AsyncStream<BurrowEvent>, learned: AsyncStream<PeerDevice>, lost: AsyncStream<PeerDevice>, written: AsyncStream<LogScope>, source: IrohNetwork, cutOffs: AsyncStream<Void>?, moved: @escaping @Sendable () async -> Void, first: @escaping @Sendable () async -> Void) {
        self.membership = membership
        self.keeper = keeper
        self.events = events
        self.learned = learned
        self.lost = lost
        self.written = written
        self.source = source
        self.cutOffs = cutOffs
        self.moved = moved
        self.first = first
    }

    func start() {
        tasks.withLock { tasks in
            tasks = [
                Task { [membership, keeper, events, first] in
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
                },
                Task { [keeper, learned, source] in
                    for await peer in learned {
                        await source.dialAgain(peer)
                        Task { await keeper.retry(peer) }
                    }
                },
                Task { [keeper, lost] in
                    for await peer in lost { Task { await keeper.retry(peer) } }
                },
                Task { [membership, keeper, written] in
                    for await scope in written {
                        let peers = Set(await membership.devices(in: scope).filter { $0.isActive && $0.peer != membership.me }.map(\.peer))
                        Task { await keeper.wake(peers) }
                    }
                },
                Task { [source, cutOffs] in
                    guard let cutOffs else { return }
                    for await _ in cutOffs { await source.leaveLostLinks() }
                },
                Task { [keeper, source, moved] in
                    var known = source.address
                    while !Task.isCancelled {
                        let next = await source.addressChanged(from: known, within: .seconds(3600))
                        guard next != known else { continue }
                        known = next
                        await source.dialAgain()
                        await moved()
                        await keeper.tryAllNow()
                    }
                },
            ]
        }
    }

    func stop() async {
        tasks.withLock { $0.forEach { $0.cancel() } }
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
