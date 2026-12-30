import Foundation
import Synchronization

public enum BurrowEvent: Sendable {
    case messageReceived(Message, isMuted: Bool, isFromMe: Bool)
    case messageChanged(Message)
    case appMessageReceived(Message, isFromMe: Bool)
    case historyChanged
    case friendRequestReceived(Introduction)
    case friendAccepted(PersonID)
    case friendRemoved(PersonID)
    case profileChanged(PersonID)
    case presenceChanged(PersonID, Presence)
    case groupChanged(GroupID)
    case addedToGroup(GroupID, by: PersonID)
    case momentPosted(Moment)
    case momentChanged(MomentID)
    case commentReceived(MomentComment, on: Moment, isMuted: Bool)
    case recordsChanged(KindName)
    case devicesChanged
    case deviceRequested(DeviceRequest)
    case identityChanged(PersonID)
    case identityConflict(PersonID)
    case deviceForked(PeerDevice)
    case roomGuestsChanged(RoomID, [PeerDevice])
    case storageFull
    case peerNeedsUpdate(PersonID)
    case appNeedsUpdate(PersonID)
}

package final class EventHub: Sendable {
    private let subscribers = Mutex<[UUID: AsyncStream<BurrowEvent>.Continuation]>([:])

    package init() {}

    package func subscribe() -> AsyncStream<BurrowEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<BurrowEvent>.makeStream()
        continuation.onTermination = { [weak self] _ in
            _ = self?.subscribers.withLock { $0.removeValue(forKey: id) }
        }
        subscribers.withLock { $0[id] = continuation }
        return stream
    }

    package func publish(_ event: BurrowEvent) {
        for continuation in subscribers.withLock({ Array($0.values) }) {
            continuation.yield(event)
        }
    }

    package func finish() {
        for continuation in subscribers.withLock({ subscribers in
            defer { subscribers = [:] }
            return Array(subscribers.values)
        }) {
            continuation.finish()
        }
    }
}

public final class Burrow: Sendable {
    public let identity: any Identity
    public let friends: any Friends
    public let groups: any Groups
    public let conversations: any Conversations
    public let moments: any Moments
    public let live: any Live
    public let calls: any Calls
    public let files: any Files
    public let data: AppData
    public let network: any NetworkControl
    public let history: HistoryStatus
    private let lifecycle: any Lifecycle
    private let hub: EventHub

    package init(
        identity: any Identity,
        friends: any Friends,
        groups: any Groups,
        conversations: any Conversations,
        moments: any Moments,
        live: any Live,
        calls: any Calls,
        files: any Files,
        data: AppData,
        network: any NetworkControl,
        history: HistoryStatus,
        lifecycle: any Lifecycle,
        hub: EventHub
    ) {
        self.identity = identity
        self.friends = friends
        self.groups = groups
        self.conversations = conversations
        self.moments = moments
        self.live = live
        self.calls = calls
        self.files = files
        self.data = data
        self.network = network
        self.history = history
        self.lifecycle = lifecycle
        self.hub = hub
    }

    public func events() -> AsyncStream<BurrowEvent> { hub.subscribe() }

    public func catchUp() async { await lifecycle.catchUp() }

    public func handOver(within limit: Duration = .seconds(20)) async { await lifecycle.handOver(within: limit) }

    package func settled(within limit: Duration) async -> Bool {
        await lifecycle.settled(within: limit)
    }

    public func close() async {
        await lifecycle.close()
        hub.finish()
    }
}

public struct BurrowConfiguration: Sendable {
    public var folder: URL
    public var secrets: SecretStorage
    public var identityName: String
    public var network: NetworkOptions
    public var fileRoots: [String: URL]
    public var bellHosts: Set<String>

    public init(folder: URL, secrets: SecretStorage, identityName: String = "default", network: NetworkOptions = NetworkOptions(), fileRoots: [String: URL] = [:], bellHosts: Set<String> = []) {
        self.folder = folder
        self.secrets = secrets
        self.identityName = identityName
        self.network = network
        self.fileRoots = fileRoots
        self.bellHosts = bellHosts
    }
}

public struct NewIdentity: Sendable {
    public let burrow: Burrow
    public let recoveryPhrase: RecoveryPhrase

    public init(burrow: Burrow, recoveryPhrase: RecoveryPhrase) {
        self.burrow = burrow
        self.recoveryPhrase = recoveryPhrase
    }
}

public protocol Setup: Sendable {
    func create(_ profile: Profile, deviceName: String) async throws(BurrowError) -> NewIdentity
    func link(deviceName: String) -> any Linking
    func recover(_ phrase: RecoveryPhrase, deviceName: String) async throws(BurrowError) -> Burrow
}

public enum Opened: Sendable {
    case ready(Burrow)
    case needsSetup(any Setup)
}
