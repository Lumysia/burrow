import Foundation

public enum BurrowError: Error, Hashable, Sendable {
    case notFound
    case notAllowed
    case tooLarge(limit: Int)
    case invalid
    case unregisteredKind(KindName)
    case wrongCategory(KindName)
    case unreachable
    case peerNeedsUpdate
    case appNeedsUpdate
    case storageFull
    case store(StoreError)
    case closed
}

public struct RoomTicket: Hashable, Sendable, Codable {
    public let bytes: Data

    public init(bytes: Data) {
        self.bytes = bytes
    }
}

public struct JoinRequest: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let guest: PeerDevice

    public init(id: UUID = UUID(), guest: PeerDevice) {
        self.id = id
        self.guest = guest
    }
}

public protocol HostedRoom: Sendable {
    var id: RoomID { get }
    var ticket: RoomTicket { get }
    var requests: AsyncStream<JoinRequest> { get }
    var guests: AsyncStream<[PeerDevice]> { get }
    func admit(_ request: JoinRequest) async throws(BurrowError) -> any Channel
    func deny(_ request: JoinRequest) async
    func remove(_ guest: PeerDevice) async
    func close() async
}

public protocol JoinedRoom: Sendable {
    var id: RoomID { get }
    var host: PeerDevice { get }
    var channel: any Channel { get }
    func leave() async
}

public struct FileProgress: Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case running(sources: Int)
        case paused
        case waitingForSource
        case done
        case failed(BurrowError)
    }

    public let total: UInt64
    public var reusedLocally: UInt64
    public var downloaded: UInt64
    public var state: State

    public init(total: UInt64, reusedLocally: UInt64, downloaded: UInt64, state: State) {
        self.total = total
        self.reusedLocally = reusedLocally
        self.downloaded = downloaded
        self.state = state
    }

    public var toDownload: UInt64 { total - reusedLocally - downloaded }
}

public protocol FileFetch: Sendable {
    var file: FileRef { get }
    var progress: AsyncStream<FileProgress> { get }
    func pause() async
    func resume() async
    func cancel() async
}

public enum MissingReason: Hashable, Sendable {
    case pastRetention
    case noDeviceKeptIt
}

public enum BackfillState: Hashable, Sendable {
    case complete
    case fetching(from: PeerDevice, received: Int, total: Int?)
    case waitingForSource
    case missing(MissingReason)
}

public struct HistoryGap: Identifiable, Hashable, Sendable {
    public struct ID: Hashable, Sendable {
        public let scope: Scope
        public let author: DeviceID
        public let first: UInt64
    }

    public let scope: Scope
    public let author: DeviceID
    public let sequences: ClosedRange<UInt64>
    public var state: BackfillState

    public init(scope: Scope, author: DeviceID, sequences: ClosedRange<UInt64>, state: BackfillState) {
        self.scope = scope
        self.author = author
        self.sequences = sequences
        self.state = state
    }

    public var id: ID { ID(scope: scope, author: author, first: sequences.lowerBound) }
}

public struct Relay: Hashable, Sendable, Codable {
    public var url: URL
    public var token: String?

    public init(url: URL, token: String? = nil) {
        self.url = url
        self.token = token
    }
}

public enum Proxy: Hashable, Sendable, Codable {
    case none
    case system
    case http(URL)
    case socks5(URL)
}

public struct NetworkSettings: Hashable, Sendable, Codable {
    public var relays: [Relay]
    public var mainlineDHT: Bool
    public var nostrRelays: [URL]
    public var pkarrRelays: [URL]
    public var proxy: Proxy
    public var localDiscovery: Bool
    public var mail: Bool
    public var pushURL: URL?

    public init(
        relays: [Relay],
        mainlineDHT: Bool = true,
        nostrRelays: [URL] = [],
        pkarrRelays: [URL] = [],
        proxy: Proxy = .system,
        localDiscovery: Bool = true,
        mail: Bool = true,
        pushURL: URL? = nil
    ) {
        self.relays = relays
        self.mainlineDHT = mainlineDHT
        self.nostrRelays = nostrRelays
        self.pkarrRelays = pkarrRelays
        self.proxy = proxy
        self.localDiscovery = localDiscovery
        self.mail = mail
        self.pushURL = pushURL
    }
}

public struct NetworkReport: Hashable, Sendable {
    public struct Item: Hashable, Sendable {
        public enum Health: Hashable, Sendable {
            case working
            case failing(String)
            case off
        }

        public let name: String
        public let health: Health
        public let detail: String?

        public init(name: String, health: Health, detail: String? = nil) {
            self.name = name
            self.health = health
            self.detail = detail
        }
    }

    public let items: [Item]
    public let peers: [PeerDevice: [NetworkPath]]

    public init(items: [Item], peers: [PeerDevice: [NetworkPath]]) {
        self.items = items
        self.peers = peers
    }
}
