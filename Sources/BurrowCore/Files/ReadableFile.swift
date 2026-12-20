import Foundation

#if os(Linux)
private let seekData: Int32 = 3
private let seekHole: Int32 = 4
#else
private let seekData = SEEK_DATA
private let seekHole = SEEK_HOLE
#endif

package final class ReadableFile: Sendable {
    private let descriptor: Int32

    package init?(_ url: URL) {
        descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
    }

    deinit {
        close(descriptor)
    }

    package func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> Int? {
        guard let base = buffer.baseAddress else { return 0 }
        var done = 0
        while done < buffer.count {
            let step = pread(descriptor, base + done, buffer.count - done, off_t(offset) + off_t(done))
            if step < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if step == 0 { break }
            done += step
        }
        return done
    }

    package func read(at offset: UInt64, upTo size: Int) -> Data? {
        var data = Data(count: size)
        guard let count = data.withUnsafeMutableBytes({ read(into: $0, at: offset) }) else { return nil }
        return count == size ? data : Data(data.prefix(count))
    }

    package func read(at offset: UInt64, size: Int) -> Data? {
        guard let data = read(at: offset, upTo: size), data.count == size else { return nil }
        return data
    }

    package func hasNoHole(below size: UInt64) -> Bool {
        let hole = lseek(descriptor, 0, seekHole)
        return hole < 0 || UInt64(hole) >= size
    }

    package func hasData(at offset: UInt64, size: Int) -> Bool {
        let next = lseek(descriptor, off_t(offset), seekData)
        guard next >= 0 else { return errno != ENXIO }
        return UInt64(next) < offset + UInt64(size)
    }
}
