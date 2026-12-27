import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#elseif os(Windows)
import WinSDK
#endif

#if os(Windows)
private typealias Handle = SOCKET
private typealias AddressLength = Int32
private let streamType = SOCK_STREAM
private let datagramType = SOCK_DGRAM
private let started: Void = {
    var data = WSADATA()
    _ = WSAStartup(0x0202, &data)
}()
#else
private typealias Handle = Int32
private typealias AddressLength = socklen_t
#if canImport(Glibc)
private let streamType = Int32(SOCK_STREAM.rawValue)
private let datagramType = Int32(SOCK_DGRAM.rawValue)
#else
private let streamType = SOCK_STREAM
private let datagramType = SOCK_DGRAM
#endif
#endif

package struct LoopbackSocket: Sendable {
    private let handle: Handle

    private init?(_ handle: Handle) {
        #if os(Windows)
        guard handle != INVALID_SOCKET else { return nil }
        #else
        guard handle >= 0 else { return nil }
        #endif
        self.handle = handle
        #if canImport(Darwin)
        option(SOL_SOCKET, SO_NOSIGPIPE, Int32(1))
        #endif
    }

    private static func make(_ type: Int32) -> LoopbackSocket? {
        #if os(Windows)
        _ = started
        #endif
        return LoopbackSocket(socket(AF_INET, type, 0))
    }

    private static func address(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = .init(AF_INET)
        address.sin_port = port.bigEndian
        _ = withUnsafeMutableBytes(of: &address.sin_addr) { $0.copyBytes(from: [127, 0, 0, 1]) }
        return address
    }

    private static var addressLength: AddressLength { AddressLength(MemoryLayout<sockaddr_in>.size) }

    private static func bound(_ type: Int32) -> LoopbackSocket? {
        guard let made = make(type) else { return nil }
        var here = address(0)
        let done = withUnsafeMutablePointer(to: &here) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(made.handle, $0, addressLength) == 0 }
        }
        guard done else {
            made.close()
            return nil
        }
        return made
    }

    package static func listener() -> LoopbackSocket? {
        guard let made = bound(streamType) else { return nil }
        guard listen(made.handle, 16) == 0 else {
            made.close()
            return nil
        }
        return made
    }

    package static func datagram() -> LoopbackSocket? {
        bound(datagramType)
    }

    package static func connected(to port: UInt16) -> LoopbackSocket? {
        guard let made = make(streamType) else { return nil }
        var there = address(port)
        let done = withUnsafePointer(to: &there) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(made.handle, $0, addressLength) == 0 }
        }
        guard done else {
            made.close()
            return nil
        }
        return made
    }

    package var port: UInt16 {
        var here = sockaddr_in()
        var length = Self.addressLength
        _ = withUnsafeMutablePointer(to: &here) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(handle, $0, &length) }
        }
        return UInt16(bigEndian: here.sin_port)
    }

    package func accept() -> LoopbackSocket? {
        #if os(Windows)
        LoopbackSocket(WinSDK.accept(handle, nil, nil))
        #elseif canImport(Glibc)
        LoopbackSocket(Glibc.accept(handle, nil, nil))
        #else
        LoopbackSocket(Darwin.accept(handle, nil, nil))
        #endif
    }

    package func receive(into buffer: inout [UInt8]) -> Int {
        buffer.withUnsafeMutableBytes { raw in
            #if os(Windows)
            Int(recv(handle, raw.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(raw.count), 0))
            #else
            Int(recv(handle, raw.baseAddress, raw.count, 0))
            #endif
        }
    }

    package func receive(into buffer: inout [UInt8], from port: inout UInt16) -> Int {
        var sender = sockaddr_in()
        var length = Self.addressLength
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &sender) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                        #if os(Windows)
                        Int(recvfrom(handle, raw.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(raw.count), 0, address, &length))
                        #else
                        Int(recvfrom(handle, raw.baseAddress, raw.count, 0, address, &length))
                        #endif
                    }
                }
            }
            #if os(Windows)
            if count < 0, WSAGetLastError() == WSAECONNRESET { continue }
            #endif
            port = UInt16(bigEndian: sender.sin_port)
            return count
        }
    }

    @discardableResult
    package func send(_ bytes: [UInt8]) -> Int {
        bytes.withUnsafeBytes { raw in
            #if os(Windows)
            Int(WinSDK.send(handle, raw.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(raw.count), 0))
            #elseif canImport(Glibc)
            Int(Glibc.send(handle, raw.baseAddress, raw.count, Int32(MSG_NOSIGNAL)))
            #else
            Int(Darwin.send(handle, raw.baseAddress, raw.count, 0))
            #endif
        }
    }

    package func send(_ bytes: ArraySlice<UInt8>, to port: UInt16) {
        var there = Self.address(port)
        bytes.withUnsafeBytes { raw in
            withUnsafePointer(to: &there) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    #if os(Windows)
                    _ = sendto(handle, raw.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(raw.count), 0, address, Self.addressLength)
                    #else
                    _ = sendto(handle, raw.baseAddress, raw.count, 0, address, Self.addressLength)
                    #endif
                }
            }
        }
    }

    private func option<Value>(_ level: Int32, _ name: Int32, _ value: Value) {
        var value = value
        withUnsafeBytes(of: &value) { raw in
            #if os(Windows)
            _ = setsockopt(handle, level, name, raw.baseAddress?.assumingMemoryBound(to: CChar.self), AddressLength(raw.count))
            #else
            _ = setsockopt(handle, level, name, raw.baseAddress, AddressLength(raw.count))
            #endif
        }
    }

    package func giveUpReceiving(after seconds: Int) {
        #if os(Windows)
        option(SOL_SOCKET, SO_RCVTIMEO, DWORD(seconds * 1000))
        #else
        option(SOL_SOCKET, SO_RCVTIMEO, timeval(tv_sec: .init(seconds), tv_usec: 0))
        #endif
    }

    package var wasReset: Bool {
        #if os(Windows)
        WSAGetLastError() == WSAECONNRESET
        #else
        errno == ECONNRESET
        #endif
    }

    package func finishSending() {
        #if os(Windows)
        _ = shutdown(handle, SD_SEND)
        #else
        _ = shutdown(handle, Int32(SHUT_WR))
        #endif
    }

    package func resetOnClose() {
        option(SOL_SOCKET, SO_LINGER, linger(l_onoff: 1, l_linger: 0))
    }

    package func interrupt() {
        #if os(Windows)
        close()
        #else
        _ = shutdown(handle, Int32(SHUT_RDWR))
        #endif
    }

    package func close() {
        #if os(Windows)
        _ = closesocket(handle)
        #elseif canImport(Glibc)
        _ = Glibc.close(handle)
        #else
        _ = Darwin.close(handle)
        #endif
    }
}
