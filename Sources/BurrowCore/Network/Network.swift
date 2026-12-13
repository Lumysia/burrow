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

package protocol Link: Sendable {
    var peer: PeerDevice { get }
    var incoming: AsyncStream<any Channel> { get }
    func open(_ name: ChannelName) async throws(ChannelError) -> any Channel
    func close() async
}

package protocol Network: Sendable {
    var incoming: AsyncStream<any Link> { get }
    func link(to peer: PeerDevice) async throws(ChannelError) -> any Link
}
