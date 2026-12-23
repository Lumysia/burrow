import Foundation

package struct ChunkInfo: Hashable, Sendable, Codable {
    package let hash: Data
    package let size: UInt32

    package init(hash: Data, size: UInt32) {
        self.hash = hash
        self.size = size
    }
}

package struct ChunkList: Hashable, Sendable, Codable {
    package let level: UInt8
    package let chunks: [ChunkInfo]

    package init(level: UInt8, chunks: [ChunkInfo]) {
        self.level = level
        self.chunks = chunks
    }

    package var bytes: UInt64 { chunks.reduce(0) { $0 + UInt64($1.size) } }
}

package enum Chunker {
    package static let minimum = 16 * 1024
    package static let average = 64 * 1024
    package static let maximum = 256 * 1024
    package static let maximumChunks = 1 << 20
    static let entryBytes = 50
    static let smallMask: UInt64 = ~0 << (64 - 17)
    static let largeMask: UInt64 = ~0 << (64 - 15)
    static let readSize = 4 * 1024 * 1024

    static let gear: [UInt64] = (0..<256).map { index in
        Suite.one.digest(.chunkGear, Data([UInt8(index)])).bytes.prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
    }

    package static func cut(_ bytes: UnsafeRawBufferPointer) -> Int {
        let count = bytes.count
        guard count > minimum else { return count }
        let end = min(count, maximum)
        let normal = min(average, end)
        var hash: UInt64 = 0
        var index = minimum
        while index < normal {
            hash = (hash << 1) &+ gear[Int(bytes[index])]
            index += 1
            if hash & smallMask == 0 { return index }
        }
        while index < end {
            hash = (hash << 1) &+ gear[Int(bytes[index])]
            index += 1
            if hash & largeMask == 0 { return index }
        }
        return end
    }

    package static func chunks(of data: Data) -> [ChunkInfo] {
        var result: [ChunkInfo] = []
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let length = cut(UnsafeRawBufferPointer(rebasing: buffer[offset...]))
                let slice = UnsafeRawBufferPointer(rebasing: buffer[offset..<offset + length])
                result.append(ChunkInfo(hash: Suite.one.contentDigest(slice), size: UInt32(length)))
                offset += length
            }
        }
        return result
    }

    package static func chunks(of url: URL) throws(BurrowError) -> [ChunkInfo] {
        guard let file = ReadableFile(url) else { throw .notFound }
        var result: [ChunkInfo] = []
        let capacity = readSize + maximum
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        var filled = 0
        var start = 0
        var position: UInt64 = 0
        var finished = false
        while true {
            if !finished, filled - start < maximum {
                if start > 0 {
                    memmove(buffer.baseAddress!, buffer.baseAddress! + start, filled - start)
                    filled -= start
                    start = 0
                }
                guard let count = file.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[filled..<capacity]), at: position) else { throw .notFound }
                position += UInt64(count)
                filled += count
                finished = count == 0
                continue
            }
            guard start < filled else { break }
            let rest = UnsafeRawBufferPointer(rebasing: buffer[start..<filled])
            let length = cut(rest)
            result.append(ChunkInfo(hash: Suite.one.contentDigest(UnsafeRawBufferPointer(rebasing: rest[..<length])), size: UInt32(length)))
            start += length
        }
        return result
    }

    package static func blocks(for chunks: [ChunkInfo]) -> (root: Data, blocks: [Data: Data]) {
        var blocks: [Data: Data] = [:]
        var list = ChunkList(level: 0, chunks: chunks)
        while true {
            let encoded = (try? Wire.encode(list)) ?? Data()
            if encoded.count <= maximum {
                let root = Suite.one.contentDigest(encoded)
                blocks[root] = encoded
                return (root, blocks)
            }
            var parts: [ChunkInfo] = []
            var offset = 0
            for info in Self.chunks(of: encoded) {
                blocks[info.hash] = encoded.subdata(in: offset..<offset + Int(info.size))
                offset += Int(info.size)
                parts.append(info)
            }
            list = ChunkList(level: list.level + 1, chunks: parts)
        }
    }

    package static func list(_ bytes: Data) -> ChunkList? {
        guard let list = try? Wire.decode(ChunkList.self, from: bytes, limit: listingLimit(for: .max), items: 8 + bytes.count / 8),
              list.chunks.allSatisfy({ $0.hash.count == 32 && (1...UInt32(maximum)).contains($0.size) })
        else { return nil }
        return list
    }

    package static func listingLimit(for size: UInt64) -> Int {
        32 + entryBytes * Int(min(UInt64(maximumChunks), size / UInt64(minimum) + 1))
    }
}
