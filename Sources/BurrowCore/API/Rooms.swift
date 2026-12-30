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

public struct RoomMember: Hashable, Sendable {
    public let peer: PeerDevice
    public let isHost: Bool
    public let isAway: Bool
    public let path: NetworkPath?

    public init(peer: PeerDevice, isHost: Bool, isAway: Bool = false, path: NetworkPath? = nil) {
        self.peer = peer
        self.isHost = isHost
        self.isAway = isAway
        self.path = path
    }
}

public enum RoomRecipient: Hashable, Sendable {
    case member(PeerDevice)
    case everyone
}

public struct RoomPacket: Hashable, Sendable {
    public let from: PeerDevice
    public let bytes: Data

    public init(from: PeerDevice, bytes: Data) {
        self.from = from
        self.bytes = bytes
    }
}

public enum RoomEnd: Hashable, Sendable {
    case left
    case closed
    case removed
    case unreachable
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

public protocol Room: Sendable {
    var id: RoomID { get }
    var members: AsyncStream<[RoomMember]> { get }
    var messages: AsyncStream<RoomPacket> { get }
    var datagrams: AsyncStream<RoomPacket> { get }
    func send(_ message: Data, to recipient: RoomRecipient) async throws(ChannelError)
    func sendDatagram(_ datagram: Data, to recipient: RoomRecipient) throws(ChannelError)
    func block(_ member: PeerDevice) async
    func joinVoice() async throws(BurrowError) -> any VoiceLine
}

public protocol HostedRoom: Room {
    func setGuestLimit(_ limit: Int?) async throws(BurrowError)
    func remove(_ guest: PeerDevice) async
    func setVoiceAllowed(_ allowed: Bool) async
    func silence(_ guest: PeerDevice, _ silenced: Bool) async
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

public protocol JoinedRoom: Room {
    var host: PeerDevice { get }
    func leave() async
    func ended() async -> RoomEnd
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
    public var bells: [Bell]
    public var bellHolders: BellHolders
    public var relayOnly: Bool

    public init(mainlineDHT: Bool = true, proxy: Proxy = .system, localDiscovery: Bool = true, mail: Bool = true, bells: [Bell] = [], bellHolders: BellHolders = .friends, relayOnly: Bool = false) {
        self.mainlineDHT = mainlineDHT
        self.proxy = proxy
        self.localDiscovery = localDiscovery
        self.mail = mail
        self.bells = bells
        self.bellHolders = bellHolders
        self.relayOnly = relayOnly
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mainlineDHT = try values.decode(Bool.self, forKey: .mainlineDHT)
        proxy = try values.decode(Proxy.self, forKey: .proxy)
        localDiscovery = try values.decode(Bool.self, forKey: .localDiscovery)
        mail = try values.decode(Bool.self, forKey: .mail)
        bells = try values.decodeIfPresent([Bell].self, forKey: .bells) ?? []
        bellHolders = try values.decodeIfPresent(BellHolders.self, forKey: .bellHolders) ?? .friends
        relayOnly = try values.decodeIfPresent(Bool.self, forKey: .relayOnly) ?? false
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
