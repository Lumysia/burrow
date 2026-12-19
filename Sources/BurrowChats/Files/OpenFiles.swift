import BurrowCore
import Foundation

package protocol PartialWriting: Sendable {
    func place(_ data: Data, at offsets: [UInt64]) throws(BurrowError)
}

/// The partial file of one download, open for writing until the download ends, so each chunk is
/// one positioned write.
package final class PartialFile: PartialWriting {
    private let descriptor: Int32

    package init(_ url: URL) throws(BurrowError) {
        descriptor = open(url.path, O_WRONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw .storageFull }
    }

    deinit {
        close(descriptor)
    }

    package func place(_ data: Data, at offsets: [UInt64]) throws(BurrowError) {
        for offset in offsets {
            let written = data.withUnsafeBytes { buffer in pwrite(descriptor, buffer.baseAddress, buffer.count, off_t(offset)) }
            guard written == data.count else { throw .storageFull }
        }
    }
}

/// A file a channel serves chunks from, open while one want is answered, so each chunk is one
/// positioned read.
final class ServedFile: Sendable {
    private let descriptor: Int32

    init?(_ url: URL) {
        descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
    }

    deinit {
        close(descriptor)
    }

    func read(at offset: UInt64, size: Int) -> Data? {
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { buffer in pread(descriptor, buffer.baseAddress, size, off_t(offset)) }
        return count == size ? data : nil
    }
}
