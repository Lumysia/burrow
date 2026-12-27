import BurrowTestSupport
import Foundation

final class TCPProbe {
    private let socket: LoopbackSocket

    init?(_ url: URL) {
        guard let port = url.port, let socket = LoopbackSocket.connected(to: UInt16(port)) else { return nil }
        self.socket = socket
    }

    func isClosed(waitingSeconds seconds: Int) -> Bool {
        socket.giveUpReceiving(after: seconds)
        var byte: [UInt8] = [0]
        let read = socket.receive(into: &byte)
        return read == 0 || (read < 0 && socket.wasReset)
    }

    deinit {
        socket.close()
    }
}
