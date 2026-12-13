import Foundation

public struct RoomTicket: Hashable, Sendable, Codable {
    public let bytes: Data

    public init(bytes: Data) {
        self.bytes = bytes
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.bytes.count == rhs.bytes.count else { return false }
        return zip(lhs.bytes, rhs.bytes).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(bytes.count)
    }
}

public enum RoomAccess: Hashable, Sendable {
    case allFriends
    case inviteOnly
}

public struct RoomMember: Sendable {
    public let peer: PeerDevice
    public let channel: any Channel

    public init(peer: PeerDevice, channel: any Channel) {
        self.peer = peer
        self.channel = channel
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

public struct RoomTopic: Hashable, Sendable, Codable {
    public let bytes: Data

    public init(bytes: Data) {
        self.bytes = bytes
    }
}

public struct PublicRoom: Identifiable, Hashable, Sendable {
    public let id: RoomID
    public let topics: [RoomTopic]
    public let details: Data
    public let guests: Int
    public let guestLimit: Int?
    public let expires: Date
    public let ticket: RoomTicket

    public init(id: RoomID, topics: [RoomTopic], details: Data, guests: Int, guestLimit: Int?, expires: Date, ticket: RoomTicket) {
        self.id = id
        self.topics = topics
        self.details = details
        self.guests = guests
        self.guestLimit = guestLimit
        self.expires = expires
        self.ticket = ticket
    }
}

public protocol HostedRoom: Sendable {
    var id: RoomID { get }
    var arrivals: AsyncStream<RoomMember> { get }
    var guests: AsyncStream<[PeerDevice]> { get }
    func setGuestLimit(_ limit: Int?) async throws(BurrowError)
    func remove(_ guest: PeerDevice) async
    func block(_ member: PeerDevice) async
    func close() async
}

public protocol FriendRoom: HostedRoom {
    var ticket: RoomTicket { get }
    var access: RoomAccess { get }
    func setAccess(_ access: RoomAccess) async throws(BurrowError)
    func renewTicket() async throws(BurrowError) -> RoomTicket
}

public protocol PublicRoomHost: HostedRoom {
    var requests: AsyncStream<JoinRequest> { get }
    func approve(_ request: JoinRequest) async throws(BurrowError)
    func deny(_ request: JoinRequest) async
    func update(details: Data) async throws(BurrowError)
}

public protocol JoinedRoom: Sendable {
    var id: RoomID { get }
    var host: PeerDevice { get }
    var channel: any Channel { get }
    var members: AsyncStream<[PeerDevice]> { get }
    func block(_ member: PeerDevice) async
    func leave() async
}

public enum ServerList: String, Hashable, Sendable, CaseIterable, Codable {
    case relays
    case nostrRelays
    case pkarrRelays
}

public struct Server: Hashable, Sendable {
    public let url: URL
    public let isDefault: Bool
    public let hasToken: Bool

    public init(url: URL, isDefault: Bool, hasToken: Bool = false) {
        self.url = url
        self.isDefault = isDefault
        self.hasToken = hasToken
    }
}

public enum ProbeResult: Hashable, Sendable {
    case reachable(latency: Duration)
    case unreachable(String)
}

public enum Proxy: Hashable, Sendable, Codable {
    case none
    case system
    case http(URL)
    case socks5(URL)
}

public struct NetworkOptions: Hashable, Sendable, Codable {
    public var mainlineDHT: Bool
    public var proxy: Proxy
    public var localDiscovery: Bool
    public var mail: Bool
    public var pushURL: URL?

    public init(mainlineDHT: Bool = true, proxy: Proxy = .system, localDiscovery: Bool = true, mail: Bool = true, pushURL: URL? = nil) {
        self.mainlineDHT = mainlineDHT
        self.proxy = proxy
        self.localDiscovery = localDiscovery
        self.mail = mail
        self.pushURL = pushURL
    }
}

public struct NetworkSettings: Hashable, Sendable {
    public let options: NetworkOptions
    public let servers: [ServerList: [Server]]
    public let mailAddress: String?

    public init(options: NetworkOptions, servers: [ServerList: [Server]], mailAddress: String?) {
        self.options = options
        self.servers = servers
        self.mailAddress = mailAddress
    }
}
