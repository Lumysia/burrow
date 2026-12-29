import Crypto
import Foundation

public enum Bell: Hashable, Sendable, Codable {
    case post(URL)
    case webPush(WebPushBell)
    case relay(RelayBell)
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

    static func check(_ bells: [Bell], schemes: Set<String> = ["https"]) throws(BurrowError) {
        guard bells.count <= most, bells.allSatisfy({ $0.canRing(schemes) }) else { throw .invalid }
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

package extension WebPushBell {
    static let maximumNotice = 1024

    static func canSeal(key: Data, secret: Data, signer: Data, waiting: Data, call: Data) -> Bool {
        key.count == 65 && (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil
            && secret.count == 16
            && signer.count == 32 && (try? P256.Signing.PrivateKey(rawRepresentation: signer)) != nil
            && [waiting, call].allSatisfy { (1...maximumNotice).contains($0.count) }
    }
}
