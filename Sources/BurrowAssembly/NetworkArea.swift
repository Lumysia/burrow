import BurrowCarriers
import BurrowCore
import BurrowNetwork
import Foundation

final class NetworkArea: NetworkControl {
    let book: NetworkBook
    let network: IrohNetwork
    let boards: Boards
    let mailing: Mailing
    let doorbell: Doorbell
    let ownRinger: OwnRinger

    init(book: NetworkBook, network: IrohNetwork, boards: Boards, mailing: Mailing, doorbell: Doorbell, ownRinger: OwnRinger) {
        self.book = book
        self.network = network
        self.boards = boards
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
        try await doorbell.set(options.bells, heldBy: options.bellHolders)
        try book.setOptions(options)
        try await mailing.setEnabled(options.mail)
    }

    func bellReader() async throws(BurrowError) -> BellReader {
        try await doorbell.bells.reader()
    }

    func ringOwnDevices(for ring: OwnRing) async {
        await ownRinger.ring(for: ring)
    }

    func probe(_ url: URL, for list: ServerList, token: String?) async -> ProbeResult {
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

    func check() async -> NetworkReport {
        let choice = try? await book.choice()
        return await NetworkCheck.report(relays: choice?.relays ?? [], proxy: choice?.proxy, network: network, boards: boards, refused: choice?.refused ?? [:], isProxyScriptUnread: choice?.isProxyScriptUnread ?? false)
    }
}
