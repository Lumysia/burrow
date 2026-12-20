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
    case full
    case store(StoreError)
    case closed
}

public struct FileProgress: Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case running(sources: Int)
        case paused
        case waitingForSource
        /// A `.directOnly` fetch whose only sources online are reachable just through a relay.
        /// It goes on by itself once a path turns direct, or at once after `allowRelay()`.
        case waitingForDirectPath
        case done
        case failed(BurrowError)
    }

    public let total: UInt64
    public var reusedLocally: UInt64
    public var downloaded: UInt64
    public var heldFromStart: UInt64
    public var state: State

    public init(total: UInt64, reusedLocally: UInt64, downloaded: UInt64, heldFromStart: UInt64 = 0, state: State) {
        self.total = total
        self.reusedLocally = reusedLocally
        self.downloaded = downloaded
        self.heldFromStart = heldFromStart
        self.state = state
    }

    public var toDownload: UInt64 {
        let done = reusedLocally.addingReportingOverflow(downloaded)
        return done.overflow || done.partialValue >= total ? 0 : total - done.partialValue
    }
}

public struct AttachmentKeeping: Hashable, Sendable {
    public var mediaTypes: Set<String>
    public var largestFile: UInt64
    public var space: UInt64

    public init(mediaTypes: Set<String>, largestFile: UInt64, space: UInt64) {
        self.mediaTypes = mediaTypes
        self.largestFile = largestFile
        self.space = space
    }

    package func covers(mediaType: String, size: UInt64) -> Bool {
        size <= largestFile && mediaTypes.contains { mediaType.hasPrefix($0) }
    }
}

/// Which paths a fetch may take its bytes over.
public enum FetchRoute: Hashable, Sendable {
    case any
    /// Only direct paths, for files too big to send through a relay without asking.
    case directOnly
}

public protocol FileFetch: Sendable {
    var file: FileRef { get }
    var progress: AsyncStream<FileProgress> { get }
    func pause() async
    func resume() async
    func cancel() async
    /// Lets a `.directOnly` fetch use relayed paths from now on.
    func allowRelay() async
    func feed(from location: FileLocation) async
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
