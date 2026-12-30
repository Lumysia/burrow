import Foundation

public struct LinkCode: Hashable, Sendable {
    public let bytes: Data
    public let shortCode: String

    public init(bytes: Data, shortCode: String) {
        self.bytes = bytes
        self.shortCode = shortCode
    }
}

public struct DeviceRequest: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let name: String
    public let via: DeviceID

    public init(id: UUID = UUID(), name: String, via: DeviceID) {
        self.id = id
        self.name = name
        self.via = via
    }
}

public enum LinkingStep: Sendable {
    case showCode(LinkCode)
    case compare(words: [String])
    case waitingForKeeper(keeper: String)
    case linked(Device)
    case catchingUp
    case ready(Burrow)
}

public protocol Linking: Sendable {
    var steps: AsyncThrowingStream<LinkingStep, any Error> { get }
    func confirm(wordsMatch: Bool) async
    func approve(with phrase: RecoveryPhrase) async throws(BurrowError)
    func cancel() async
}

public protocol Identity: Sendable {
    var me: PersonID { get }
    var thisDevice: DeviceID { get }
    var devices: DeviceList { get }
    func owner(of device: DeviceID) async -> PersonID?
    func myProfile() async -> Profile
    func updateProfile(_ profile: Profile) async throws(BurrowError)
    func addDevice(scanned code: LinkCode) -> any Linking
    func approve(_ request: DeviceRequest) async throws(BurrowError)
    func deny(_ request: DeviceRequest) async
    func removeDevice(_ device: DeviceID) async throws(BurrowError)
    func handOverKeeper(to device: DeviceID) async throws(BurrowError)
    func takeOverKeeper(with phrase: RecoveryPhrase) async throws(BurrowError)
    func renameDevice(_ device: DeviceID, to name: String, color: String?) async throws(BurrowError)
    func replaceRootKey() async throws(BurrowError) -> RecoveryPhrase
    func recoveryPhrase() async throws(BurrowError) -> RecoveryPhrase
    func unsavedRecoveryPhrase() async throws(BurrowError) -> RecoveryPhrase?
    func confirmRecoveryPhraseSaved() async throws(BurrowError)
    func safetyCode(with person: PersonID) async throws(BurrowError) -> SafetyCode
    func confirmIdentity(of person: PersonID) async throws(BurrowError)
    func forgetThisDevice() async throws(BurrowError) -> Bool
}

public protocol Friends: Sendable {
    var directory: FriendDirectory { get }
    func invites() async -> [Invite]
    func makeInvite(uses: Int?, validFor: Duration) async throws(BurrowError) -> Invite
    func revokeInvite(_ invite: Invite) async throws(BurrowError)
    func lookUp(invite link: URL) async throws(BurrowError) -> Introduction
    func lookUp(code: FriendCode) async throws(BurrowError) -> Introduction
    func sendRequest(to introduction: Introduction) async throws(BurrowError)
    func accept(_ person: PersonID) async throws(BurrowError)
    func decline(_ person: PersonID) async throws(BurrowError)
    func remove(_ person: PersonID) async throws(BurrowError)
    func setBlocked(_ blocked: Bool, _ person: PersonID) async throws(BurrowError)
    func setMuted(_ muted: Bool, _ person: PersonID) async throws(BurrowError)
    func setNickname(_ nickname: String?, for person: PersonID) async throws(BurrowError)
    func setFindableByFriendCode(_ findable: Bool) async throws(BurrowError)
    func friendCode() async throws(BurrowError) -> FriendCode
    func resetFriendCode() async throws(BurrowError) -> FriendCode
}

public protocol Groups: Sendable {
    func create(name: String, members: [GroupMember]) async throws(BurrowError) -> GroupID
    func add(_ person: PersonID, as role: GroupRole, to group: GroupID) async throws(BurrowError)
    func remove(_ person: PersonID, from group: GroupID) async throws(BurrowError)
    func setRole(_ role: GroupRole, of person: PersonID, in group: GroupID) async throws(BurrowError)
    func rename(_ group: GroupID, to name: String) async throws(BurrowError)
    func setAvatar(_ avatar: FileRef?, of group: GroupID) async throws(BurrowError)
    func setMuted(_ muted: Bool, _ group: GroupID) async throws(BurrowError)
    func leave(_ group: GroupID) async throws(BurrowError)
}

