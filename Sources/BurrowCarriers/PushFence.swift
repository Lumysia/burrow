import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

package struct PushFence: Sendable {
    let schemes: Set<String>
    let privateAddresses: Bool

    package static let publicHTTPS = PushFence(schemes: ["https"], privateAddresses: false)
    package static let anyLocal = PushFence(schemes: ["https", "http"], privateAddresses: true)

    func admits(_ url: URL) async -> Bool {
        guard let scheme = url.scheme?.lowercased(), schemes.contains(scheme), let host = url.host, !host.isEmpty else { return false }
        guard !privateAddresses else { return true }
        let addresses = await Task.detached { Self.resolve(host) }.value
        return !addresses.isEmpty && addresses.allSatisfy(Self.isPublic)
    }

    static func resolve(_ host: String) -> [[UInt8]] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        var list: UnsafeMutablePointer<addrinfo>?
        let name = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard getaddrinfo(name, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }
        var addresses: [[UInt8]] = []
        var next: UnsafeMutablePointer<addrinfo>? = first
        while let info = next {
            if let address = info.pointee.ai_addr {
                switch Int32(address.pointee.sa_family) {
                case AF_INET:
                    address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { addresses.append(withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }) }
                case AF_INET6:
                    address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { addresses.append(withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }) }
                default:
                    break
                }
            }
            next = info.pointee.ai_next
        }
        return addresses
    }

    static func isPublic(_ address: [UInt8]) -> Bool {
        switch address.count {
        case 4:
            let (a, b) = (address[0], address[1])
            return !(a == 0 || a == 10 || a == 127 || a >= 224
                || (a == 100 && b & 0xC0 == 64) || (a == 169 && b == 254)
                || (a == 172 && b & 0xF0 == 16) || (a == 192 && b == 168))
        case 16:
            if address[0..<10].allSatisfy({ $0 == 0 }) && address[10] == 0xFF && address[11] == 0xFF { return isPublic(Array(address[12...])) }
            if address.dropLast().allSatisfy({ $0 == 0 }) { return false }
            return !(address[0] & 0xFE == 0xFC || (address[0] == 0xFE && address[1] & 0xC0 == 0x80) || address[0] == 0xFF)
        default:
            return false
        }
    }
}
