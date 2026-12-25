import Foundation
import Synchronization
#if canImport(Glibc)
import Glibc
private let streamSocket = Int32(SOCK_STREAM.rawValue)
#else
import Darwin
private let streamSocket = SOCK_STREAM
#endif

final class HangingUpRelay: Sendable {
    let url: URL
    private let listener: Int32
    private let count = Mutex(0)

    var hangUps: Int { count.withLock { $0 } }

    init() {
        let listener = socket(AF_INET, streamSocket, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(listener, $0, length)
                _ = listen(listener, 16)
                _ = getsockname(listener, $0, &length)
            }
        }
        self.listener = listener
        url = URL(string: "wss://127.0.0.1:\(UInt16(bigEndian: address.sin_port))")!
        Thread.detachNewThread { [self] in
            while case let connection = accept(listener, nil, nil), connection >= 0 { hangUp(connection) }
        }
    }

    func stop() {
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    private func hangUp(_ connection: Int32) {
        defer { close(connection) }
        var hello = [UInt8](repeating: 0, count: 16384)
        let nonsense = Array("not a TLS server".utf8)
        guard recv(connection, &hello, hello.count, 0) > 0, send(connection, nonsense, nonsense.count, 0) == nonsense.count else { return }
        shutdown(connection, Int32(SHUT_WR))
        var linger = linger(l_onoff: 1, l_linger: 0)
        setsockopt(connection, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout.size(ofValue: linger)))
        count.withLock { $0 += 1 }
    }
}
