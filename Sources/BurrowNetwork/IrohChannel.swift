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
    private let stream: MessageStream
    private let connection: Connection
    private let datagramInbox: AsyncStream<Data>.Continuation
    private let pathUpdates: AsyncStream<[NetworkPath]>.Continuation
    private let closed = Mutex(false)
    private let onClose: @Sendable (UInt32) -> Void

    init(header: ChannelHeader, peer: PeerDevice, stream: MessageStream, connection: Connection, paths current: [NetworkPath], onClose: @escaping @Sendable (UInt32) -> Void) {
        name = ChannelName(header.name)
        tag = header.tag
        self.peer = peer
        self.stream = stream
        self.connection = connection
        self.onClose = onClose
        let (messages, inbox) = AsyncThrowingStream.makeStream(of: Data.self)
        self.messages = messages
        (datagrams, datagramInbox) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(IrohChannel.datagramBacklog))
        (paths, pathUpdates) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        pathUpdates.yield(current)
        Task { [stream] in
            do {
                while let message = try await stream.receive(limit: UInt32(LinkProtocol.messageLimit)) {
                    inbox.yield(message)
                }
                inbox.finish()
            } catch {
                inbox.finish(throwing: ChannelError.closed)
            }
            await self.close()
        }
    }

    static let datagramBacklog = 256
    static let tagBytes = 4

    func send(_ message: Data) async throws(ChannelError) {
        guard message.count <= LinkProtocol.messageLimit else { throw .tooLarge(limit: LinkProtocol.messageLimit) }
        guard !closed.withLock({ $0 }) else { throw .closed }
        do {
            try await stream.send(message: message, limit: UInt32(LinkProtocol.messageLimit))
        } catch {
            throw .closed
        }
    }

    func sendDatagram(_ datagram: Data) throws(ChannelError) {
        guard !closed.withLock({ $0 }) else { throw .closed }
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
        guard closed.withLock({ closed in
            defer { closed = true }
            return !closed
        }) else { return }
        datagramInbox.finish()
        pathUpdates.finish()
        onClose(tag)
        await stream.finish()
    }

    func deliver(_ datagram: Data) {
        datagramInbox.yield(datagram)
    }

    func update(_ paths: [NetworkPath]) {
        pathUpdates.yield(paths)
    }
}
