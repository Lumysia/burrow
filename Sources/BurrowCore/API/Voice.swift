import Foundation

public struct VoiceFrame: Hashable, Sendable {
    public let number: UInt32
    public let loudness: UInt8
    public let bytes: Data

    public init(number: UInt32, loudness: UInt8, bytes: Data) {
        self.number = number
        self.loudness = loudness
        self.bytes = bytes
    }
}

public struct VoicePacket: Hashable, Sendable {
    public let from: PeerDevice
    public let frame: VoiceFrame

    public init(from: PeerDevice, frame: VoiceFrame) {
        self.from = from
        self.frame = frame
    }
}

public struct VoicePerson: Hashable, Sendable {
    public let peer: PeerDevice
    public let isMuted: Bool
    public let isSilenced: Bool

    public init(peer: PeerDevice, isMuted: Bool, isSilenced: Bool) {
        self.peer = peer
        self.isMuted = isMuted
        self.isSilenced = isSilenced
    }
}

public protocol VoiceLine: Sendable {
    var people: AsyncStream<[VoicePerson]> { get }
    var packets: AsyncStream<VoicePacket> { get }
    var shares: AsyncStream<[GameShare]> { get }
    var endedBecause: BurrowError? { get }
    func send(_ frame: VoiceFrame)
    func setMuted(_ muted: Bool)
    func share(_ details: Data) throws(BurrowError) -> any ShareLine
    func watch(_ sharer: PeerDevice) -> any WatchedShare
    func leave() async
}

extension VoiceLine {
    public var endedBecause: BurrowError? { nil }
}
