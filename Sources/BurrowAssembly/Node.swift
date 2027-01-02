import BurrowCarriers
import BurrowChats
import BurrowCore
import BurrowFriends
import BurrowLive
import BurrowNetwork
import BurrowPeople
import BurrowSync
import Foundation

struct Place: Sendable {
    let folder: URL
    let store: Store
    let secrets: any SecretStore
    let book: NetworkBook
    let fileRoots: [String: URL]
    let bellHosts: Set<String>
    let now: @Sendable () -> UInt64

    static let schemas = [
        SyncTables.schema, StrayEntries.schema, DeviceBook.schema, EndBook.schema, EndBook.headSchema, OpeningKeys.schema, LocalPerson.schema, UnsavedPhrase.schema, People.requestSchema,
    ] + ChatProjection.schemas + MomentProjection.schemas + [
        FileService.schema, GroupBook.schema,
        KeptParcels.schema, NoteBook.schema, KeptAddresses.schema,
        NetworkBook.schema, setupSchema,
    ]
}

final class Node: Lifecycle {
    static let heartbeat: Duration = .seconds(10)

    private let network: IrohNetwork
    private let keeper: LinkKeeper
    private let engine: SyncEngine
    private let circle: Circle
    private let talk: FriendTalk
    private let courier: Courier
    private let notes: Notes
    private let chats: Chats
    private let shutdown: Shutdown

    static func open(_ person: LocalPerson, at place: Place, knowing known: [PeerDevice: DeviceAddress] = [:]) async throws(BurrowError) -> Burrow {
        let shutdown = Shutdown()
        do {
            return try await open(person, at: place, knowing: known, closing: shutdown)
        } catch {
            await shutdown.run()
            throw error
        }
    }

