import BurrowCore
import BurrowTestSupport
import Foundation
import Synchronization

@MainActor
public final class FakeBurrow: Sendable {
    public nonisolated let me: PersonID
    public nonisolated let thisDevice: DeviceID
    public nonisolated let devices: DeviceList
    public nonisolated let directory: FriendDirectory
    public nonisolated let list: ChatList
    public nonisolated let feed: MomentFeed
    public nonisolated let historyStatus: HistoryStatus
    public var deliveryStep: Duration = .milliseconds(600)

    nonisolated let hub = EventHub()
    nonisolated let calls = FakeCalls()
    nonisolated let relayOnlyFiles = Mutex(false)
    nonisolated let incoming = AsyncStream<any Channel>.makeStream()
    var profile: Profile
    var deviceEntries: [Device]
    var phrase = RecoveryPhrase(root: Randomness.bytes(RecoveryPhrase.rootByteCount))
    var unsavedPhrase: RecoveryPhrase?
    var messages: [Scope: [Message]] = [:]
    var hiddenAt: [Scope: Date] = [:]
    var views: [Scope: ConversationView] = [:]
    var moments: [MomentID: Moment] = [:]
    var openInvites: [Invite] = []
    var findableByFriendCode = true
    var friendCodeSalt = Randomness.bytes(FriendCode.saltBytes)
    var readReceipts = true
    var hiddenFromFriends = false
    var activity: Data?
    var networkOptions = NetworkOptions()
    public internal(set) var ownRings: [OwnRing] = []
    let bellSecret = Randomness.bytes(32)
    var servers = FakeBurrow.defaultServers
    var unreachableServers: Set<URL> = []
    var serverTokens: [ServerList: [URL: String]] = [:]
    var mailAddress: String? = "a1b2c3@chatmail.example.net"
    var storedFiles: [FileID: URL] = [:]
    var placedFiles: [FileID: URL] = [:]
    private let temporary = TemporaryFolder("burrow-fake")
    var copiedFiles: URL { temporary.url }
    public var fileRoots: [String: URL] = [:]
    var storageLimit: UInt64?
    public internal(set) var attachmentKeeping: AttachmentKeeping?
    var kinds: [KindName: KindDescriptor] = [:]
    var records: [KindName: RecordState] = [:]
    var recordWatchers: [KindName: [UUID: AsyncStream<RecordState>.Continuation]] = [:]
    var sharedRecords: [KindName: [PersonID: RecordState]] = [:]
    var sharedWatchers: [KindName: [UUID: AsyncStream<PersonID>.Continuation]] = [:]
    var statuses: [KindName: [String: StatusEntry<Data>]] = [:]
    var statusWatchers: [KindName: [UUID: AsyncStream<[StatusEntry<Data>]>.Continuation]] = [:]
    var rooms: [RoomID: FakeRoom] = [:]
    var retiredTickets: [RoomTicket] = []
    var listings: [PublicRoom] = []
    var listingWatchers: [UUID: (topics: [RoomTopic], continuation: AsyncStream<[PublicRoom]>.Continuation)] = [:]
    private var nextSequence: UInt64 = 1

    public init(_ scenario: FakeScenario = .sample) {
        me = scenario.me
        thisDevice = scenario.devices.first { $0.isThisDevice }?.id ?? .random()
        profile = scenario.profile
        deviceEntries = scenario.devices
        devices = DeviceList()
        historyStatus = HistoryStatus()
        directory = FriendDirectory(me: scenario.me)
        list = ChatList(directory: directory)
        let pages = PageSource()
        feed = MomentFeed { before, limit throws(BurrowError) in await pages.moments(before, limit) }
        pages.owner = self
        devices.update(scenario.devices)
        for person in scenario.people { directory.update(person) }
        for group in scenario.groups { directory.update(group) }
        for message in scenario.messages { store(message) }
        for moment in scenario.moments {
            moments[moment.id] = moment
            feed.apply(moment)
        }
    }

    public private(set) lazy var burrow = Burrow(
        identity: self,
        friends: self,
        groups: self,
        conversations: self,
        moments: self,
        live: self,
        calls: self,
        files: self,
        data: AppData(records: self, statuses: self),
        network: self,
        history: historyStatus,
        lifecycle: self,
        hub: hub
    )

