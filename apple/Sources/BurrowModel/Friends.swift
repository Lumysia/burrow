import Foundation
import BurrowKit
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

@MainActor
open class Friends: ObservableObject {
    public enum Phase: Equatable, Sendable {
        case closed, opening, needsSetup, ready, removed
        case failed(String)

        var isFailure: Bool { if case .failed = self { true } else { false } }
    }

    public struct Linking: Equatable, Sendable {
        public var code = ""
        public var link = ""
        public var words: [String] = []
        public var confirmed = false

        public init(code: String = "", link: String = "", words: [String] = [], confirmed: Bool = false) {
            self.code = code
            self.link = link
            self.words = words
            self.confirmed = confirmed
        }
    }

    @Published public internal(set) var phase: Phase = .closed
    @Published public internal(set) var me: Person?
    @Published public internal(set) var invite = ""
    @Published public internal(set) var list = FriendList()
    @Published public internal(set) var blocked: [Person] = []
    @Published public internal(set) var devices: [OwnDevice] = []
    @Published public internal(set) var keeper = false
    @Published public internal(set) var recoveryPhrase: String?
    @Published public internal(set) var linking: Linking?
    @Published public var justLinked = false
    @Published public internal(set) var busy = false
    @Published public var notice: Notice?
    @Published public internal(set) var offline = false
    @Published public internal(set) var chatList: [ChatConversation] = []
    @Published public internal(set) var chats: [String: [ChatMessage]] = [:]
    @Published public var chatError: String?
    @Published public internal(set) var groups: [ChatGroup] = []
    @Published public internal(set) var chatTransfers: [String: ChatTransfer] = [:]
    @Published public internal(set) var moments: [Moment] = []
    @Published public internal(set) var momentsHaveEarlier = false
    @Published public internal(set) var invites: [Invite] = []
    @Published public internal(set) var mailboxes: [String] = []
    @Published public internal(set) var volunteerLink: String?
    @Published public internal(set) var push: [PushChoice] = []
    @Published public internal(set) var mail: MailSettings?
    @Published public internal(set) var mailStatus: MailStatus?
    @Published public internal(set) var historySync: HistorySync?

    public let look: Look
    public let relays: Relays
    public let defaults: UserDefaults
    public let log: @MainActor (String, String) -> Void
    public internal(set) var burrow: Burrow?
    public private(set) var folder: URL
    public private(set) var service: String?
    public private(set) var presence: Presence?
    private var friendsPresence: Presence?
    public var settingsObservers: [@MainActor () -> Void] = []
    var localSettings: [String: String]?
    var chatDownloads: [String: Task<Void, Never>] = [:]
    var chatHasEarlier: [String: Bool] = [:]
    var openChat: String?
    var ringsAsked: Set<String> = []
    var namingThisDevice = false
    var linkAnswer: CheckedContinuation<Bool, Never>?
    var setup: BurrowSetup?
    private let live: Bool
    private let logFolder: URL
    private var placed = false
    private var appWatched = false
    private var rebinds = 0
    private var opening: Task<Void, Never>?
    lazy var linkUi: BurrowLinkUi = LinkUi(owner: self)
    private lazy var events = Events(owner: self)

    public init(look: Look, relays: Relays, folder: URL = AppFolders.data(), logFolder: URL = AppFolders.logs(), defaults: UserDefaults = .standard,
                log: @escaping @MainActor (String, String) -> Void = { _, _ in }) {
        self.look = look
        self.relays = relays
        self.folder = folder
        self.logFolder = logFolder
        self.defaults = defaults
        self.log = log
        live = true
    }