    private static func open(_ person: LocalPerson, at place: Place, knowing known: [PeerDevice: DeviceAddress], closing shutdown: Shutdown) async throws(BurrowError) -> Burrow {
        shutdown.add { place.store.close() }
        let choice = try await place.book.choice()
        let peer = person.peer
        let now = place.now
        let store = place.store
        let book = DeviceBook(store: store)
        let ends = EndBook(store: store)
        let opening = OpeningKeys(store: store, secrets: place.secrets)
        let membership = PeopleMembership(me: peer, book: book, ends: ends, opening: opening, records: RecordReader(), now: now)
        let hub = EventHub()
        let (history, devices, directory, list) = await MainActor.run {
            let directory = FriendDirectory(me: peer.person)
            return (HistoryStatus(), DeviceList(), directory, ChatList(directory: directory))
        }
        let local = LocalDevice(peer: peer, signer: person.signer)
        let boards: Boards
        do { boards = try await Boards.start(choice.boards) } catch { throw .unreachable }
        let lan = choice.options.localDiscovery ? LocalDiscovery.start() : nil
        await lan?.allow(!choice.options.relayOnly)
        shutdown.add { await lan?.stop() }
        let addresses = FriendAddresses(me: peer, boards: boards, lan: lan, keeping: KeptAddresses(store: store, now: now), now: now)
        for (device, address) in known { await addresses.learn(address, for: device, sequence: 0) }
        let deviceDirectory = PeopleDirectory(book: book, me: peer.person)
        let network: IrohNetwork
        do { network = try await IrohNetwork.start(device: local, directory: deviceDirectory, addresses: addresses, settings: choice.endpoint) } catch { throw .unreachable }
        shutdown.add { await network.close() }
        let router = ChannelRouter(network)
        let engine = SyncEngine(me: local, store: store, membership: membership, network: router.network(for: [SyncFrame.channel]), clock: HybridClock(device: peer.device, wall: now), hub: hub, history: history)
        shutdown.add { await engine.close() }
        let people = People(person: person, secrets: place.secrets, book: book, ends: ends, opening: opening, engine: engine, membership: membership, hub: hub, devices: devices, now: now)
        shutdown.add { await people.close() }
        membership.learner.attach { list in _ = try? await people.learn(list) }
        let circle = Circle(people: people, engine: engine, membership: membership, hub: hub, directory: directory, now: now)
        shutdown.add { await circle.close() }
        shutdown.add { await addresses.close() }
        let talk = FriendTalk(circle: circle, people: people, network: router.network(for: [FriendFrame.channel]), addresses: addresses)
        shutdown.add { await talk.close() }
        let files = FileService(me: peer, store: store, membership: membership, network: router.network(for: [FileFrame.channel]), roots: place.fileRoots, storage: place.folder.appending(path: "files"), now: now)
        shutdown.add { await files.close() }
        let groupBook = try GroupBook(me: peer.person, store: store)
        membership.roster.attach(groupBook)
        await engine.project(into: groupBook)
        let groups = GroupService(me: peer, engine: engine, people: people, files: files, book: groupBook, membership: membership, hub: hub, directory: directory)
        shutdown.add { await groups.close() }
        await addresses.attach(groups: groups)
        let chats = Chats(me: peer, engine: engine, store: store, membership: membership, files: files, groups: groups, hub: hub, list: list, history: history, now: now)
        shutdown.add { await chats.close() }
        await engine.project(into: chats.projection)
        await engine.project(into: chats.momentProjection)
        let announcements = try await announcements(choice)
        let strangers = Strangers.relayOnly(choice.relays, proxy: choice.proxy, board: announcements)
        let conversations = ConversationsArea(chats: chats)
        let doorbell = Doorbell(me: peer, engine: engine, membership: membership, proxied: choice.proxy != nil, knownHosts: place.bellHosts, relayOnly: choice.options.relayOnly, now: now)
        let ownRinger = OwnRinger(me: peer, engine: engine, store: store, membership: membership, doorbell: doorbell)
        shutdown.add { await ownRinger.close() }
        let live = LiveArea(me: peer, router: router, engine: engine, membership: membership, conversations: conversations, circle: circle, people: people, hub: hub, directory: directory, addresses: addresses, strangers: strangers, relays: SharedRelays(RelayServer.defaults), now: now) { await doorbell.ring($0, for: .call) }
        shutdown.add { await live.close() }
        let keeping = Keeping(me: peer, network: router.network(for: [KeepFrame.channel]), circle: membership.circle, keys: opening, kept: KeptParcels(store: store, now: now), delay: .seconds(3))
        shutdown.add { keeping.close() }
        let mailing = Mailing(me: peer, engine: engine, membership: membership, secrets: place.secrets, enabled: choice.options.mail, proxy: choice.proxy)
        shutdown.add { mailing.close() }
        network.whenRenewing { [weak mailing] in
            async let found: Void = boards.renew()
            async let announced: Void = announcements.renew()
            async let mailed: Void? = mailing?.renew()
            _ = await (found, announced, mailed)
        }
        let courier = Courier(me: peer, engine: engine, membership: membership, carriers: [keeping, mailing], doorbell: doorbell)
        shutdown.add { await courier.close() }
        let notes = Notes(me: peer, engine: engine, store: store, membership: membership, chats: chats, boards: boards, now: now)
        shutdown.add { await notes.close() }
        await engine.project(into: notes.book)
        try await engine.rebuild()
        let keeper = LinkKeeper(network: network)
        let reach = Reach(membership: membership, keeper: keeper, events: hub.subscribe(), learned: addresses.learned, lost: router.lost, written: await engine.written(), source: network, cutOffs: await lan?.cutOffs(), moved: { await Node.offerAgain(courier: courier, notes: notes) }) {
            await Node.catchUp(engine: engine, talk: talk, courier: courier, notes: notes)
        }
        shutdown.add { await reach.stop() }
        let node = Node(network: network, keeper: keeper, engine: engine, circle: circle, talk: talk, courier: courier, notes: notes, chats: chats, shutdown: shutdown)
        router.start()
        await engine.start()
        try await people.start()
        try await circle.start()
        await talk.start()
        await addresses.attach(circle)
        deviceDirectory.attach(people)
        await addresses.publish(from: network)
        try await groups.start()
        try await chats.start()
        await files.start(membershipChanges: await engine.membershipChanges())
        try await live.start()
        try await courier.start()
        try await notes.start()
        try await doorbell.set(choice.options.bells, heldBy: choice.options.bellHolders)
        reach.start()
        let waking = node.wakeUp()
        shutdown.add { waking.cancel() }
        return Burrow(
            identity: PeopleArea(people: people, network: network, address: { await addresses.reachableAddress() }) { peer, address in await addresses.learn(address, for: peer, sequence: 0) },
            friends: FriendsArea(circle: circle, talk: talk, addresses: addresses),
            groups: GroupsArea(service: groups),
            conversations: conversations,
            moments: MomentsArea(chats: chats, feed: await chats.momentFeed()),
            live: live,
            calls: live.calls,
            files: FilesArea(service: files),
            data: AppData(records: engine, statuses: live),
            network: NetworkArea(book: place.book, network: network, boards: boards, lan: lan, mailing: mailing, doorbell: doorbell, ownRinger: ownRinger),
            history: history,
            lifecycle: node,
            hub: hub
        )
    }