public protocol Conversations: Sendable {
    var list: ChatList { get }
    func open(_ scope: Scope) async -> ConversationView
    func messages(of kinds: Set<KindName>, in scope: Scope, newest limit: Int?) async throws(BurrowError) -> [Message]
    func unsent() async throws(BurrowError) -> [MessageID]
    func send(_ draft: Draft, to scope: Scope) async throws(BurrowError) -> MessageID
    func edit(_ message: MessageID, to content: MessageContent) async throws(BurrowError)
    func retract(_ message: MessageID) async throws(BurrowError)
    func deleteForMe(_ message: MessageID) async throws(BurrowError)
    func clear(_ scope: Scope) async throws(BurrowError)
    func hide(_ scope: Scope) async throws(BurrowError)
    func markRead(in scope: Scope) async throws(BurrowError)
    func search(_ text: String, in scope: Scope?) async throws(BurrowError) -> [Message]
    func setReadReceipts(_ enabled: Bool) async throws(BurrowError)
}

extension Conversations {
    public func messages(of kinds: Set<KindName>, in scope: Scope) async throws(BurrowError) -> [Message] {
        try await messages(of: kinds, in: scope, newest: nil)
    }
}

public protocol Moments: Sendable {
    var feed: MomentFeed { get }
    func post(_ text: String, attachments: [AttachmentDraft], payload: AppPayload?, authorNote: AppPayload?, to audience: MomentAudience) async throws(BurrowError) -> MomentID
    func posts(by person: PersonID) async throws(BurrowError) -> [Moment]
    func share(_ moment: MomentID, with people: Set<PersonID>) async throws(BurrowError)
    func delete(_ moment: MomentID) async throws(BurrowError)
    func comment(_ text: String, attachments: [AttachmentDraft], replyTo: CommentID?, on moment: MomentID) async throws(BurrowError)
    func deleteComment(_ comment: CommentID, on moment: MomentID) async throws(BurrowError)
    func setLiked(_ liked: Bool, _ moment: MomentID) async throws(BurrowError)
}

extension Moments {
    public func post(_ text: String, attachments: [AttachmentDraft], to audience: MomentAudience) async throws(BurrowError) -> MomentID {
        try await post(text, attachments: attachments, payload: nil, authorNote: nil, to: audience)
    }

    public func post(_ text: String, attachments: [AttachmentDraft], payload: AppPayload?, to audience: MomentAudience) async throws(BurrowError) -> MomentID {
        try await post(text, attachments: attachments, payload: payload, authorNote: nil, to: audience)
    }

    public func comment(_ text: String, on moment: MomentID) async throws(BurrowError) {
        try await comment(text, attachments: [], replyTo: nil, on: moment)
    }
}

public protocol Live: Sendable {
    var incomingChannels: AsyncStream<any Channel> { get }
    func setActivity(_ payload: Data?) async throws(BurrowError)
    func setHiddenFromFriends(_ hidden: Bool) async throws(BurrowError)
    func openChannel(_ name: ChannelName, to peer: PeerDevice) async throws(BurrowError) -> any Channel
    func openRoom(access: RoomAccess, guestLimit: Int?) async throws(BurrowError) -> any FriendRoom
    func join(_ ticket: RoomTicket) async throws(BurrowError) -> any JoinedRoom
    func publicRooms(in topics: [RoomTopic]) -> AsyncStream<[PublicRoom]>
    func openPublicRoom(topics: [RoomTopic], details: Data, guestLimit: Int?) async throws(BurrowError) -> any PublicRoomHost
    func join(_ room: PublicRoom) async throws(BurrowError) -> any JoinedRoom
}

public protocol Files: Sendable {
    func add(_ source: FileSource, readers: FileReaders) async throws(BurrowError) -> FileRef
    func fetch(_ file: FileRef, to destination: FileLocation, route: FetchRoute) -> any FileFetch
    func moved(_ file: FileRef, to location: FileLocation) async -> Bool
    func stopOffering(_ file: FileRef) async
    func setStorageLimit(_ bytes: UInt64?) async throws(BurrowError)
    func keepAttachments(_ keeping: AttachmentKeeping?) async
}

extension Files {
    public func fetch(_ file: FileRef, to destination: FileLocation) -> any FileFetch {
        fetch(file, to: destination, route: .any)
    }
}

public protocol NetworkControl: Sendable {
    func settings() async -> NetworkSettings
    func update(_ options: NetworkOptions) async throws(BurrowError)
    func bellReader() async throws(BurrowError) -> BellReader
    func ringOwnDevices(for ring: OwnRing) async
    func probe(_ url: URL, for list: ServerList, token: String?) async -> ProbeResult
    func add(_ url: URL, to list: ServerList, token: String?) async throws(BurrowError)
    func remove(_ url: URL, from list: ServerList) async throws(BurrowError)
    func restoreDefaults(_ list: ServerList) async throws(BurrowError)
    func replaceMailAccount() async throws(BurrowError) -> String
    func health() -> AsyncStream<[ServerHealth]>
    func check() async -> NetworkReport
}

package protocol Lifecycle: Sendable {
    func catchUp() async
    func handOver(within limit: Duration) async
    func settled(within limit: Duration) async -> Bool
    func close() async
}
