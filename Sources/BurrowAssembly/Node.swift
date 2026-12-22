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
    let now: @Sendable () -> UInt64

    static let schemas = [
        SyncTables.schema, DeviceBook.schema, EndBook.schema, OpeningKeys.schema, LocalPerson.schema, People.requestSchema,
        ChatProjection.schema, ChatProjection.keptSchema, MomentProjection.schema, FileService.schema, GroupBook.schema,
        KeptParcels.schema, NoteBook.schema, KeptAddresses.schema,
        NetworkBook.schema,
    ]
}

final class Node: Lifecycle {
    let store: Store
    let network: IrohNetwork
    let boards: Boards
    let lan: (any LocalNetwork)?
    let keeper: LinkKeeper
    let engine: SyncEngine
    let people: People
    let circle: Circle
    let talk: FriendTalk
    let addresses: FriendAddresses
    let groups: GroupService
    let chats: Chats
    let files: FileService
    let live: LiveArea
    let courier: Courier
    let keeping: Keeping
    let notes: Notes
    let reach: Reach

    static func open(_ person: LocalPerson, at place: Place, knowing known: [PeerDevice: DeviceAddress] = [:]) async throws(BurrowError) -> Burrow {
        let choice = try place.book.choice()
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
        let addresses = FriendAddresses(me: peer, boards: boards, lan: lan, keeping: KeptAddresses(store: store, now: now), now: now)
        for (device, address) in known { await addresses.learn(address, for: device, sequence: 0) }
        let deviceDirectory = PeopleDirectory(book: book, me: peer.person)
        let network: IrohNetwork
        do { network = try await IrohNetwork.start(device: local, directory: deviceDirectory, addresses: addresses, settings: choice.endpoint) } catch { throw .unreachable }
        let router = ChannelRouter(network)
        let engine = SyncEngine(me: local, store: store, membership: membership, network: router.network(for: [SyncFrame.channel]), clock: HybridClock(device: peer.device, wall: now), hub: hub, history: history)
        let people = People(person: person, secrets: place.secrets, book: book, ends: ends, opening: opening, engine: engine, membership: membership, hub: hub, devices: devices, now: now)
        membership.learner.attach { list in _ = try? await people.learn(list) }
        let circle = Circle(people: people, engine: engine, membership: membership, hub: hub, directory: directory, now: now)
        let talk = FriendTalk(circle: circle, people: people, network: router.network(for: [FriendFrame.channel]), addresses: addresses)
        let files = FileService(me: peer, store: store, membership: membership, network: router.network(for: [FileFrame.channel]), roots: place.fileRoots, storage: place.folder.appending(path: "files"), now: now)
        let groupBook = try GroupBook(me: peer.person, store: store)
        membership.roster.attach(groupBook)
        await engine.project(into: groupBook)
        let groups = GroupService(me: peer, engine: engine, people: people, files: files, book: groupBook, membership: membership, hub: hub, directory: directory)
        await addresses.attach(groups: groups)
        let chats = Chats(me: peer, engine: engine, store: store, membership: membership, files: files, groups: groups, hub: hub, list: list, history: history, now: now)
        await engine.project(into: chats.projection)
        await engine.project(into: chats.momentProjection)
        let strangers = Strangers.relayOnly(choice.relays, proxy: choice.proxy, board: try await announcements(choice))
        let live = LiveArea(me: peer, router: router, engine: engine, circle: circle, hub: hub, directory: directory, addresses: addresses, strangers: strangers, now: now)
        let keeping = Keeping(me: peer, network: router.network(for: [KeepFrame.channel]), circle: membership.circle, keys: opening, kept: KeptParcels(store: store, now: now), delay: .seconds(3))
        let mailing = Mailing(me: peer, engine: engine, membership: membership, secrets: place.secrets, enabled: choice.options.mail, proxy: choice.proxy)
        let doorbell = Doorbell(me: peer, engine: engine, membership: membership, proxied: choice.proxy != nil, now: now)
        let courier = Courier(me: peer, engine: engine, membership: membership, carriers: [keeping, mailing], doorbell: doorbell)
        let notes = Notes(me: peer, engine: engine, store: store, membership: membership, chats: chats, boards: boards, now: now)
        await engine.project(into: notes.book)
        try await engine.rebuild()
        let keeper = LinkKeeper(network: network)
        let node = Node(
            store: place.store, network: network, boards: boards, lan: lan, keeper: keeper, engine: engine, people: people, circle: circle, talk: talk, addresses: addresses,
            groups: groups, chats: chats, files: files, live: live, courier: courier, keeping: keeping, notes: notes,
            reach: Reach(membership: membership, keeper: keeper, events: hub.subscribe(), learned: addresses.learned, lost: router.lost, written: await engine.written(), source: network) {
                await Node.catchUp(engine: engine, talk: talk, courier: courier, notes: notes)
            }
        )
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
        try await doorbell.setTarget(choice.options.pushURL)
        node.reach.start()
        return Burrow(
            identity: PeopleArea(people: people, network: network, address: { await addresses.reachableAddress() }) { peer, address in await addresses.learn(address, for: peer, sequence: 0) },
            friends: FriendsArea(circle: circle, talk: talk, addresses: addresses),
            groups: GroupsArea(service: groups),
            conversations: ConversationsArea(chats: chats),
            moments: MomentsArea(chats: chats, feed: await chats.momentFeed()),
            live: live,
            files: FilesArea(service: files),
            data: AppData(records: engine, statuses: live),
            network: NetworkArea(book: place.book, network: network, boards: boards, mailing: mailing, doorbell: doorbell),
            history: history,
            lifecycle: node,
            hub: hub
        )
    }

    private init(
        store: Store, network: IrohNetwork, boards: Boards, lan: (any LocalNetwork)?, keeper: LinkKeeper, engine: SyncEngine, people: People, circle: Circle, talk: FriendTalk, addresses: FriendAddresses,
        groups: GroupService, chats: Chats, files: FileService, live: LiveArea, courier: Courier, keeping: Keeping, notes: Notes, reach: Reach
    ) {
        self.store = store
        self.network = network
        self.boards = boards
        self.lan = lan
        self.keeper = keeper
        self.engine = engine
        self.people = people
        self.circle = circle
        self.talk = talk
        self.addresses = addresses
        self.groups = groups
        self.chats = chats
        self.files = files
        self.live = live
        self.courier = courier
        self.keeping = keeping
        self.notes = notes
        self.reach = reach
    }

    private static func announcements(_ choice: NetworkChoice) async throws(BurrowError) -> AnnouncementBoard {
        do { return try await AnnouncementBoard(relays: choice.servers[.nostrRelays, default: []], proxy: choice.proxy) } catch { throw .unreachable }
    }

    func catchUp() async {
        let start = ContinuousClock.now
        Trace(.link).note("catch-up: started")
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

    func settled(within limit: Duration) async -> Bool {
        let settled = await engine.settledWithOwnDevices(within: limit)
        await circle.refresh()
        return settled
    }

    func close() async {
        await reach.stop()
        await courier.close()
        await notes.close()
        keeping.close()
        await live.close()
        await chats.close()
        await files.close()
        await groups.close()
        await talk.close()
        await addresses.close()
        await circle.close()
        await people.close()
        await engine.close()
        await network.close()
        await lan?.stop()
        store.close()
    }
}
