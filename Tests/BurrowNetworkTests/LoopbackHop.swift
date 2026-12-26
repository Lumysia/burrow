import Foundation
#if canImport(Glibc)
import Glibc
private let datagramSocket = Int32(SOCK_DGRAM.rawValue)
#else
import Darwin
private let datagramSocket = SOCK_DGRAM
#endif

final class LoopbackHop: Sendable {
    let port: UInt16
    private let descriptor: Int32

    init?(to target: UInt16, answers: Bool) {
        let descriptor = socket(AF_INET, datagramSocket, 0)
        guard descriptor >= 0 else { return nil }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var here = Self.loopback(0)
        let bound = withUnsafeMutablePointer(to: &here) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0 }
        }
        guard bound else {
            close(descriptor)
            return nil
        }
        self.descriptor = descriptor
        port = UInt16(bigEndian: here.sin_port)
        Thread.detachNewThread { Self.pass(descriptor, to: target, answers: answers) }
    }

    func stop() {
        shutdown(descriptor, Int32(SHUT_RDWR))
    }

    private static func loopback(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port.bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    private static func pass(_ descriptor: Int32, to target: UInt16, answers: Bool) {
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        var packet = [UInt8](repeating: 0, count: 1 << 16)
        let there = loopback(target)
        var asker: sockaddr_in?
        while true {
            var sender = sockaddr_in()
            var length = size
            let count = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, &packet, packet.count, 0, $0, &length) }
            }
            guard count > 0 else { break }
            let isAnswer = UInt16(bigEndian: sender.sin_port) == target
            if !isAnswer { asker = sender }
            guard var next = isAnswer ? (answers ? asker : nil) : there else { continue }
            _ = withUnsafePointer(to: &next) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(descriptor, packet, count, 0, $0, size) }
            }
        }
        close(descriptor)
    }
}
