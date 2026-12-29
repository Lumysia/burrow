import Foundation
import Synchronization

package final class ChannelRouter: Sendable {
    private let base: any Network
    private let state = Mutex<State>(State())
    private let loss: AsyncStream<PeerDevice>.Continuation
    package let lost: AsyncStream<PeerDevice>

    private struct State {
        var outlets: [RouterOutlet] = []
        var links: [ObjectIdentifier: RoutedLink] = [:]
        var pump: Task<Void, Never>?
    }

    package init(_ base: any Network) {
        self.base = base
        (lost, loss) = AsyncStream.makeStream()
    }

    package func network(for names: Set<ChannelName>) -> any Network {
        let outlet = RouterOutlet(router: self, names: names)
        state.withLock { $0.outlets.append(outlet) }
        return outlet
    }

    package func start() {
        let links = base.links
        state.withLock { state in
            guard state.pump == nil else { return }
            state.pump = Task { [weak self] in
                for await link in links { self?.routed(link) }
                self?.finish()
            }
        }
    }

    func link(to peer: PeerDevice, for outlet: RouterOutlet) async throws(ChannelError) -> any Link {
        routed(try await base.link(to: peer)).view(for: outlet)
    }

    @discardableResult
    private func routed(_ link: any Link) -> RoutedLink {
        let id = ObjectIdentifier(link as AnyObject)
        let (routed, created) = state.withLock { state -> (RoutedLink, Bool) in
            if let known = state.links[id] { return (known, false) }
            let routed = RoutedLink(link, outlets: state.outlets)
            state.links[id] = routed
            return (routed, true)
        }
        guard created else { return routed }
        for outlet in state.withLock({ $0.outlets }) { outlet.announce(routed.view(for: outlet)) }
        Task { [weak self] in
            await routed.pump()
            self?.state.withLock { _ = $0.links.removeValue(forKey: id) }
            self?.loss.yield(routed.peer)
        }
        return routed
    }

    private func finish() {
        let outlets = state.withLock { state in
            defer { state.outlets = [] }
            return state.outlets
        }
        for outlet in outlets { outlet.finish() }
        loss.finish()
    }
}

final class RouterOutlet: Network {
    let names: Set<ChannelName>
    let links: AsyncStream<any Link>
    private let continuation: AsyncStream<any Link>.Continuation
    private let router: ChannelRouter

    init(router: ChannelRouter, names: Set<ChannelName>) {
        self.router = router
        self.names = names
        (links, continuation) = AsyncStream.makeStream()
    }

    func link(to peer: PeerDevice) async throws(ChannelError) -> any Link {
        try await router.link(to: peer, for: self)
    }

    func announce(_ link: any Link) {
        continuation.yield(link)
    }

    func finish() {
        continuation.finish()
    }
}

final class RoutedLink: Sendable {
    private let base: any Link
    private let views: [ObjectIdentifier: LinkView]

    init(_ base: any Link, outlets: [RouterOutlet]) {
        self.base = base
        views = Dictionary(uniqueKeysWithValues: outlets.map { (ObjectIdentifier($0), LinkView(base, names: $0.names)) })
    }

    var peer: PeerDevice { base.peer }

    func view(for outlet: RouterOutlet) -> any Link {
        views[ObjectIdentifier(outlet)] ?? LinkView(base, names: [])
    }

    func pump() async {
        for await channel in base.incoming {
            if let view = views.values.first(where: { $0.names.contains(channel.name) }) {
                view.deliver(channel)
            } else {
                await channel.close()
            }
        }
        for view in views.values { view.finish() }
    }
}

final class LinkView: Link {
    let names: Set<ChannelName>
    let incoming: AsyncStream<any LinkChannel>
    private let continuation: AsyncStream<any LinkChannel>.Continuation
    private let base: any Link

    init(_ base: any Link, names: Set<ChannelName>) {
        self.base = base
        self.names = names
        (incoming, continuation) = AsyncStream.makeStream()
    }

    var peer: PeerDevice { base.peer }

    func open(_ name: ChannelName) async throws(ChannelError) -> any LinkChannel {
        try await base.open(name)
    }

    func close() async {
        await base.close()
    }

    func deliver(_ channel: any LinkChannel) {
        continuation.yield(channel)
    }

    func finish() {
        continuation.finish()
    }
}
