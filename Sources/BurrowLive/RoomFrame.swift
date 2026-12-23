import BurrowCore
import BurrowNetwork
import Foundation

package struct RoomTicketContent: Hashable, Sendable, Codable {
    package let room: RoomID
    package let host: PeerDevice
    package let address: DeviceAddress?
    package let secret: Data

    static let secretBytes = 16

    package init(room: RoomID, host: PeerDevice, address: DeviceAddress?, secret: Data = Randomness.bytes(secretBytes)) {
        self.room = room
        self.host = host
        self.address = address
        self.secret = secret
    }

    package init?(_ ticket: RoomTicket) {
        guard let content = try? Wire.decode(Self.self, from: ticket.bytes, limit: RoomTicket.maximumBytes), content.secret.count == Self.secretBytes else { return nil }
        self = content
    }

    package var ticket: RoomTicket {
        let fitting = [address, address.map { DeviceAddress(endpoint: $0.endpoint, relays: $0.relays, direct: []) }, nil]
            .lazy
            .compactMap { address in try? Wire.encode(Self(room: room, host: host, address: address, secret: secret)) }
            .first { $0.count <= RoomTicket.maximumBytes }
        return RoomTicket(bytes: fitting ?? Data())
    }
}

package struct RoomPath: Hashable, Sendable, Codable {
    package let relay: String?
    package let latency: UInt64?

    package init(_ path: NetworkPath) {
        if case .relay(let url) = path.route { relay = url } else { relay = nil }
        latency = path.latency.map { UInt64($0.components.seconds * 1000 + $0.components.attoseconds / 1_000_000_000_000_000) }
    }

    var path: NetworkPath {
        NetworkPath(route: relay.map { .relay($0) } ?? .direct, latency: latency.map { .milliseconds($0) }, isSelected: true)
    }
}

package struct RoomSeat: Hashable, Sendable, Codable {
    package let slot: UInt16
    package let device: PeerDevice
    package let away: Bool
    package let path: RoomPath?

    package init(slot: UInt16, device: PeerDevice, away: Bool, path: RoomPath?) {
        self.slot = slot
        self.device = device
        self.away = away
        self.path = path
    }

    var member: RoomMember {
        RoomMember(peer: device, isHost: slot == RoomFrame.host, isAway: away, path: path?.path)
    }
}

package enum RoomFrame: Hashable, Sendable, Codable {
    case say(slot: UInt16, bytes: Data)
    case roster(you: UInt16, seats: [RoomSeat])
    case removed
    case closed

    static let host: UInt16 = 0
    static let everyone: UInt16 = .max
    static let seats = 1024
    static let headerBytes = 2
    static let datagramLimit = LiveFrame.datagramLimit - headerBytes
    static let messageLimit = LiveFrame.messageLimit - 64

    static func datagram(_ payload: Data, slot: UInt16) -> Data {
        Data([UInt8(slot >> 8), UInt8(slot & 0xFF)]) + payload
    }

    static func split(_ datagram: Data) -> (slot: UInt16, payload: Data)? {
        guard datagram.count >= headerBytes else { return nil }
        let start = datagram.startIndex
        return (UInt16(datagram[start]) << 8 | UInt16(datagram[start + 1]), Data(datagram.dropFirst(headerBytes)))
    }
}
