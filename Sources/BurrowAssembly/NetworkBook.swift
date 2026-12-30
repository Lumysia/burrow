import BurrowCore
import BurrowNetwork
import Foundation
import GRDB

struct NetworkChoice: Sendable {
    let options: NetworkOptions
    let servers: [ServerList: [URL]]
    let tokens: [String: String]
    let proxy: URL?
    let dhtBootstrap: [String]
    let refused: [ServerList: [URL]]
    let isProxyScriptUnread: Bool

    var endpoint: EndpointSettings {
        EndpointSettings(relays: relays, proxy: proxy, direct: !options.relayOnly)
    }

    var relays: [RelayServer] {
        servers[.relays, default: []].map { RelayServer(url: $0, token: tokens[$0.absoluteString]) }
    }

    var boards: BoardSettings {
        BoardSettings(mainlineDHT: options.mainlineDHT && !options.relayOnly, dhtBootstrap: dhtBootstrap, nostrRelays: servers[.nostrRelays, default: []], pkarrRelays: servers[.pkarrRelays, default: []], proxy: proxy)
    }
}

struct NetworkBook: Sendable {
    static let schema = Schema(owner: "assembly network", statements: [
        "CREATE TABLE assembly_options (options BLOB NOT NULL)",
        "CREATE TABLE assembly_servers (list TEXT PRIMARY KEY, urls BLOB NOT NULL)",
    ])
    static let tokensSecret = "server-tokens"
    static let optionsSecret = "network-options"

    let store: Store
    let secrets: any SecretStore
    let defaults: ServerDefaults
    let initial: NetworkOptions

    func choice() async throws(BurrowError) -> NetworkChoice {
        let options = try options()
        var servers: [ServerList: [URL]] = [:]
        var refused: [ServerList: [URL]] = [:]
        for list in ServerList.allCases {
            let urls = Dictionary(grouping: try self.servers(list), by: list.accepts)
            servers[list] = urls[true]
            refused[list] = urls[false]
        }
        if servers[.relays] == nil { servers[.relays] = defaults.servers[.relays] }
        let route = await SystemProxy.route(for: options.proxy, reaching: servers[.relays]?.first)
        guard route.url?.isProxyAddress ?? true else { throw .invalid }
        for (list, urls) in refused { Trace(.relays).problem("\(list.rawValue): \(urls.count) skipped, not a server address") }
        return NetworkChoice(options: options, servers: servers, tokens: try tokens(), proxy: route.url, dhtBootstrap: defaults.dhtBootstrap, refused: refused, isProxyScriptUnread: route.isScriptUnread)
    }

    func reset() throws(BurrowError) {
        try store.erasing { db in
            try db.execute(sql: "DELETE FROM assembly_options")
            try db.execute(sql: "DELETE FROM assembly_servers")
        }
        try secrets.deleting(Self.tokensSecret)
        try secrets.deleting(Self.optionsSecret)
    }

    func options() throws(BurrowError) -> NetworkOptions {
        let kept = try secrets.reading(Self.optionsSecret)
        guard let old = try store.reading({ db in try Data.fetchOne(db, sql: "SELECT options FROM assembly_options") }) else {
            return try kept.map(decoded) ?? initial
        }
        let options = try decoded(kept ?? old)
        if kept == nil { try setOptions(options) }
        try store.erasing { db in try db.execute(sql: "DELETE FROM assembly_options") }
        return options
    }

    func setOptions(_ options: NetworkOptions) throws(BurrowError) {
        try secrets.writing(encoded(options), as: Self.optionsSecret)
    }

    func servers(_ list: ServerList) throws(BurrowError) -> [URL] {
        guard let stored = try store.reading({ db in try Data.fetchOne(db, sql: "SELECT urls FROM assembly_servers WHERE list = ?", arguments: [list.rawValue]) }) else {
            return defaults.servers[list, default: []]
        }
        return (try? JSONDecoder().decode([URL].self, from: stored)) ?? defaults.servers[list, default: []]
    }

    func setServers(_ urls: [URL], for list: ServerList) throws(BurrowError) {
        let bytes = try encoded(urls)
        try store.writing { db in
            try db.execute(sql: "INSERT OR REPLACE INTO assembly_servers (list, urls) VALUES (?, ?)", arguments: [list.rawValue, bytes])
        }
    }

    func tokens() throws(BurrowError) -> [String: String] {
        try secrets.reading(Self.tokensSecret).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    func setToken(_ token: String?, for url: URL) throws(BurrowError) {
        var tokens = try tokens()
        tokens[url.absoluteString] = token
        try secrets.writing(encoded(tokens), as: Self.tokensSecret)
    }

    private func decoded(_ options: Data) throws(BurrowError) -> NetworkOptions {
        do { return try JSONDecoder().decode(NetworkOptions.self, from: options) } catch { throw .invalid }
    }

    private func encoded(_ value: some Encodable) throws(BurrowError) -> Data {
        do { return try JSONEncoder().encode(value) } catch { throw .invalid }
    }
}
