import Foundation

public struct PeerDevice: Hashable, Sendable, Codable {
    public let person: PersonID
    public let device: DeviceID

    public init(person: PersonID, device: DeviceID) {
        self.person = person
        self.device = device
    }
}

public struct ChannelName: Hashable, Sendable, Codable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.init(value)
    }

    public var description: String { rawValue }
}

public struct NetworkPath: Hashable, Sendable {
    public enum Route: Hashable, Sendable {
        case direct
        case relay(String)
    }

    public let route: Route
    public let latency: Duration?
    public let isSelected: Bool

    public init(route: Route, latency: Duration?, isSelected: Bool) {
        self.route = route
        self.latency = latency
        self.isSelected = isSelected
    }
}

public enum ChannelError: Error, Sendable, Equatable {
    case closed
    case unreachable
    case tooLarge(limit: Int)
}

public protocol Channel: Sendable {
    var name: ChannelName { get }
    var peer: PeerDevice { get }
    var messages: AsyncThrowingStream<Data, any Error> { get }
    var datagrams: AsyncStream<Data> { get }
    var paths: AsyncStream<[NetworkPath]> { get }
    func send(_ message: Data) async throws(ChannelError)
    func sendDatagram(_ datagram: Data) throws(ChannelError)
    func close() async
}

package enum ChannelPriority: Int32, Sendable {
    case background = -1
    case normal = 0
    case media = 1
}

package enum FrameLimit {
    package static let bytes = (1 << 20) - 4
    package static let waiting = 8
    package static let time: Duration = .seconds(30)

    package static func milliseconds(_ limit: Duration) -> UInt64 {
        UInt64((min(max(limit, .zero), time) / .milliseconds(1)).rounded(.up))
    }
}

package struct LinkLoad: Hashable, Sendable {
    package let path: String
    package let roundTrip: Duration
    package let bitsPerSecond: UInt64?
    package let packetsSent: UInt64
    package let packetsLost: UInt64
    package let datagramRoom: Int

    package init(path: String, roundTrip: Duration, bitsPerSecond: UInt64?, packetsSent: UInt64, packetsLost: UInt64, datagramRoom: Int) {
        self.path = path
        self.roundTrip = roundTrip
        self.bitsPerSecond = bitsPerSecond
        self.packetsSent = packetsSent
        self.packetsLost = packetsLost
        self.datagramRoom = datagramRoom
    }
}

package protocol LinkChannel: Channel {
    var frames: AsyncStream<Data> { get }
    var load: LinkLoad? { get }
    func sendFrame(_ frame: Data, within limit: Duration) async throws(ChannelError) -> Bool
    func setPriority(_ priority: ChannelPriority)
}

package protocol Link: Sendable {
    var peer: PeerDevice { get }
    var incoming: AsyncStream<any LinkChannel> { get }
    func open(_ name: ChannelName) async throws(ChannelError) -> any LinkChannel
    func close() async
}

package protocol Network: Sendable {
    var links: AsyncStream<any Link> { get }
    func link(to peer: PeerDevice) async throws(ChannelError) -> any Link
}
