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

    var endpoint: EndpointSettings {
        EndpointSettings(relays: relays, proxy: proxy)
    }

    var relays: [RelayServer] {
        servers[.relays, default: []].map { RelayServer(url: $0, token: tokens[$0.absoluteString]) }
    }

    var boards: BoardSettings {
        BoardSettings(mainlineDHT: options.mainlineDHT, dhtBootstrap: dhtBootstrap, nostrRelays: servers[.nostrRelays, default: []], pkarrRelays: servers[.pkarrRelays, default: []], proxy: proxy)
    }
}

struct NetworkBook: Sendable {
    static let schema = Schema(owner: "assembly network", statements: [
        "CREATE TABLE assembly_options (options BLOB NOT NULL)",
        "CREATE TABLE assembly_servers (list TEXT PRIMARY KEY, urls BLOB NOT NULL)",
    ])
    static let tokensSecret = "server-tokens"

    let store: Store
    let secrets: any SecretStore
    let defaults: ServerDefaults
    let initial: NetworkOptions

    func choice() throws(BurrowError) -> NetworkChoice {
        let options = try options()
        let proxy = SystemProxy.url(for: options.proxy)
        guard proxy?.isProxyAddress ?? true else { throw .invalid }
        var servers: [ServerList: [URL]] = [:]
        var refused: [ServerList: [URL]] = [:]
        for list in ServerList.allCases {
            let urls = Dictionary(grouping: try self.servers(list), by: list.accepts)
            servers[list] = urls[true]
            refused[list] = urls[false]
        }
        if servers[.relays] == nil { servers[.relays] = defaults.servers[.relays] }
        for (list, urls) in refused { Trace(.relays).problem("\(list.rawValue): \(urls.count) skipped, not a server address") }
        return NetworkChoice(options: options, servers: servers, tokens: try tokens(), proxy: proxy, dhtBootstrap: defaults.dhtBootstrap, refused: refused)
    }

    func reset() throws(BurrowError) {
        try write { db in
            try db.execute(sql: "DELETE FROM assembly_options")
            try db.execute(sql: "DELETE FROM assembly_servers")
        }
        do { try secrets.delete(Self.tokensSecret) } catch { throw .store(.unreadable("secrets")) }
    }

    func options() throws(BurrowError) -> NetworkOptions {
        try read { db in try Data.fetchOne(db, sql: "SELECT options FROM assembly_options") }.flatMap { try? JSONDecoder().decode(NetworkOptions.self, from: $0) } ?? initial
    }

    func setOptions(_ options: NetworkOptions) throws(BurrowError) {
        let bytes = try encoded(options)
        try write { db in
            try db.execute(sql: "DELETE FROM assembly_options")
            try db.execute(sql: "INSERT INTO assembly_options (options) VALUES (?)", arguments: [bytes])
        }
    }

    func servers(_ list: ServerList) throws(BurrowError) -> [URL] {
        guard let stored = try read({ db in try Data.fetchOne(db, sql: "SELECT urls FROM assembly_servers WHERE list = ?", arguments: [list.rawValue]) }) else {
            return defaults.servers[list, default: []]
        }
        return (try? JSONDecoder().decode([URL].self, from: stored)) ?? defaults.servers[list, default: []]
    }

    func setServers(_ urls: [URL], for list: ServerList) throws(BurrowError) {
        let bytes = try encoded(urls)
        try write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO assembly_servers (list, urls) VALUES (?, ?)", arguments: [list.rawValue, bytes])
        }
    }

    func tokens() throws(BurrowError) -> [String: String] {
        let stored: Data?
        do { stored = try secrets.read(Self.tokensSecret) } catch { throw .store(.unreadable("secrets")) }
        return stored.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    func setToken(_ token: String?, for url: URL) throws(BurrowError) {
        var tokens = try tokens()
        tokens[url.absoluteString] = token
        do { try secrets.write(try encoded(tokens), as: Self.tokensSecret) } catch { throw .store(.unreadable("secrets")) }
    }

    private func encoded(_ value: some Encodable) throws(BurrowError) -> Data {
        do { return try JSONEncoder().encode(value) } catch { throw .invalid }
    }

    private func read<T>(_ body: (Database) throws -> T) throws(BurrowError) -> T {
        do { return try store.read(body) } catch { throw .store(.unreadable(String(describing: error))) }
    }

    private func write(_ body: (Database) throws -> Void) throws(BurrowError) {
        do { try store.write(body) } catch { throw .store(.unreadable(String(describing: error))) }
    }
}