    private init(network: IrohNetwork, keeper: LinkKeeper, engine: SyncEngine, circle: Circle, talk: FriendTalk, courier: Courier, notes: Notes, chats: Chats, shutdown: Shutdown) {
        self.network = network
        self.keeper = keeper
        self.engine = engine
        self.circle = circle
        self.talk = talk
        self.courier = courier
        self.notes = notes
        self.chats = chats
        self.shutdown = shutdown
    }

    private func wakeUp() -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heartbeat)
                guard !Task.isCancelled, let self else { return }
                if await network.renewAfterSleep() { await catchUp() }
            }
        }
    }

    private static func announcements(_ choice: NetworkChoice) async throws(BurrowError) -> AnnouncementBoard {
        do { return try await AnnouncementBoard(relays: choice.servers[.nostrRelays, default: []], proxy: choice.proxy) } catch { throw .unreachable }
    }

    func catchUp() async {
        let start = ContinuousClock.now
        Trace(.link).note("catch-up: started")
        await network.renewAfterSleep()
        await network.dialAgain()
        async let dialed: Void = keeper.tryAllNow()
        async let caught: Void = Self.catchUp(engine: engine, talk: talk, courier: courier, notes: notes)
        _ = await (dialed, caught)
        Trace(.link).note("catch-up: finished in \(start.millisecondsSince) ms")
    }

    private static func catchUp(engine: SyncEngine, talk: FriendTalk, courier: Courier, notes: Notes) async {
        async let synced: Void = engine.catchUp()
        async let told: Void = talk.catchUp()
        async let carried: Void = courier.catchUp()
        async let noted: Void = notes.catchUp()
        _ = await (synced, told, carried, noted)
    }

    private static func offerAgain(courier: Courier, notes: Notes) async {
        await courier.offerEverything()
        await notes.offerUnstored()
    }

    func handOver(within limit: Duration) async {
        let start = ContinuousClock.now
        let deadline = start + limit
        let before = await unsent()
        let (over, end) = AsyncStream<Void>.makeStream()
        Task { [talk, courier, notes] in
            async let told: Void = talk.handOver()
            async let carried: Void = courier.handOver()
            async let noted: Void = notes.handOver()
            _ = await (told, carried, noted)
            end.finish()
        }
        let clock = Task {
            try? await Task.sleep(until: deadline)
            end.finish()
        }
        for await _ in over {}
        clock.cancel()
        while await chats.isSending(to: Set(network.linkedPaths().keys)), ContinuousClock.now < deadline, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
        Trace(.delivery).note("handed over: \(before) messages were only here, \(await unsent()) still are after \(start.millisecondsSince) ms")
    }

    private func unsent() async -> Int { (try? await chats.unsent())?.count ?? 0 }

    func settled(within limit: Duration) async -> Bool {
        let settled = await engine.settledWithOwnDevices(within: limit)
        await circle.refresh()
        return settled
    }

    func close() async { await shutdown.run() }
}
