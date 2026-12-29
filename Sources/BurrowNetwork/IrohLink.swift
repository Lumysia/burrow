import BurrowCore
import BurrowShim
import Foundation
import Synchronization

final class IrohLink: Link {
    let peer: PeerDevice
    let incoming: AsyncStream<any LinkChannel>
    let role: Role
    let version: UInt32
    private let connection: Connection
    private let accept: AsyncStream<any LinkChannel>.Continuation
    private let state = Mutex(State())

    private struct State {
        var channels: [UInt32: IrohChannel] = [:]
        var nextTag: UInt32 = 0
        var paths: [NetworkPath] = []
        var closed = false
    }

    static let headerLimit = 1 << 10

    init(peer: PeerDevice, role: Role, version: UInt32, connection: Connection) {
        self.peer = peer
        self.role = role
        self.version = version
        self.connection = connection
        (incoming, accept) = AsyncStream.makeStream()
        let paths = connection.paths().map(NetworkPath.init)
        state.withLock { state in
            state.nextTag = role == .dialer ? 0 : 1
            state.paths = paths
        }
    }

    func start(onClose: @escaping @Sendable (IrohLink) async -> Void) {
        Task { await acceptChannels() }
        Task { await receiveDatagrams() }
        Task { await receiveFrames() }
        Task { await followPaths() }
        Task {
            _ = await connection.closed()
            shutDown()
            await onClose(self)
        }
    }

    var paths: [NetworkPath] { state.withLock { $0.paths } }

    var isCarriedNearby: Bool { Self.isCarriedNearby(connection.paths()) }

    static func isCarriedNearby(_ paths: [PathInfo]) -> Bool {
        paths.contains { $0.relay == nil && $0.address.contains(Loopback.host) }
    }

    var isClosed: Bool { state.withLock { $0.closed } }

    func open(_ name: ChannelName) async throws(ChannelError) -> any LinkChannel {
        guard let tag = state.withLock({ state -> UInt32? in
            guard !state.closed else { return nil }
            defer { state.nextTag &+= 2 }
            return state.nextTag
        }) else { throw .closed }
        let header = ChannelHeader(name: name.rawValue, tag: tag)
        do {
            let stream = try await connection.open()
            try await stream.send(message: try Wire.encode(header), limit: UInt32(Self.headerLimit))
            return try adopt(header, stream: stream)
        } catch let error as ChannelError {
            throw error
        } catch {
            throw .closed
        }
    }

    func close() async {
        connection.close(.done)
        shutDown()
    }

    func close(_ reason: LinkClose) {
        connection.close(reason)
    }

    private func adopt(_ header: ChannelHeader, stream: MessageStream) throws(ChannelError) -> IrohChannel {
        try state.withLock { state throws(ChannelError) in
            guard !state.closed, state.channels[header.tag] == nil else { throw .closed }
            let channel = IrohChannel(header: header, peer: peer, stream: stream, connection: connection, paths: state.paths) { [weak self] tag in
                self?.state.withLock { _ = $0.channels.removeValue(forKey: tag) }
            }
            state.channels[header.tag] = channel
            return channel
        }
    }

    private func acceptChannels() async {
        let theirParity: UInt32 = role == .dialer ? 1 : 0
        while let stream = await connection.accept() {
            Task {
                guard let bytes = try? await stream.receive(limit: UInt32(Self.headerLimit)),
                      let header = try? Wire.decode(ChannelHeader.self, from: bytes, limit: Self.headerLimit),
                      header.tag % 2 == theirParity,
                      let channel = try? adopt(header, stream: stream)
                else {
                    await stream.finish()
                    return
                }
                accept.yield(channel)
            }
        }
    }

    private func receiveDatagrams() async {
        while let datagram = await connection.receiveDatagram() {
            guard let (channel, payload) = addressed(datagram) else { continue }
            channel.deliver(datagram: payload)
        }
    }

    private func receiveFrames() async {
        while let frame = await connection.receiveFrame() {
            guard let (channel, payload) = addressed(frame) else { continue }
            channel.deliver(frame: payload)
        }
    }

    private func addressed(_ tagged: Data) -> (IrohChannel, Data)? {
        guard tagged.count >= IrohChannel.tagBytes else { return nil }
        let tag = tagged.prefix(IrohChannel.tagBytes).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return state.withLock { $0.channels[tag] }.map { ($0, tagged.dropFirst(IrohChannel.tagBytes)) }
    }

    private func followPaths() async {
        repeat {
            let paths = connection.paths().map(NetworkPath.init)
            let channels = state.withLock { state in
                state.paths = paths
                return Array(state.channels.values)
            }
            for channel in channels { channel.update(paths) }
        } while await connection.pathsChanged()
    }

    private func shutDown() {
        let channels = state.withLock { state -> [IrohChannel] in
            guard !state.closed else { return [] }
            state.closed = true
            return Array(state.channels.values)
        }
        accept.finish()
        for channel in channels { channel.linkEnded() }
    }
}

extension LinkLoad {
    init(_ load: LoadInfo) {
        self.init(
            roundTrip: .microseconds(Int64(clamping: load.rttMicros)),
            bitsPerSecond: load.bitsPerSecond,
            packetsSent: load.sentPackets,
            packetsLost: load.lostPackets,
            datagramRoom: Int(clamping: load.datagramRoom)
        )
    }
}

extension NetworkPath {
    init(_ path: PathInfo) {
        self.init(
            route: path.relay.map { .relay($0) } ?? .direct,
            latency: .microseconds(Int64(clamping: path.rttMicros)),
            isSelected: path.selected
        )
    }
}
