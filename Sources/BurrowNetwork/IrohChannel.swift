import BurrowCore
import BurrowShim
import Foundation
import Synchronization

package struct ChannelHeader: Codable, Sendable {
    package let name: String
    package let tag: UInt32
}

final class IrohChannel: Channel {
    let name: ChannelName
    let peer: PeerDevice
    let tag: UInt32
    let messages: AsyncThrowingStream<Data, any Error>
    let datagrams: AsyncStream<Data>
    let paths: AsyncStream<[NetworkPath]>
    private let connection: Connection
    private let line: ChannelLine

    init(header: ChannelHeader, peer: PeerDevice, stream: MessageStream, connection: Connection, paths current: [NetworkPath], onClose: @escaping @Sendable (UInt32) -> Void) {
        name = ChannelName(header.name)
        tag = header.tag
        self.peer = peer
        self.connection = connection
        let (datagrams, datagramInbox) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(IrohChannel.datagramBacklog))
        let (paths, pathUpdates) = AsyncStream.makeStream(of: [NetworkPath].self, bufferingPolicy: .bufferingNewest(1))
        let line = ChannelLine(stream: stream, datagrams: datagramInbox, paths: pathUpdates) { onClose(header.tag) }
        self.datagrams = datagrams
        self.paths = paths
        self.line = line
        messages = AsyncThrowingStream { try await line.next() }
        pathUpdates.yield(current)
    }

    static let datagramBacklog = 256
    static let tagBytes = 4

    func send(_ message: Data) async throws(ChannelError) {
        try await line.send(message)
    }

    func sendDatagram(_ datagram: Data) throws(ChannelError) {
        guard line.isOpen else { throw .closed }
        let limit = connection.maxDatagramSize().map { Int($0) - Self.tagBytes } ?? 0
        guard datagram.count <= limit else { throw .tooLarge(limit: max(limit, 0)) }
        var framed = Data(capacity: Self.tagBytes + datagram.count)
        withUnsafeBytes(of: tag.bigEndian) { framed.append(contentsOf: $0) }
        framed.append(datagram)
        do {
            try connection.sendDatagram(datagram: framed)
        } catch {
            throw .closed
        }
    }

    func close() async {
        await line.close()
    }

    func linkEnded() {
        line.end()
    }

    func deliver(_ datagram: Data) {
        line.datagrams.yield(datagram)
    }

    func update(_ paths: [NetworkPath]) {
        line.paths.yield(paths)
    }
}

private final class ChannelLine: Sendable {
    let datagrams: AsyncStream<Data>.Continuation
    let paths: AsyncStream<[NetworkPath]>.Continuation
    private let stream: MessageStream
    private let onEnd: @Sendable () -> Void
    private let open = Mutex(true)

    init(stream: MessageStream, datagrams: AsyncStream<Data>.Continuation, paths: AsyncStream<[NetworkPath]>.Continuation, onEnd: @escaping @Sendable () -> Void) {
        self.stream = stream
        self.datagrams = datagrams
        self.paths = paths
        self.onEnd = onEnd
    }

    var isOpen: Bool { open.withLock { $0 } }

    func next() async throws -> Data? {
        let stream = stream
        do {
            let message = try await withTaskCancellationHandler {
                try await stream.receive(limit: UInt32(LinkProtocol.messageLimit))
            } onCancel: {
                stream.stopReceiving()
            }
            if message == nil, !Task.isCancelled { await close() }
            return message
        } catch {
            await close()
            throw ChannelError.closed
        }
    }

    func send(_ message: Data) async throws(ChannelError) {
        guard message.count <= LinkProtocol.messageLimit else { throw .tooLarge(limit: LinkProtocol.messageLimit) }
        guard isOpen else { throw .closed }
        do {
            try await stream.send(message: message, limit: UInt32(LinkProtocol.messageLimit))
        } catch {
            throw .closed
        }
    }

    func close() async {
        guard end() else { return }
        await stream.finish()
    }

    @discardableResult func end() -> Bool {
        guard open.withLock({ open in
            defer { open = false }
            return open
        }) else { return false }
        datagrams.finish()
        paths.finish()
        onEnd()
        return true
    }
}
