import BurrowCore
import BurrowShim
import Foundation
import Synchronization

package struct ChannelHeader: Codable, Sendable {
    package let name: String
    package let tag: UInt32
}

final class IrohChannel: LinkChannel {
    let name: ChannelName
    let peer: PeerDevice
    let tag: UInt32
    let messages: AsyncThrowingStream<Data, any Error>
    let datagrams: AsyncStream<Data>
    let paths: AsyncStream<[NetworkPath]>
    let frames: AsyncStream<Data>
    private let connection: Connection
    private let line: ChannelLine

    init(header: ChannelHeader, peer: PeerDevice, stream: MessageStream, connection: Connection, paths current: [NetworkPath], onClose: @escaping @Sendable (UInt32) -> Void) {
        name = ChannelName(header.name)
        tag = header.tag
        self.peer = peer
        self.connection = connection
        let (datagrams, datagramInbox) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(IrohChannel.datagramBacklog))
        let (paths, pathUpdates) = AsyncStream.makeStream(of: [NetworkPath].self, bufferingPolicy: .bufferingNewest(1))
        let reading = FrameReading { connection.frames(tag: header.tag) }
        let line = ChannelLine(stream: stream, datagrams: datagramInbox, frames: reading, paths: pathUpdates) { onClose(header.tag) }
        self.datagrams = datagrams
        self.paths = paths
        frames = AsyncStream { await reading.next() } onCancel: { reading.end() }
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
        do {
            try connection.sendDatagram(datagram: tagged(datagram))
        } catch {
            throw .closed
        }
    }

    func sendFrame(_ frame: Data, within limit: Duration) async throws(ChannelError) -> Bool {
        guard frame.count <= FrameLimit.bytes else { throw .tooLarge(limit: FrameLimit.bytes) }
        guard line.isOpen else { throw .closed }
        do {
            return try await connection.sendFrame(tag: tag, frame: frame, priority: ChannelPriority.media.rawValue, withinMs: FrameLimit.milliseconds(limit))
        } catch {
            throw .closed
        }
    }

    func setPriority(_ priority: ChannelPriority) {
        line.setPriority(priority)
    }

    var load: LinkLoad? { connection.load().map(LinkLoad.init) }

    private func tagged(_ payload: Data) -> Data {
        var tagged = Data(capacity: Self.tagBytes + payload.count)
        withUnsafeBytes(of: tag.bigEndian) { tagged.append(contentsOf: $0) }
        tagged.append(payload)
        return tagged
    }

    func close() async {
        await line.close()
    }

    func linkEnded() {
        line.end()
    }

    func deliver(datagram: Data) {
        line.datagrams.yield(datagram)
    }

    func update(_ paths: [NetworkPath]) {
        line.paths.yield(paths)
    }
}

private final class FrameReading: Sendable {
    private enum Stage {
        case unread, reading(FrameInbox), ended
    }

    private let begin: @Sendable () -> FrameInbox
    private let stage = Mutex(Stage.unread)

    init(begin: @escaping @Sendable () -> FrameInbox) {
        self.begin = begin
    }

    func next() async -> Data? {
        let inbox = stage.withLock { stage -> FrameInbox? in
            switch stage {
            case .unread:
                let inbox = begin()
                stage = .reading(inbox)
                return inbox
            case .reading(let inbox): return inbox
            case .ended: return nil
            }
        }
        return await inbox?.next()
    }

    func end() {
        stage.withLock { stage in
            if case .reading(let inbox) = stage { inbox.end() }
            stage = .ended
        }
    }
}

private final class ChannelLine: Sendable {
    let datagrams: AsyncStream<Data>.Continuation
    private let frames: FrameReading
    let paths: AsyncStream<[NetworkPath]>.Continuation
    private let stream: MessageStream
    private let onEnd: @Sendable () -> Void
    private let open = Mutex(true)

    init(stream: MessageStream, datagrams: AsyncStream<Data>.Continuation, frames: FrameReading, paths: AsyncStream<[NetworkPath]>.Continuation, onEnd: @escaping @Sendable () -> Void) {
        self.stream = stream
        self.datagrams = datagrams
        self.frames = frames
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

    func setPriority(_ priority: ChannelPriority) {
        stream.setPriority(priority: priority.rawValue)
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
        frames.end()
        paths.finish()
        onEnd()
        return true
    }
}
