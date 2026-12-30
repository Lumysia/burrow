import BurrowCore
import BurrowShim
import Foundation

extension ServerList {
    package func accepts(_ url: URL) -> Bool {
        switch self {
        case .nostrRelays: (try? Nostr(relays: [url.absoluteString], proxy: nil)) != nil
        case .relays, .pkarrRelays: (try? Pkarr(relays: [url.absoluteString], proxy: nil)) != nil
        }
    }
}

extension URL {
    package var serverAddress: String {
        let host = host()?.lowercased().trimmingCharacters(in: ["."]) ?? ""
        let port = port ?? (scheme == "https" || scheme == "wss" ? 443 : 80)
        return "\(host):\(port)\(path().hasSuffix("/") ? String(path().dropLast()) : path())"
    }

    package var isProxyAddress: Bool { (try? Nostr(relays: [], proxy: absoluteString)) != nil }
}