    public static func open(needsSetup: Bool = false) -> Opened {
        needsSetup ? .needsSetup(FakeSetup()) : .ready(FakeBurrow().burrow)
    }

    static let defaultServers: [ServerList: [Server]] = [
        .relays: [Server(url: URL(string: "https://relay-a.example.net")!, isDefault: true), Server(url: URL(string: "https://relay-b.example.net")!, isDefault: true)],
        .nostrRelays: [Server(url: URL(string: "wss://nostr.example.net")!, isDefault: true)],
        .pkarrRelays: [Server(url: URL(string: "https://pkarr.example.net")!, isDefault: true)],
    ]

    func makeMessageID(in scope: Scope) -> MessageID {
        defer { nextSequence += 1 }
        return MessageID(scope: scope, author: thisDevice, sequence: nextSequence)
    }

    func message(_ id: MessageID) -> Message? {
        messages[id.scope]?.first { $0.id == id }
    }

    func store(_ message: Message) {
        var stored = messages[message.id.scope, default: []]
        if let index = stored.firstIndex(where: { $0.id == message.id }) {
            stored[index] = message
        } else {
            stored.append(message)
            stored.sort { ($0.sentAt, $0.id.sequence) < ($1.sentAt, $1.id.sequence) }
        }
        messages[message.id.scope] = stored
        if !isReadByApp(message) { views[message.id.scope]?.apply(message) }
        refresh(message.id.scope)
    }

    func isReadByApp(_ message: Message) -> Bool {
        guard case .app(let payload) = message.content else { return false }
        return kinds[payload.kind]?.isReadByApp ?? false
    }

    func shownMessages(in scope: Scope) -> [Message] {
        messages[scope, default: []].filter { !isReadByApp($0) }
    }

    func refresh(_ scope: Scope) {
        let stored = shownMessages(in: scope)
        list.update(ConversationSummary(
            scope: scope,
            last: stored.last,
            unread: stored.filter { !$0.isRead && $0.sender != me }.count,
            isHidden: hiddenAt[scope].map { (stored.last?.sentAt ?? .distantPast) <= $0 } ?? false
        ))
    }

    func change(_ id: MessageID, _ update: (inout Message) -> Void) throws(BurrowError) {
        guard var message = message(id) else { throw .notFound }
        update(&message)
        store(message)
        hub.publish(.messageChanged(message))
    }

    func person(_ id: PersonID) throws(BurrowError) -> Person {
        guard let person = directory.person(id) else { throw .notFound }
        return person
    }

    func group(_ id: GroupID) throws(BurrowError) -> ChatGroup {
        guard let group = directory.groups[id] else { throw .notFound }
        return group
    }

    func deliver(_ id: MessageID) {
        Task { [deliveryStep] in
            for step in [Delivery.held(.ownDevice), .received] {
                try? await Task.sleep(for: deliveryStep)
                try? change(id) { $0.delivery = max($0.delivery ?? .local, step) }
            }
        }
    }

    func pageOfMessages(in scope: Scope, before: Message?, limit: Int) -> MessagePage {
        let stored = shownMessages(in: scope)
        let end = before.flatMap { anchor in stored.firstIndex { $0.id == anchor.id } } ?? stored.endIndex
        let start = max(stored.startIndex, end - limit)
        return MessagePage(messages: Array(stored[start..<end]), hasOlder: start > stored.startIndex)
    }

    func pageOfMoments(before: Moment?, limit: Int) -> MomentPage {
        let ordered = moments.values.sorted(by: MomentFeed.newestFirst)
        let start = before.flatMap { anchor in ordered.firstIndex { $0.id == anchor.id }.map { $0 + 1 } } ?? 0
        let end = min(ordered.count, start + limit)
        return MomentPage(moments: Array(ordered[start..<end]), hasOlder: end < ordered.count)
    }
}

@MainActor
final class PageSource: Sendable {
    weak var owner: FakeBurrow?

    nonisolated init() {}

    func moments(_ before: Moment?, _ limit: Int) -> MomentPage {
        owner?.pageOfMoments(before: before, limit: limit) ?? MomentPage(moments: [], hasOlder: false)
    }
}
