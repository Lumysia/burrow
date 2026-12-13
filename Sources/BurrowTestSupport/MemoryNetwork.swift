import BurrowCore
import Foundation
import Synchronization

package final class MemoryNetwork: Sendable {
    private let nodes = Mutex<[PeerDevice: MemoryNode]>([:])

    package init() {}

    package func node(for peer: PeerDevice) -> MemoryNode {
        nodes.withLock { nodes in
            if let node = nodes[peer] { return node }
            let node = MemoryNode(peer: peer, network: self)
            nodes[peer] = node
            return node
        }
    }

    package func setOnline(_ online: Bool, _ peer: PeerDevice) async {
        await node(for: peer).setOnline(online)
    }

    fileprivate func reachable(_ peer: PeerDevice) -> MemoryNode? {
        nodes.withLock { $0[peer] }.flatMap { $0.isOnline ? $0 : nil }
    }
}

package final class MemoryNode: Network {
    package let peer: PeerDevice
    package let incoming: AsyncStream<any Link>
    private let accept: AsyncStream<any Link>.Continuation
    private let network: MemoryNetwork
    private let state = Mutex<(online: Bool, links: [MemoryLink])>((true, []))

    fileprivate init(peer: PeerDevice, network: MemoryNetwork) {
        self.peer = peer
        self.network = network
        (incoming, accept) = AsyncStream.makeStream()
    }

    var isOnline: Bool { state.withLock { $0.online } }

    fileprivate func setOnline(_ online: Bool) async {
        let dropped = state.withLock { state in
            state.online = online
            defer { if !online { state.links = [] } }
            return online ? [] : state.links
        }
        for link in dropped { await link.close() }
    }

    package func link(to other: PeerDevice) async throws(ChannelError) -> any Link {
        guard isOnline, let remote = network.reachable(other) else { throw .unreachable }
        let (near, far) = MemoryLink.pair(near: peer, far: other)
        state.withLock { $0.links.append(near) }
        remote.state.withLock { $0.links.append(far) }
        remote.accept.yield(far)
        return near
    }
}

final class MemoryLink: Link {
    let peer: PeerDevice
    let incoming: AsyncStream<any Channel>
    private let accept: AsyncStream<any Channel>.Continuation
    private let me: PeerDevice
    private let state = Mutex<(other: MemoryLink?, channels: [MemoryChannel], closed: Bool)>((nil, [], false))

    private init(me: PeerDevice, peer: PeerDevice) {
        self.me = me
        self.peer = peer
        (incoming, accept) = AsyncStream.makeStream()
    }

    static func pair(near: PeerDevice, far: PeerDevice) -> (MemoryLink, MemoryLink) {
        let nearLink = MemoryLink(me: near, peer: far)
        let farLink = MemoryLink(me: far, peer: near)
        nearLink.state.withLock { $0.other = farLink }
        farLink.state.withLock { $0.other = nearLink }
        return (nearLink, farLink)
    }

    func open(_ name: ChannelName) async throws(ChannelError) -> any Channel {
        guard let other = state.withLock({ $0.closed ? nil : $0.other }) else { throw .closed }
        let (near, far) = MemoryChannel.pair(name: name, near: peer, far: me)
        state.withLock { $0.channels.append(near) }
        other.state.withLock { $0.channels.append(far) }
        other.accept.yield(far)
        return near
    }

    func close() async {
        let (other, channels) = state.withLock { state in
            defer { state = (nil, [], true) }
            return (state.other, state.channels)
        }
        for channel in channels { await channel.close() }
        accept.finish()
        await other?.close()
    }
}

final class MemoryChannel: Channel {
    let name: ChannelName
    let peer: PeerDevice
    let messages: AsyncThrowingStream<Data, any Error>
    let datagrams: AsyncStream<Data>
    let paths: AsyncStream<[NetworkPath]>
    private let inbox: AsyncThrowingStream<Data, any Error>.Continuation
    private let datagramInbox: AsyncStream<Data>.Continuation
    private let pathUpdates: AsyncStream<[NetworkPath]>.Continuation
    private let other = Mutex<MemoryChannel?>(nil)

    private init(name: ChannelName, peer: PeerDevice) {
        self.name = name
        self.peer = peer
        (messages, inbox) = AsyncThrowingStream.makeStream()
        (datagrams, datagramInbox) = AsyncStream.makeStream()
        (paths, pathUpdates) = AsyncStream.makeStream()
        pathUpdates.yield([NetworkPath(route: .direct, latency: .zero, isSelected: true)])
    }

    static func pair(name: ChannelName, near: PeerDevice, far: PeerDevice) -> (MemoryChannel, MemoryChannel) {
        let nearChannel = MemoryChannel(name: name, peer: near)
        let farChannel = MemoryChannel(name: name, peer: far)
        nearChannel.other.withLock { $0 = farChannel }
        farChannel.other.withLock { $0 = nearChannel }
        return (nearChannel, farChannel)
    }

    func send(_ message: Data) async throws(ChannelError) {
        guard let other = other.withLock({ $0 }) else { throw .closed }
        other.inbox.yield(message)
    }

    func sendDatagram(_ datagram: Data) throws(ChannelError) {
        guard let other = other.withLock({ $0 }) else { throw .closed }
        other.datagramInbox.yield(datagram)
    }

    func close() async {
        let other = other.withLock { other in
            defer { other = nil }
            return other
        }
        inbox.finish()
        datagramInbox.finish()
        pathUpdates.finish()
        await other?.close()
    }
}
