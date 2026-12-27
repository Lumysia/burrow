import BurrowCore
import Foundation

package protocol PartialWriting: Sendable {
    func place(_ data: Data, at offsets: [UInt64]) throws(BurrowError)
}

package final class PartialFile: PartialWriting {
    private let file: RawFile

    package init(_ url: URL) throws(BurrowError) {
        guard let file = RawFile(url, writing: true) else { throw .storageFull }
        self.file = file
    }

    deinit {
        file.close()
    }

    package func place(_ data: Data, at offsets: [UInt64]) throws(BurrowError) {
        for offset in offsets {
            let written = data.withUnsafeBytes { file.write($0, at: offset) }
            guard written == data.count else { throw .storageFull }
        }
    }
}
