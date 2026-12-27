import Foundation

package final class ReadableFile: Sendable {
    private let file: RawFile

    package init?(_ url: URL) {
        guard let file = RawFile(url, writing: false) else { return nil }
        self.file = file
    }

    deinit {
        file.close()
    }

    package func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> Int? {
        var done = 0
        while done < buffer.count {
            guard let step = file.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[done...]), at: offset + UInt64(done)) else { return nil }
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
        file.hasNoHole(below: size)
    }

    package func hasData(at offset: UInt64, size: Int) -> Bool {
        file.hasData(at: offset, size: size)
    }
}
