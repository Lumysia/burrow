import Foundation

public struct ServerHealth: Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case connected
        case reachable
        case unreachable
        case invalid
    }

    public let list: ServerList
    public let url: URL
    public let state: State
    public let latency: Duration?
    public let isHome: Bool

    public init(list: ServerList, url: URL, state: State, latency: Duration? = nil, isHome: Bool = false) {
        self.list = list
        self.url = url
        self.state = state
        self.latency = latency
        self.isHome = isHome
    }
}

public struct NetworkReport: Hashable, Sendable {
    public enum Outlook: Hashable, Sendable {
        case cutOff
        case signInNeeded
        case directLikely
        case directUncertain
        case relayed
    }

    public enum ProxyUse: Hashable, Sendable {
        case none
        case used
        case scriptUnread
    }

    public enum LocalAccess: Hashable, Sendable {
        case allowed
        case denied
        case off
        case unknown
    }

    public struct DirectPaths: Hashable, Sendable {
        public let ipv4: Bool
        public let ipv6: Bool
        public let portVaries: Bool?

        public init(ipv4: Bool, ipv6: Bool, portVaries: Bool?) {
            self.ipv4 = ipv4
            self.ipv6 = ipv6
            self.portVaries = portVaries
        }
    }

    public let servers: [ServerHealth]
    public let dhtNodes: Int?
    public let directPaths: DirectPaths?
    public let isSignInNeeded: Bool
    public let proxy: ProxyUse
    public let localAccess: LocalAccess
    public let isRelayOnly: Bool
    public let peers: [PeerDevice: [NetworkPath]]

    public init(servers: [ServerHealth], dhtNodes: Int? = nil, directPaths: DirectPaths? = nil, isSignInNeeded: Bool = false, proxy: ProxyUse = .none, localAccess: LocalAccess = .unknown, isRelayOnly: Bool = false, peers: [PeerDevice: [NetworkPath]] = [:]) {
        self.servers = servers
        self.dhtNodes = dhtNodes
        self.directPaths = directPaths
        self.isSignInNeeded = isSignInNeeded
        self.proxy = proxy
        self.localAccess = localAccess
        self.isRelayOnly = isRelayOnly
        self.peers = peers
    }

    public var outlook: Outlook {
        let hasRelay = servers.contains { $0.list == .relays && ($0.state == .connected || $0.state == .reachable) }
        guard hasRelay else { return isSignInNeeded ? .signInNeeded : .cutOff }
        if isRelayOnly || proxy == .used { return .relayed }
        guard let directPaths else { return .directUncertain }
        guard directPaths.ipv4 || directPaths.ipv6 else { return .relayed }
        return directPaths.portVaries == false ? .directLikely : .directUncertain
    }
}
