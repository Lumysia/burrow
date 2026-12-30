import Foundation

public enum Bell: Hashable, Sendable, Codable {
    case post(URL)
    case webPush(WebPushBell)
    case relay(RelayBell)
}

public enum BellHolders: String, Hashable, Sendable, Codable {
    case friends
    case ownDevices
}

public enum OwnRing: Hashable, Sendable {
    case message(MessageID)
    case call
    case news
}

public struct RelayBell: Hashable, Sendable, Codable {
    public var url: URL
    public var handle: Data

    public init(url: URL, handle: Data) {
        self.url = url
        self.handle = handle
    }
}

public struct WebPushBell: Hashable, Sendable, Codable {
    public var url: URL
    public var key: Data
    public var secret: Data
    public var signer: Data
    public var waiting: Data
    public var call: Data

    public init(url: URL, key: Data, secret: Data, signer: Data, waiting: Data, call: Data) {
        self.url = url
        self.key = key
        self.secret = secret
        self.signer = signer
        self.waiting = waiting
        self.call = call
    }
}

package extension Bell {
    static let most = 3

    static func names(_ url: URL, schemes: Set<String> = ["https"]) -> Bool {
        url.scheme.map { schemes.contains($0.lowercased()) } == true && url.host()?.isEmpty == false
    }

    static func check(_ bells: [Bell], heldBy holders: BellHolders, schemes: Set<String> = ["https"]) throws(BurrowError) {
        guard bells.count <= most, bells.allSatisfy({ $0.canRing(schemes) && ($0.tellsOnItsOwn || holders == .friends) }) else { throw .invalid }
    }

    private var tellsOnItsOwn: Bool {
        if case .relay = self { false } else { true }
    }

    private func canRing(_ schemes: Set<String>) -> Bool {
        switch self {
        case .post(let url): Self.names(url, schemes: schemes)
        case .webPush(let bell): Self.names(bell.url, schemes: schemes) && WebPushBell.canSeal(key: bell.key, secret: bell.secret, signer: bell.signer, waiting: bell.waiting, call: bell.call)
        case .relay(let bell): Self.names(bell.url, schemes: schemes) && RelayBell.handleBytes.contains(bell.handle.count)
        }
    }
}

package extension RelayBell {
    static let handleBytes = 1...1024
}