    public init(look: Look, showing me: Person?, list: FriendList = FriendList(), phase: Phase = .ready, devices: [OwnDevice] = [],
                recoveryPhrase: String? = nil, blocked: [Person] = [], invite: String = "", linking: Linking? = nil) {
        let sample = FileManager.default.temporaryDirectory.appendingPathComponent("burrow-sample")
        self.look = look
        folder = sample
        relays = Relays(file: sample.appendingPathComponent("relays.json"))
        logFolder = sample
        defaults = UserDefaults(suiteName: "burrow-sample") ?? .standard
        log = { _, _ in }
        live = false
        self.me = me
        self.list = list
        self.phase = phase
        self.devices = devices
        self.keeper = true
        self.recoveryPhrase = recoveryPhrase
        self.blocked = blocked
        self.invite = invite
        self.linking = linking
    }

    public var ready: Bool { phase == .ready }
    public var name: String { me?.name ?? "" }
    public var avatar: Avatar? { me?.avatar }
    public var isLive: Bool { live }
    public var notOpenReason: String { offline ? "this identity stays offline" : "the circle is not open (\(phase))" }

    public func opened(_ action: String) -> Burrow? {
        if let burrow { return burrow }
        log("friends", "\(action): ignored, \(notOpenReason)")
        return nil
    }

    open func prepare() {}

    open func closing() async {}

    open func cleared() {}

    open func didOpen() {}

    public func place(folder: URL, service: String?, offline: Bool) {
        self.folder = folder
        self.service = service
        self.offline = offline
    }

    public func open() async {
        guard live else { return }
        if !placed {
            placed = true
            prepare()
        }
        guard !offline else { return }
        if let opening { return await opening.value }
        guard phase == .closed || phase.isFailure else { return }
        let task = Task { await start() }
        opening = task
        await task.value
        opening = nil
    }

    private func start() async {
        watchApp()
        startBurrowLog()
        Self.stayAwake()
        phase = .opening
        do {
            let config = BurrowConfig(scheme: look.scheme, network: relays.network,
                                      data: folder.appendingPathComponent("burrow-data", isDirectory: true).path, storageCap: storageCap)
            switch try await openBurrow(storage: try storage(), events: events, config: config) {
            case .ready(let burrow): adopt(burrow)
            case .needsSetup(let setup):
                self.setup = setup
                phase = .needsSetup
            }
        } catch {
            phase = .failed(String(describing: error))
        }
    }

