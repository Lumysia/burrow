import BurrowCore
import Foundation
import Synchronization

package final class MemoryNetwork: Sendable {
    private let nodes = Mutex<[PeerDevice: MemoryNode]>([:])
    private let open = Mutex<[Set<PeerDevice>: MemoryLink]>([:])
    private let routes = Mutex<[Set<PeerDevice>: NetworkPath.Route]>([:])
    private let stalled = Mutex<Set<PeerDevice>>([])
    private let apart = Mutex<Set<Set<PeerDevice>>>([])

    package init() {}

    package func setRoute(_ route: NetworkPath.Route, between first: PeerDevice, and second: PeerDevice) {
        let pair: Set = [first, second]
        routes.withLock { $0[pair] = route }
        open.withLock { $0[pair] }?.carry(route)
    }

    package func replaceLink(between first: PeerDevice, and second: PeerDevice) -> (any Link)? {
        open.withLock { $0.removeValue(forKey: [first, second]) }
    }

    package func setApart(_ isApart: Bool, _ first: PeerDevice, _ second: PeerDevice) async {
        let pair: Set = [first, second]
        let dropped = open.withLock { open in
            apart.withLock { if isApart { $0.insert(pair) } else { $0.remove(pair) } }
            return isApart ? open.removeValue(forKey: pair) : nil
        }
        await dropped?.close()
    }

    package func setStalled(_ stalled: Bool, _ peer: PeerDevice) {
        self.stalled.withLock { set in
            if stalled { set.insert(peer) } else { set.remove(peer) }
        }
    }

    fileprivate func isStalled(_ peer: PeerDevice) -> Bool {
        stalled.withLock { $0.contains(peer) }
    }

    fileprivate func route(between first: PeerDevice, and second: PeerDevice) -> NetworkPath.Route {
        routes.withLock { $0[[first, second]] } ?? .direct
    }

    package func node(for peer: PeerDevice) -> MemoryNode {
        nodes.withLock { nodes in
            if let node = nodes[peer] { return node }
            let node = MemoryNode(peer: peer, network: self)
            nodes[peer] = node
            return node
        }
    }

    package func restart(_ peer: PeerDevice) async -> MemoryNode {
        await setOnline(false, peer)
        let node = MemoryNode(peer: peer, network: self)
        let old = nodes.withLock { $0.updateValue(node, forKey: peer) }
        old?.announce.finish()
        return node
    }

    package func setOnline(_ online: Bool, _ peer: PeerDevice) async {
        let node = node(for: peer)
        node.online.withLock { $0 = online }
        guard !online else { return }
        let dropped = open.withLock { open in
            let pairs = open.keys.filter { $0.contains(peer) }
            return pairs.compactMap { open.removeValue(forKey: $0) }
        }
        for link in dropped { await link.close() }
    }

    fileprivate func link(from near: MemoryNode, to far: PeerDevice) throws(ChannelError) -> any Link {
        guard near.isOnline, let remote = nodes.withLock({ $0[far] }), remote.isOnline else { throw .unreachable }
        let (link, created) = try open.withLock { open throws(ChannelError) in
            let pair: Set = [near.peer, far]
            guard !apart.withLock({ $0.contains(pair) }) else { throw .unreachable }
            if let existing = open[pair], !existing.isClosed {
                return (existing.side(for: near.peer), nil as (MemoryLink, MemoryLink)?)
            }
            let (nearSide, farSide) = MemoryLink.pair(near: near.peer, far: far, network: self)
            open[pair] = nearSide
            return (nearSide, (nearSide, farSide))
        }
        if let (nearSide, farSide) = created {
            near.announce.yield(nearSide)
            remote.announce.yield(farSide)
        }
        return link
    }
}

package final class MemoryNode: Network {
    package let peer: PeerDevice
    package let links: AsyncStream<any Link>
    fileprivate let announce: AsyncStream<any Link>.Continuation
    fileprivate let online = Mutex(true)
    private let network: MemoryNetwork

    fileprivate init(peer: PeerDevice, network: MemoryNetwork) {
        self.peer = peer
        self.network = network
        (links, announce) = AsyncStream.makeStream()
    }

    var isOnline: Bool { online.withLock { $0 } }

    package func link(to other: PeerDevice) async throws(ChannelError) -> any Link {
        while network.isStalled(other), (try? await Task.sleep(for: .milliseconds(50))) != nil {}
        guard !Task.isCancelled else { throw .unreachable }
        return try network.link(from: self, to: other)
    }
}

final class MemoryLink: Link {
    let peer: PeerDevice
    let incoming: AsyncStream<any LinkChannel>
    private let accept: AsyncStream<any LinkChannel>.Continuation
    private let me: PeerDevice
    private weak let network: MemoryNetwork?
    private let state = Mutex<(other: MemoryLink?, channels: [MemoryChannel], closed: Bool)>((nil, [], false))

