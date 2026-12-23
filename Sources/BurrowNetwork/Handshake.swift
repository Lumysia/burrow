import BurrowCore
import BurrowShim
import Foundation
import Synchronization

package enum LinkProtocol {
    package static let newest: UInt32 = 2
    package static let oldest: UInt32 = 2
    package static let messageLimit = 16 << 20
    static let alpn = Data("burrow/1".utf8)
    static let handshakeLimit = 256 << 10
    static let bindingLength: UInt32 = 32
    static let handshakeDeadline: Duration = .seconds(15)
    package static let dialLimit: Duration = .seconds(60)
    package static let boardLimit: Duration = .seconds(10)
}

enum HandshakeError: Error, Equatable {
    case refused
    case peerNeedsUpdate
    case appNeedsUpdate
    case superseded(proven: Bool)
    case timedOut

    var gaveWay: Bool {
        if case .superseded = self { true } else { false }
    }
}

package enum Role: UInt8, Codable, Sendable {
    case dialer
    case listener
}

package struct Hello: Codable, Sendable {
    package let oldest: UInt32
    package let newest: UInt32
    package let suites: [Suite]
    package let device: PeerDevice
    package let signer: VerifyingKey
    package let credential: Data
}

package struct Transcript: Codable, Sendable {
    package let role: Role
    package let dialer: Data
    package let listener: Data
    package let version: UInt32
    package let suite: Suite
    package let binding: Data
}

package struct Ready: Codable, Sendable {
    package let version: UInt32
}

struct Agreement: Equatable {
    let version: UInt32
    let suite: Suite

    init(_ mine: Hello, _ theirs: Hello) throws(HandshakeError) {
        guard theirs.newest >= mine.oldest else { throw .peerNeedsUpdate }
        guard mine.newest >= theirs.oldest else { throw .appNeedsUpdate }
        guard let suite = Suite.best(sharedWith: theirs.suites), theirs.signer.suite == suite else { throw .refused }
        version = min(mine.newest, theirs.newest)
        self.suite = suite
    }
}

struct Handshake {
    let device: LocalDevice
    let directory: any DeviceDirectory
    let connection: Connection

    struct Outcome: Sendable {
        let peer: PeerDevice
        let version: UInt32
        let stream: MessageStream
    }

    func dial(expecting peer: PeerDevice) async throws(HandshakeError) -> Outcome {
        let proven = Mutex(false)
        return try await deadline(proven: { proven.withLock { $0 } }) {
            let stream = try await connection.open()
            let mine = try await hello()
            try await stream.send(message: mine.bytes, limit: UInt32(LinkProtocol.handshakeLimit))
            let theirs = try await receiveHello(stream)
            guard theirs.value.device == peer else { throw HandshakeError.refused }
            let agreement = try Agreement(mine.value, theirs.value)
            try await admit(theirs.value)
            try await prove(.dialer, dialer: mine.bytes, listener: theirs.bytes, agreement, on: stream)
            try await check(.listener, by: theirs.value, dialer: mine.bytes, listener: theirs.bytes, agreement, on: stream)
            proven.withLock { $0 = true }
            try await send(Ready(version: agreement.version), on: stream)
            _ = try await receive(Ready.self, on: stream)
            return Outcome(peer: theirs.value.device, version: agreement.version, stream: stream)
        }
    }

    func listen(keeping keep: @escaping @Sendable (PeerDevice) async -> Bool) async throws(HandshakeError) -> Outcome {
        try await deadline(proven: { true }) {
            guard let stream = await connection.accept() else { throw HandshakeError.refused }
            let theirs = try await receiveHello(stream)
            try await self.admit(theirs.value)
            let mine = try await hello()
            try await stream.send(message: mine.bytes, limit: UInt32(LinkProtocol.handshakeLimit))
            let agreement = try Agreement(mine.value, theirs.value)
            try await prove(.listener, dialer: theirs.bytes, listener: mine.bytes, agreement, on: stream)
            try await check(.dialer, by: theirs.value, dialer: theirs.bytes, listener: mine.bytes, agreement, on: stream)
            guard await keep(theirs.value.device) else {
                withExtendedLifetime(stream) { connection.close(.superseded) }
                throw HandshakeError.superseded(proven: true)
            }
            _ = try await receive(Ready.self, on: stream)
            try await send(Ready(version: agreement.version), on: stream)
            return Outcome(peer: theirs.value.device, version: agreement.version, stream: stream)
        }
    }

