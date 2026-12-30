import Foundation

public struct GameShare: Hashable, Sendable {
    public let from: PeerDevice
    public let details: Data
    public let needsDirectPath: Bool

    public init(from: PeerDevice, details: Data, needsDirectPath: Bool) {
        self.from = from
        self.details = details
        self.needsDirectPath = needsDirectPath
    }
}

public struct GamePicture: Hashable, Sendable {
    public let time: UInt32
    public let isWhole: Bool
    public let bytes: Data

    public init(time: UInt32, isWhole: Bool, bytes: Data) {
        self.time = time
        self.isWhole = isWhole
        self.bytes = bytes
    }
}

public struct GameSound: Hashable, Sendable {
    public let number: UInt32
    public let time: UInt32
    public let bytes: Data

    public init(number: UInt32, time: UInt32, bytes: Data) {
        self.number = number
        self.time = time
        self.bytes = bytes
    }
}

public struct ShareViewer: Hashable, Sendable {
    public let peer: PeerDevice
    public let hasPad: Bool

    public init(peer: PeerDevice, hasPad: Bool) {
        self.peer = peer
        self.hasPad = hasPad
    }
}

public enum ShareWish: Hashable, Sendable {
    case wholePicture
    case bitrate(Int)
}

public struct PadInput: Hashable, Sendable {
    public let from: PeerDevice
    public let state: Data?

    public init(from: PeerDevice, state: Data?) {
        self.from = from
        self.state = state
    }
}

public protocol ShareLine: Sendable {
    var viewers: AsyncStream<[ShareViewer]> { get }
    var wishes: AsyncStream<ShareWish> { get }
    var inputs: AsyncStream<PadInput> { get }
    func send(_ picture: GamePicture)
    func send(_ sound: GameSound)
    func setPad(_ viewer: PeerDevice, _ hasPad: Bool)
    func stop()
}

public protocol WatchedShare: Sendable {
    var pictures: AsyncStream<GamePicture> { get }
    var sounds: AsyncStream<GameSound> { get }
    var hasPad: AsyncStream<Bool> { get }
    func sendInput(_ state: Data)
    func askForWholePicture()
    func stop()
}
