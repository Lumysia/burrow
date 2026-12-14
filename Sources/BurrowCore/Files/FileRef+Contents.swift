import Foundation

extension FileRef {
    public init(of contents: Data) {
        let chunks = Chunker.chunks(of: contents)
        let root = Chunker.blocks(for: chunks).root
        self.init(id: try! FileID(bytes: root), size: chunks.reduce(0) { $0 + UInt64($1.size) })
    }
}