    private func hello() async throws -> (value: Hello, bytes: Data) {
        let value = Hello(
            oldest: LinkProtocol.oldest,
            newest: LinkProtocol.newest,
            suites: Suite.spoken,
            device: device.peer,
            signer: device.signer.verifyingKey,
            credential: await directory.credential()
        )
        return (value, try Wire.encode(value))
    }

    private func receiveHello(_ stream: MessageStream) async throws -> (value: Hello, bytes: Data) {
        guard let bytes = try await stream.receive(limit: UInt32(LinkProtocol.handshakeLimit)) else { throw HandshakeError.refused }
        return (try Wire.decode(Hello.self, from: bytes, limit: LinkProtocol.handshakeLimit), bytes)
    }

    private func admit(_ hello: Hello) async throws {
        guard await directory.admits(hello.device, signer: hello.signer, credential: hello.credential) else { throw HandshakeError.refused }
    }

    private func transcript(_ role: Role, dialer: Data, listener: Data, _ agreement: Agreement) throws -> Data {
        let binding = try connection.keyingMaterial(label: Data(Purpose.tlsExporter.label.utf8), context: Data(), length: LinkProtocol.bindingLength)
        return try Wire.encode(Transcript(role: role, dialer: dialer, listener: listener, version: agreement.version, suite: agreement.suite, binding: binding))
    }

    private func prove(_ role: Role, dialer: Data, listener: Data, _ agreement: Agreement, on stream: MessageStream) async throws {
        let signature = device.signer.sign(try transcript(role, dialer: dialer, listener: listener, agreement), for: .linkHandshake)
        try await send(signature, on: stream)
    }

    private func check(_ role: Role, by hello: Hello, dialer: Data, listener: Data, _ agreement: Agreement, on stream: MessageStream) async throws {
        let signature = try await receive(Signature.self, on: stream)
        let signed = try transcript(role, dialer: dialer, listener: listener, agreement)
        guard hello.signer.isValidSignature(signature, for: signed, purpose: .linkHandshake) else { throw HandshakeError.refused }
    }

    private func send(_ value: some Encodable, on stream: MessageStream) async throws {
        try await stream.send(message: try Wire.encode(value), limit: UInt32(LinkProtocol.handshakeLimit))
    }

    private func receive<Value: Decodable>(_ type: Value.Type, on stream: MessageStream) async throws -> Value {
        guard let bytes = try await stream.receive(limit: UInt32(LinkProtocol.handshakeLimit)) else { throw HandshakeError.refused }
        return try Wire.decode(type, from: bytes, limit: LinkProtocol.handshakeLimit)
    }

    private func deadline(proven: @Sendable () -> Bool, _ body: @escaping @Sendable () async throws -> Outcome) async throws(HandshakeError) -> Outcome {
        let connection = connection
        do {
            return try await withThrowingTaskGroup(of: Outcome?.self) { group in
                group.addTask { try await body() }
                group.addTask {
                    try? await Task.sleep(for: LinkProtocol.handshakeDeadline)
                    return nil
                }
                defer { group.cancelAll() }
                guard let outcome = try await group.next() ?? nil else {
                    connection.close(.handshakeFailed)
                    throw HandshakeError.timedOut
                }
                return outcome
            }
        } catch {
            if connection.closeCode() == LinkClose.superseded.rawValue { throw .superseded(proven: proven()) }
            connection.close(.handshakeFailed)
            throw error as? HandshakeError ?? .refused
        }
    }
}

enum LinkClose: UInt32 {
    case done = 0
    case handshakeFailed = 1
    case superseded = 2
}

extension Connection {
    func close(_ reason: LinkClose) {
        close(code: reason.rawValue, reason: Data())
    }
}
