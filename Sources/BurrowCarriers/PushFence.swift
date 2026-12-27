import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#elseif os(Windows)
import WinSDK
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
        #if os(Windows)
        var started = WSADATA()
        guard WSAStartup(0x0202, &started) == 0 else { return [] }
        defer { WSACleanup() }
        #endif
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

    static let reservedIPv4: [(prefix: [UInt8], bits: Int)] = [
        ([0, 0, 0, 0], 8), ([10, 0, 0, 0], 8), ([100, 64, 0, 0], 10), ([127, 0, 0, 0], 8), ([169, 254, 0, 0], 16), ([172, 16, 0, 0], 12),
        ([192, 0, 0, 0], 24), ([192, 0, 2, 0], 24), ([192, 88, 99, 0], 24), ([192, 168, 0, 0], 16), ([198, 18, 0, 0], 15),
        ([198, 51, 100, 0], 24), ([203, 0, 113, 0], 24), ([224, 0, 0, 0], 3),
    ]
    static let reservedIPv6: [(prefix: [UInt8], bits: Int)] = [
        ([0x20, 0x01, 0x00, 0x00], 23), ([0x20, 0x01, 0x0D, 0xB8], 32), ([0x20, 0x02, 0x00, 0x00], 16), ([0x3F, 0xFF, 0x00, 0x00], 20),
    ]
    static let translated: [[UInt8]] = [
        [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF],
        [0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0],
    ]

    static func isPublic(_ address: [UInt8]) -> Bool {
        switch address.count {
        case 4:
            return !reservedIPv4.contains { address.begins(with: $0.prefix, bits: $0.bits) }
        case 16:
            if translated.contains(where: address.starts(with:)) { return isPublic(Array(address[12...])) }
            return address[0] & 0xE0 == 0x20 && !reservedIPv6.contains { address.begins(with: $0.prefix, bits: $0.bits) }
        default:
            return false
        }
    }
}

private extension [UInt8] {
    func begins(with prefix: [UInt8], bits: Int) -> Bool {
        let (whole, rest) = bits.quotientAndRemainder(dividingBy: 8)
        guard prefix[..<whole] == self[..<whole] else { return false }
        return rest == 0 || (self[whole] ^ prefix[whole]) >> (8 - rest) == 0
    }
}
