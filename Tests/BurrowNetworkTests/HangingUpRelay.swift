import BurrowTestSupport
import Foundation
import Synchronization

final class HangingUpRelay: Sendable {
    let url: URL
    private let listener: LoopbackSocket
    private let count = Mutex(0)

    var hangUps: Int { count.withLock { $0 } }

    init() {
        let listener = LoopbackSocket.listener()!
        self.listener = listener
        url = URL(string: "wss://127.0.0.1:\(listener.port)")!
        Thread.detachNewThread { [self] in
            while let connection = listener.accept() { hangUp(connection) }
        }
    }

    func stop() {
        listener.interrupt()
        #if !os(Windows)
        listener.close()
        #endif
    }

    private func hangUp(_ connection: LoopbackSocket) {
        defer { connection.close() }
        var hello = [UInt8](repeating: 0, count: 16384)
        let nonsense = Array("not a TLS server".utf8)
        guard connection.receive(into: &hello) > 0, connection.send(nonsense) == nonsense.count else { return }
        connection.finishSending()
        connection.resetOnClose()
        count.withLock { $0 += 1 }
    }
}
