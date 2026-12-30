import BurrowCarriers
import BurrowCore
import BurrowNetwork
import Foundation

final class NetworkArea: NetworkControl {
    let book: NetworkBook
    let network: IrohNetwork
    let boards: Boards
    let lan: (any LocalNetwork)?
    let mailing: Mailing
    let doorbell: Doorbell
    let ownRinger: OwnRinger

    init(book: NetworkBook, network: IrohNetwork, boards: Boards, lan: (any LocalNetwork)?, mailing: Mailing, doorbell: Doorbell, ownRinger: OwnRinger) {
        self.book = book
        self.network = network
        self.boards = boards
        self.lan = lan
        self.mailing = mailing
        self.doorbell = doorbell
        self.ownRinger = ownRinger
    }

    func settings() async -> NetworkSettings {
        let options = (try? book.options()) ?? book.initial
        let tokens = (try? book.tokens()) ?? [:]
        let servers = Dictionary(uniqueKeysWithValues: ServerList.allCases.map { list in
            let defaults = Set(book.defaults.servers[list, default: []])
            return (list, ((try? book.servers(list)) ?? []).map { Server(url: $0, isDefault: defaults.contains($0), hasToken: tokens[$0.absoluteString] != nil) })
        })
        return NetworkSettings(options: options, servers: servers, mailAddress: mailing.address)
    }

    func update(_ options: NetworkOptions) async throws(BurrowError) {
        guard await SystemProxy.route(for: options.proxy, reaching: book.defaults.servers[.relays]?.first).url?.isProxyAddress ?? true else { throw .invalid }
        let isMailChanged = try book.options().mail != options.mail
        try await doorbell.set(options.bells, heldBy: options.bellHolders)
        try book.setOptions(options)
        doorbell.set(relayOnly: options.relayOnly)
        await lan?.allow(options.localDiscovery && !options.relayOnly)
        await network.set(relayOnly: options.relayOnly)
        do { try await boards.setMainlineDHT(options.mainlineDHT && !options.relayOnly) } catch { Trace(.relays).problem("Mainline DHT did not start, waiting for the next open") }
        if isMailChanged { try await mailing.setEnabled(options.mail) }
    }

    func bellReader() async throws(BurrowError) -> BellReader {
        try await doorbell.bells.reader()
    }

    func ringOwnDevices(for ring: OwnRing) async {
        await ownRinger.ring(for: ring)
    }

    func probe(_ url: URL, for list: ServerList) async -> ProbeResult {
        await ServerProbe.probe(url, for: list, proxy: SystemProxy.route(for: ((try? book.options()) ?? book.initial).proxy, reaching: url).url)
    }

    func add(_ url: URL, to list: ServerList, token: String?) async throws(BurrowError) {
        guard list.accepts(url) else { throw .invalid }
        let urls = try book.servers(list)
        if !urls.contains(url) { try book.setServers(urls + [url], for: list) }
        try book.setToken(token, for: url)
    }

    func remove(_ url: URL, from list: ServerList) async throws(BurrowError) {
        let urls = try book.servers(list)
        let kept = urls.filter { $0 != url }
        if list == .relays, kept.isEmpty { throw .notAllowed }
        try book.setServers(kept, for: list)
        try book.setToken(nil, for: url)
    }

    func restoreDefaults(_ list: ServerList) async throws(BurrowError) {
        try book.setServers(book.defaults.servers[list, default: []], for: list)
    }

    func replaceMailAccount() async throws(BurrowError) -> String {
        try await mailing.replaceAccount()
    }

    func health() -> AsyncStream<[ServerHealth]> {
        let (health, show) = AsyncStream<[ServerHealth]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let following = Task {
            defer { show.finish() }
            guard let choice = try? await book.choice() else { return }
            for await servers in check(of: choice).health() { show.yield(servers) }
        }
        show.onTermination = { _ in following.cancel() }
        return health
    }

    func check() async -> NetworkReport {
        let choice = try? await book.choice()
        let proxy: NetworkReport.ProxyUse = choice?.isProxyScriptUnread == true ? .scriptUnread : choice?.proxy == nil ? .none : .used
        return await check(of: choice).report(proxy: proxy, localAccess: await lan?.access() ?? .off)
    }

    private func check(of choice: NetworkChoice?) -> NetworkCheck {
        NetworkCheck(servers: choice?.servers ?? [:], refused: choice?.refused ?? [:], proxy: choice?.proxy, network: network, boards: boards)
    }
}
