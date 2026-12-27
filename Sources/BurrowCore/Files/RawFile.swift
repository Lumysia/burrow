import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

#if os(Windows)
private let setSparse: DWORD = 0x000900C4
private let queryAllocatedRanges: DWORD = 0x000940CF

private struct AllocatedRange {
    var offset: Int64 = 0
    var length: Int64 = 0
}

private func withWidePath<T>(_ url: URL, _ body: (UnsafePointer<WCHAR>) -> T) -> T {
    url.withUnsafeFileSystemRepresentation { String(cString: $0!) }.withCString(encodedAs: UTF16.self, body)
}
#elseif os(Linux)
private let seekData: Int32 = 3
private let seekHole: Int32 = 4
#else
private let seekData = SEEK_DATA
private let seekHole = SEEK_HOLE
#endif

package struct RawFile: Sendable {
    private let descriptor: Int

    #if os(Windows)
    private var handle: HANDLE { HANDLE(bitPattern: descriptor)! }

    package init?(_ url: URL, writing: Bool) {
        let opened = withWidePath(url) { path in
            CreateFileW(path, writing ? DWORD(GENERIC_WRITE) : DWORD(GENERIC_READ),
                        DWORD(FILE_SHARE_READ) | DWORD(FILE_SHARE_WRITE) | DWORD(FILE_SHARE_DELETE),
                        nil, DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
        }
        guard let opened, opened != INVALID_HANDLE_VALUE else { return nil }
        descriptor = Int(bitPattern: opened)
    }

    package func close() {
        CloseHandle(handle)
    }

    package func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> Int? {
        var position = Self.position(offset)
        var count: DWORD = 0
        if ReadFile(handle, buffer.baseAddress, DWORD(min(buffer.count, 1 << 30)), &count, &position) { return Int(count) }
        return GetLastError() == DWORD(ERROR_HANDLE_EOF) ? 0 : nil
    }

    package func write(_ buffer: UnsafeRawBufferPointer, at offset: UInt64) -> Int? {
        var position = Self.position(offset)
        var count: DWORD = 0
        guard WriteFile(handle, buffer.baseAddress, DWORD(min(buffer.count, 1 << 30)), &count, &position) else { return nil }
        return Int(count)
    }

    private static func position(_ offset: UInt64) -> OVERLAPPED {
        var position = OVERLAPPED()
        position.Offset = DWORD(truncatingIfNeeded: offset)
        position.OffsetHigh = DWORD(truncatingIfNeeded: offset >> 32)
        return position
    }

    private func allocated(at offset: UInt64, size: UInt64) -> (ranges: [AllocatedRange], more: Bool)? {
        var asked = AllocatedRange(offset: Int64(offset), length: Int64(size))
        var found = [AllocatedRange](repeating: AllocatedRange(), count: 2)
        var bytes: DWORD = 0
        let done = found.withUnsafeMutableBytes { output in
            DeviceIoControl(handle, queryAllocatedRanges, &asked, DWORD(MemoryLayout<AllocatedRange>.size),
                            output.baseAddress, DWORD(output.count), &bytes, nil)
        }
        let more = !done && GetLastError() == DWORD(ERROR_MORE_DATA)
        guard done || more else { return nil }
        return (Array(found.prefix(Int(bytes) / MemoryLayout<AllocatedRange>.stride)), more)
    }

    package func hasNoHole(below size: UInt64) -> Bool {
        guard size > 0, let (ranges, more) = allocated(at: 0, size: size) else { return true }
        guard !more, ranges.count == 1, let range = ranges.first else { return false }
        return range.offset <= 0 && UInt64(range.offset + range.length) >= size
    }

    package func hasData(at offset: UInt64, size: Int) -> Bool {
        guard let (ranges, more) = allocated(at: offset, size: UInt64(size)) else { return true }
        return more || !ranges.isEmpty
    }

    package static func extend(_ url: URL, to size: UInt64) -> Bool {
        guard let file = RawFile(url, writing: true) else { return false }
        defer { file.close() }
        var bytes: DWORD = 0
        _ = DeviceIoControl(file.handle, setSparse, nil, 0, nil, 0, &bytes, nil)
        var end = LARGE_INTEGER()
        end.QuadPart = Int64(size)
        return SetFilePointerEx(file.handle, end, nil, DWORD(FILE_BEGIN)) && SetEndOfFile(file.handle)
    }

    package static func replace(_ file: URL, with temporary: URL) -> Bool {
        guard let written = RawFile(temporary, writing: true) else { return false }
        let flushed = FlushFileBuffers(written.handle)
        written.close()
        return flushed && withWidePath(temporary) { from in
            withWidePath(file) { to in
                MoveFileExW(from, to, DWORD(MOVEFILE_REPLACE_EXISTING) | DWORD(MOVEFILE_WRITE_THROUGH))
            }
        }
    }
    #else
    private var file: Int32 { Int32(descriptor) }

    package init?(_ url: URL, writing: Bool) {
        let opened = open(url.path, (writing ? O_WRONLY : O_RDONLY) | O_CLOEXEC)
        guard opened >= 0 else { return nil }
        descriptor = Int(opened)
    }

    package func close() {
        #if canImport(Darwin)
        _ = Darwin.close(file)
        #else
        _ = Glibc.close(file)
        #endif
    }

    package func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> Int? {
        while true {
            let count = pread(file, buffer.baseAddress, buffer.count, off_t(offset))
            if count >= 0 { return count }
            if errno != EINTR { return nil }
        }
    }

    package func write(_ buffer: UnsafeRawBufferPointer, at offset: UInt64) -> Int? {
        let count = pwrite(file, buffer.baseAddress, buffer.count, off_t(offset))
        return count >= 0 ? count : nil
    }

    package func hasNoHole(below size: UInt64) -> Bool {
        let hole = lseek(file, 0, seekHole)
        return hole < 0 || UInt64(hole) >= size
    }

    package func hasData(at offset: UInt64, size: Int) -> Bool {
        let next = lseek(file, off_t(offset), seekData)
        guard next >= 0 else { return errno != ENXIO }
        return UInt64(next) < offset + UInt64(size)
    }

    package static func extend(_ url: URL, to size: UInt64) -> Bool {
        guard let file = RawFile(url, writing: true) else { return false }
        defer { file.close() }
        return ftruncate(file.file, off_t(size)) == 0
    }

    package static func replace(_ file: URL, with temporary: URL) -> Bool {
        flush(temporary) && rename(temporary.path, file.path) == 0 && flush(file.deletingLastPathComponent())
    }

    private static func flush(_ url: URL) -> Bool {
        guard let opened = RawFile(url, writing: false) else { return false }
        defer { opened.close() }
        return fsync(opened.file) == 0
    }
    #endif
}
