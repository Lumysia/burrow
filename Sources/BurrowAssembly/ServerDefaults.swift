import BurrowCore
import BurrowNetwork
import Foundation

package struct ServerDefaults: Sendable {
    package var servers: [ServerList: [URL]]
    package var dhtBootstrap: [String]

    package init(servers: [ServerList: [URL]], dhtBootstrap: [String] = []) {
        self.servers = servers
        self.dhtBootstrap = dhtBootstrap
    }

    package static var standard: ServerDefaults {
        ServerDefaults(servers: [
            .relays: RelayServer.defaults,
            .nostrRelays: ["wss://nos.lol", "wss://relay.primal.net", "wss://nostr.mom", "wss://relay.snort.social"].compactMap(URL.init(string:)),
            .pkarrRelays: ["https://pkarr.pubky.app", "https://pkarr.pubky.org"].compactMap(URL.init(string:)),
        ])
    }
}