    private func watchApp() {
        guard !appWatched else { return }
        appWatched = true
        #if os(macOS)
        let back = NSApplication.didBecomeActiveNotification
        #elseif canImport(UIKit)
        let back = UIApplication.willEnterForegroundNotification
        #endif
        NotificationCenter.default.addObserver(forName: back, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.catchUp() }
        }
    }

    private static var burrowLogStarted = false

    func startBurrowLog() {
        guard !Self.burrowLogStarted else { return }
        Self.burrowLogStarted = true
        do {
            try FileManager.default.createDirectory(at: logFolder, withIntermediateDirectories: true)
            try setLog(path: logFolder.appendingPathComponent("burrow.log").path, filter: nil)
        } catch {
            log("friends", "Burrow log not started: \(Self.reason(error))")
        }
    }

    #if os(macOS)
    private static var awake: NSObjectProtocol?
    #endif

    static func stayAwake() {
        #if os(macOS)
        guard awake == nil else { return }
        awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep], reason: "Friends stay reachable")
        #endif
    }

    private func storage() throws -> BurrowStorage {
        let place = folder.appendingPathComponent("burrow", isDirectory: true)
        let service = self.service ?? "\(Bundle.main.bundleIdentifier ?? "burrow").burrow"
        #if os(macOS)
        return try AppleStorage(service: service, folder: place, secrets: .files)
        #else
        return try AppleStorage(service: service, folder: place)
        #endif
    }

    open func catchUp() {
        guard let burrow else { return }
        Task {
            await burrow.catchUp()
            refresh()
        }
    }

    public func reload() async {
        await open()
        guard let burrow else { return }
        await burrow.catchUp()
        refresh()
    }

    public func setPresence(_ presence: Presence, friends: Presence? = nil) {
        self.presence = presence
        friendsPresence = friends
        me?.presence = presence
        sendPresence()
    }

    private func sendPresence() {
        guard let burrow, let presence else { return }
        do {
            try burrow.setPresence(presence: presence, friends: friendsPresence)
        } catch {
            notice = .failed(Self.reason(error))
        }
    }

    public func rebind(folder: URL, service: String?, offline: Bool = false) async {
        placed = true
        guard folder != self.folder || service != self.service || offline != self.offline else { return }
        rebinds += 1
        let request = rebinds
        if let opening { await opening.value }
        guard request == rebinds else { return }
        log("profiles", "switching identity\(offline ? " (offline)" : "")")
        await closing()
        guard request == rebinds else { return }
        if let burrow { try? await burrow.close() }
        guard request == rebinds else { return }
        burrow = nil
        setup = nil
        linking = nil
        linkAnswer?.resume(returning: false); linkAnswer = nil
        me = nil; invite = ""; list = FriendList(); blocked = []; devices = []; keeper = false
        recoveryPhrase = nil; notice = nil; justLinked = false; presence = nil; friendsPresence = nil
        clearChats()
        clearOwnState()
        cleared()
        phase = .closed
        place(folder: folder, service: service, offline: offline)
        await open()
    }

    public func forget() async {
        await closing()
        if let burrow {
            var forgotten = false
            await work {
                try await burrow.forgetThisDevice()
                forgotten = true
            }
            guard forgotten else { return }
        }
        burrow = nil
        setup = nil
        try? FileManager.default.removeItem(at: pictures)
        try? FileManager.default.removeItem(at: chatFiles)
        clearChats()
        clearOwnState()
        me = nil
        list = FriendList()
        blocked = []
        devices = []
        invite = ""
        phase = .closed
        await open()
    }

    public func work(_ body: @escaping @MainActor () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do {
            try await body()
            notice = nil
        } catch {
            notice = .failed(Self.reason(error))
            log("friends", Self.reason(error))
        }
    }

    public nonisolated static func reason(_ error: Error) -> String {
        switch error as? BurrowError {
        case .Key(let message)?: message
        case .Network(let message)?: message
        case .TheyNeedUpdate(let message)?: message
        case .WeNeedUpdate(let message)?: message
        case .Inner(let message)?: message
        case nil: error.localizedDescription
        }
    }

    public nonisolated static func isNetwork(_ error: Error) -> Bool {
        if case .Network? = error as? BurrowError { return true }
        return error is URLError
    }

    func adopt(_ burrow: Burrow) {
        self.burrow = burrow
        setup = nil
        phase = .ready
        invite = (try? burrow.invite()) ?? ""
        sendPresence()
        refresh()
        settingsSynced()
        loadInvites()
        loadPush()
        Task { await moveFormerAvatarFields() }
        Task { await loadGroups(); await loadConversations(); await loadMoments(); await loadMailboxes(); loadMail() }
        resumeDownloads()
        didOpen()
    }

    open func refresh() {
        guard let burrow else { return }
        let mine = try? burrow.me()
        if mine?.removed == true { phase = .removed }
        keeper = mine?.keeper ?? false
        let known = burrow.devices()
        nameThisDevice(known.map { (device: $0.device, label: $0.label, this: $0.this) })
        devices = known.map { OwnDevice($0) }
        ringThisDevice()
        me = mine.map { person($0.person, name: $0.profile?.name ?? "", profile: $0.profile, presence: presence ?? .online) }
        list = FriendList(
            friends: burrow.friends().map { friend in
                var person = self.person(friend.person, name: friend.name, profile: friend.profile, presence: friend.presence)
                apply(notes: friend.notes, to: &person)
                person.muted = friend.muted
                person.lastSeen = friend.lastSeen > 0 ? Date(timeIntervalSince1970: TimeInterval(friend.lastSeen)) : nil
                person.compat = friend.compat
                return person
            },
            requests: burrow.requests().map { person($0.person, name: $0.name, profile: nil, presence: .offline) },
            sent: burrow.sentRequests().map { person($0.person, name: "", profile: nil, presence: .offline) })
        blocked = burrow.blocked().filter(\.blocked).map { person($0.person, name: "", profile: nil, presence: .offline) }
        if let hash = mine?.profile?.picture { Task { if await keepPicture(hash) { refresh() } } }
        for friend in burrow.friends() {
            if let hash = friend.profile?.picture { Task { await keepPicture(hash) } }
        }
    }

    public func person(_ id: String) -> Person? {
        if let known = (list.friends + list.requests + list.sent + blocked).first(where: { $0.id == id }) { return known }
        return me?.id == id ? me : nil
    }

    public func stranger(_ id: String, name: String) -> Person {
        Person(id: id, username: name, friendCode: (try? personFriendCode(id: id)) ?? "", color: Look.color(forKey: id))
    }

    private func person(_ id: String, name: String, profile: Profile?, presence: Presence) -> Person {
        Person(id: id, username: name, name: profile?.name ?? "", friendCode: (try? personFriendCode(id: id)) ?? "",
               color: Look.background(profile?.fields[Look.Fields.color]) ?? Look.color(forKey: id), presence: presence,
               avatar: profile.flatMap(Avatar.init))
    }

    open func handle(_ event: BurrowEvent) {
        switch event {
        case .presence(let person, _, let presence):
            if presence != .offline { resumeDownloads(from: person) }
        case .profile(_, let profile):
            if let hash = profile.picture { Task { await keepPicture(hash) } }
        case .thisDeviceRemoved:
            phase = .removed
        case .message(let person, let entry, _):
            chatMessage(from: person, entry)
        case .delivered(let person, let ids):
            chatDelivered(to: person, ids: ids)
        case .held(let person, let ids):
            chatHeld(for: person, ids: ids)
        case .groupChanged:
            groupChanged()
        case .history(let person, let added):
            historyArrived(added)
            chatHistoryChanged(person)
        case .syncing(_, let conversations, let messages):
            historyComing(conversations: conversations, messages: messages)
        case .edited(let person, let entry):
            chatEdited(in: person, entry)
        case .retracted(let person, let id):
            chatRetracted(in: person, id: id)
        case .read(let person, let reader, let upTo):
            chatRead(in: person, reader: reader, upTo: upTo)
        case .moment(let moment):
            momentChanged(moment)
        case .momentDeleted(let moment):
            momentDeleted(moment)
        case .mailChanged(let status):
            mailStatus = status
        case .synced:
            settingsSynced()
            loadInvites()
        default:
            break
        }
        refresh()
    }

    func clearOwnState() {
        moments = []
        momentsHaveEarlier = false
        invites = []
        mailboxes = []
        volunteerLink = nil
        push = []
        mail = nil
        mailStatus = nil
        historySync = nil
    }

    func showCode(_ code: String, link: String) {
        linking = Linking(code: code, link: link)
    }

    func confirmWords(_ words: [String]) async -> Bool {
        linking = Linking(code: linking?.code ?? "", link: linking?.link ?? "", words: words)
        return await withCheckedContinuation { continuation in
            linkAnswer?.resume(returning: false)
            linkAnswer = continuation
        }
    }
}

private final class Events: BurrowEvents, @unchecked Sendable {
    weak var owner: Friends?

    init(owner: Friends) { self.owner = owner }

    func event(event: BurrowEvent) {
        let owner = self.owner
        Task { @MainActor in owner?.handle(event) }
    }
}

private final class LinkUi: BurrowLinkUi, @unchecked Sendable {
    weak var owner: Friends?

    init(owner: Friends) { self.owner = owner }

    func showCode(code: String, link: String) {
        let owner = self.owner
        Task { @MainActor in owner?.showCode(code, link: link) }
    }

    func confirmWords(words: [String]) async -> Bool {
        guard let owner = await MainActor.run(body: { self.owner }) else { return false }
        return await owner.confirmWords(words)
    }
}
