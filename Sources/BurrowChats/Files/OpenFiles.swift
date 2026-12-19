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
