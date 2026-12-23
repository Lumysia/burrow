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
    package var isProxyAddress: Bool { (try? Nostr(relays: [], proxy: absoluteString)) != nil }
}