    private init(me: PeerDevice, peer: PeerDevice, network: MemoryNetwork) {
        self.me = me
        self.peer = peer
        self.network = network
        (incoming, accept) = AsyncStream.makeStream()
    }

    static func pair(near: PeerDevice, far: PeerDevice, network: MemoryNetwork) -> (MemoryLink, MemoryLink) {
        let nearLink = MemoryLink(me: near, peer: far, network: network)
        let farLink = MemoryLink(me: far, peer: near, network: network)
        nearLink.state.withLock { $0.other = farLink }
        farLink.state.withLock { $0.other = nearLink }
        return (nearLink, farLink)
    }

    var isClosed: Bool { state.withLock { $0.closed } }

    func side(for device: PeerDevice) -> MemoryLink {
        device == me ? self : state.withLock { $0.other } ?? self
    }

    func open(_ name: ChannelName) async throws(ChannelError) -> any LinkChannel {
        guard let other = state.withLock({ $0.closed ? nil : $0.other }) else { throw .closed }
        let (near, far) = MemoryChannel.pair(name: name, near: peer, far: me, route: network?.route(between: me, and: peer) ?? .direct)
        state.withLock { $0.channels.append(near) }
        other.state.withLock { $0.channels.append(far) }
        other.accept.yield(far)
        return near
    }

    func carry(_ route: NetworkPath.Route) {
        let (other, channels) = state.withLock { ($0.other, $0.channels) }
        let far = other?.state.withLock { $0.channels } ?? []
        for channel in channels + far { channel.carry(route) }
    }

    func close() async {
        let (other, channels) = state.withLock { state in
            defer { state = (nil, [], true) }
            return (state.other, state.channels)
        }
        for channel in channels { channel.end(throwing: .closed) }
        accept.finish()
        await other?.close()
    }
}

final class MemoryChannel: LinkChannel {
    let name: ChannelName
    let peer: PeerDevice
    let messages: AsyncThrowingStream<Data, any Error>
    let datagrams: AsyncStream<Data>
    let paths: AsyncStream<[NetworkPath]>
    let frames: AsyncStream<Data>
    let load: LinkLoad? = nil
    private let inbox: AsyncThrowingStream<Data, any Error>.Continuation
    private let datagramInbox: AsyncStream<Data>.Continuation
    private let pathUpdates: AsyncStream<[NetworkPath]>.Continuation
    private let frameInbox: AsyncStream<Data>.Continuation
    private let other = Mutex<MemoryChannel?>(nil)

    private init(name: ChannelName, peer: PeerDevice, route: NetworkPath.Route) {
        self.name = name
        self.peer = peer
        (messages, inbox) = AsyncThrowingStream.makeStream()
        (datagrams, datagramInbox) = AsyncStream.makeStream()
        (paths, pathUpdates) = AsyncStream.makeStream()
        (frames, frameInbox) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(FrameLimit.waiting))
        carry(route)
    }

    static func pair(name: ChannelName, near: PeerDevice, far: PeerDevice, route: NetworkPath.Route) -> (MemoryChannel, MemoryChannel) {
        let nearChannel = MemoryChannel(name: name, peer: near, route: route)
        let farChannel = MemoryChannel(name: name, peer: far, route: route)
        nearChannel.other.withLock { $0 = farChannel }
        farChannel.other.withLock { $0 = nearChannel }
        return (nearChannel, farChannel)
    }

    func carry(_ route: NetworkPath.Route) {
        pathUpdates.yield([NetworkPath(route: route, latency: .zero, isSelected: true)])
    }

    func send(_ message: Data) async throws(ChannelError) {
        guard let other = other.withLock({ $0 }) else { throw .closed }
        other.inbox.yield(message)
    }

    func sendDatagram(_ datagram: Data) throws(ChannelError) {
        guard let other = other.withLock({ $0 }) else { throw .closed }
        other.datagramInbox.yield(datagram)
    }

    func sendFrame(_ frame: Data, within limit: Duration) async throws(ChannelError) -> Bool {
        guard frame.count <= FrameLimit.bytes else { throw .tooLarge(limit: FrameLimit.bytes) }
        guard let other = other.withLock({ $0 }) else { throw .closed }
        guard limit > .zero else { return false }
        other.frameInbox.yield(frame)
        return true
    }

    func setPriority(_ priority: ChannelPriority) {}

    func close() async {
        end(throwing: nil)
    }

    func end(throwing error: ChannelError?) {
        let other = other.withLock { other in
            defer { other = nil }
            return other
        }
        inbox.finish(throwing: error)
        datagramInbox.finish()
        pathUpdates.finish()
        frameInbox.finish()
        other?.end(throwing: error)
    }
}
