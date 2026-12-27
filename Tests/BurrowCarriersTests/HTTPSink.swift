import BurrowTestSupport
import Foundation
import Synchronization

final class HTTPSink: Sendable {
    let port: UInt16
    private let listener: LoopbackSocket
    private let bodies = Mutex<[Data]>([])

    init() {
        let listener = LoopbackSocket.listener()!
        port = listener.port
        self.listener = listener
        Thread.detachNewThread { [self] in
            while let connection = listener.accept() {
                var request = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = connection.receive(into: &buffer)
                    guard count > 0 else { break }
                    request.append(contentsOf: buffer[0..<count])
                    if let end = request.range(of: Data("\r\n\r\n".utf8)), request.count >= end.upperBound + Self.contentLength(request[..<end.lowerBound]) { break }
                }
                if let end = request.range(of: Data("\r\n\r\n".utf8)) { bodies.withLock { $0.append(request[end.upperBound...]) } }
                connection.send(Array("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                connection.close()
            }
        }
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)/doorbell")! }
    var received: [Data] { bodies.withLock { $0 } }

    func stop() {
        listener.interrupt()
        #if !os(Windows)
        listener.close()
        #endif
    }

    static func contentLength(_ head: Data) -> Int {
        String(decoding: head, as: UTF8.self).split(separator: "\r\n")
            .first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
    }
}
