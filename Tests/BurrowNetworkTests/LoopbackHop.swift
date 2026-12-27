import BurrowTestSupport
import Foundation

final class LoopbackHop: Sendable {
    let port: UInt16
    private let socket: LoopbackSocket

    init?(to target: UInt16, answers: Bool) {
        guard let socket = LoopbackSocket.datagram() else { return nil }
        self.socket = socket
        port = socket.port
        Thread.detachNewThread { Self.pass(socket, to: target, answers: answers) }
    }

    func stop() {
        socket.interrupt()
    }

    private static func pass(_ socket: LoopbackSocket, to target: UInt16, answers: Bool) {
        var packet = [UInt8](repeating: 0, count: 1 << 16)
        var asker: UInt16?
        while true {
            var sender: UInt16 = 0
            let count = socket.receive(into: &packet, from: &sender)
            guard count > 0 else { break }
            let isAnswer = sender == target
            if !isAnswer { asker = sender }
            guard let next = isAnswer ? (answers ? asker : nil) : target else { continue }
            socket.send(packet[..<count], to: next)
        }
        #if !os(Windows)
        socket.close()
        #endif
    }
}
