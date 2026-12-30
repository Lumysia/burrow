import BurrowCore
import BurrowSync
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

package enum PushTarget: Hashable, Sendable, Codable {
    case post(url: String)
    case web(WebPush, url: String)
    case relay(url: String, handle: Data)
    case unknown(way: String)

    package static let kind = KindDescriptor(name: "burrow.push-target", category: .record(.perDevice, .ownAndFriends), maximumBytes: 8192, retention: .forever)

    package static let ownKind = KindDescriptor(name: "burrow.own-push-target", category: .record(.perDevice, .own), maximumBytes: 8192, retention: .forever)

    private enum CodingKeys: String, CodingKey {
        case way, url, key, secret, signer, waiting, call, handle
    }

    package init(_ bell: Bell) throws(BurrowError) {
        switch bell {
        case .post(let url):
            self = .post(url: url.absoluteString)
        case .webPush(let bell):
            guard let push = WebPush(key: bell.key, secret: bell.secret, signer: bell.signer, waiting: bell.waiting, call: bell.call) else { throw .invalid }
            self = .web(push, url: bell.url.absoluteString)
        case .relay(let bell):
            guard RelayBell.handleBytes.contains(bell.handle.count) else { throw .invalid }
            self = .relay(url: bell.url.absoluteString, handle: bell.handle)
        }
    }

    package init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let way = try values.decode(String.self, forKey: .way)
        switch way {
        case "post":
            self = .post(url: try values.decode(String.self, forKey: .url))
        case "web":
            guard let push = WebPush(
                key: try values.decode(Data.self, forKey: .key),
                secret: try values.decode(Data.self, forKey: .secret),
                signer: try values.decode(Data.self, forKey: .signer),
                waiting: try values.decode(Data.self, forKey: .waiting),
                call: try values.decode(Data.self, forKey: .call)
            ) else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "web push subscription")) }
            self = .web(push, url: try values.decode(String.self, forKey: .url))
        case "relay":
            let handle = try values.decode(Data.self, forKey: .handle)
            guard RelayBell.handleBytes.contains(handle.count) else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "relay handle")) }
            self = .relay(url: try values.decode(String.self, forKey: .url), handle: handle)
        default:
            self = .unknown(way: way)
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .post(let url):
            try values.encode("post", forKey: .way)
            try values.encode(url, forKey: .url)
        case .web(let push, let url):
            try values.encode("web", forKey: .way)
            try values.encode(url, forKey: .url)
            try values.encode(push.key, forKey: .key)
            try values.encode(push.secret, forKey: .secret)
            try values.encode(push.signer, forKey: .signer)
            try values.encode(push.waiting, forKey: .waiting)
            try values.encode(push.call, forKey: .call)
        case .relay(let url, let handle):
            try values.encode("relay", forKey: .way)
            try values.encode(url, forKey: .url)
            try values.encode(handle, forKey: .handle)
        case .unknown(let way):
            try values.encode(way, forKey: .way)
        }
    }

    var url: URL? {
        switch self {
        case .post(let url), .web(_, let url), .relay(let url, _): URL(string: url)
        case .unknown: nil
        }
    }

    var carriesMessages: Bool {
        if case .relay = self { true } else { false }
    }

    var canEnd: Bool {
        switch self {
        case .relay, .web: true
        case .post, .unknown: false
        }
    }

    func request(to url: URL, carrying bell: Data) -> URLRequest? {
        struct Parcel: Encodable {
            let handle: Data
            let bell: Data
        }
        guard case .relay(_, let handle) = self, let body = try? JSONEncoder().encode(Parcel(handle: handle, bell: bell)) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    func request(to url: URL, for reason: RingReason, at now: UInt64) -> URLRequest? {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        switch self {
        case .post:
            request.httpBody = Data(Doorbell.text.utf8)
        case .web(let push, _):
            guard let body = push.seal(reason == .call ? push.call : push.waiting), let authorization = push.authorization(to: url, at: now) else { return nil }
            request.httpBody = body
            for (field, value) in [
                "Authorization": authorization,
                "Content-Encoding": "aes128gcm",
                "Content-Type": "application/octet-stream",
                "TTL": String(reason == .call ? 60 : 24 * 60 * 60),
                "Urgency": "high",
                "Topic": reason == .call ? "call" : "waiting",
            ] { request.setValue(value, forHTTPHeaderField: field) }
        case .relay, .unknown:
            return nil
        }
        return request
    }
}
