import Foundation

public enum Bell: Hashable, Sendable, Codable {
    case post(URL)
    case webPush(WebPushBell)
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
