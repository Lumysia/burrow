import Foundation
import Synchronization
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

final class HTTPSink: Sendable {
    enum Manner {
        case plain, late, silent, endless
    }

    let port: UInt16
    private let listener: Int32
    private let isOpen = Mutex(true)
    private let requests = Mutex<[(head: String, body: Data)]>([])

    init(status: Int = 200, manner: Manner = .plain) {
        #if canImport(Glibc)
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) } }
        _ = listen(listener, 8)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } }
        port = UInt16(bigEndian: address.sin_port)
        self.listener = listener
        Thread.detachNewThread { [self] in
            while isOpen.withLock(\.self) {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else { return }
                var request = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = read(connection, &buffer, buffer.count)
                    guard count > 0 else { break }
                    request.append(contentsOf: buffer[0..<count])
                    if let end = request.range(of: Data("\r\n\r\n".utf8)), request.count >= end.upperBound + Self.contentLength(request[..<end.lowerBound]) { break }
                }
                if let end = request.range(of: Data("\r\n\r\n".utf8)) { requests.withLock { $0.append((String(decoding: request[..<end.lowerBound], as: UTF8.self), Data(request[end.upperBound...]))) } }
                if manner == .silent { continue }
                if manner == .late { Thread.sleep(forTimeInterval: 0.3) }
                let length = manner == .endless ? 1 << 30 : 0
                let response = Array("HTTP/1.1 \(status) Answer\r\nSet-Cookie: seen=ana; Path=/\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n".utf8)
                #if canImport(Glibc)
                let quiet = Int32(MSG_NOSIGNAL)
                #else
                var isQuiet: Int32 = 1
                setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &isQuiet, socklen_t(MemoryLayout.size(ofValue: isQuiet)))
                let quiet: Int32 = 0
                #endif
                _ = send(connection, response, response.count, quiet)
                if manner == .endless { while send(connection, buffer, buffer.count, quiet) > 0 {} }
                close(connection)
            }
        }
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)/doorbell")! }
    var received: [Data] { requests.withLock { $0.map(\.body) } }
    var heads: [String] { requests.withLock { $0.map(\.head) } }

    func stop() {
        isOpen.withLock { $0 = false }
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    static func contentLength(_ head: Data) -> Int {
        String(decoding: head, as: UTF8.self).split(separator: "\r\n")
            .first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
    }
}
