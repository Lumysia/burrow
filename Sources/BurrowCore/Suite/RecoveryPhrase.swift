import Crypto
import Foundation

public struct RecoveryPhrase: Hashable, Sendable, CustomStringConvertible {
    package static let rootByteCount = 32
    static let wordCount = 24
    static let bitsPerWord = 11

    public let words: [String]

    package init(root: Data) {
        precondition(root.count == Self.rootByteCount)
        let checksum = Data(SHA256.hash(data: root)).prefix(1)
        words = Bits(root + checksum).chunks(of: Self.bitsPerWord, count: Self.wordCount).map { RecoveryWords.english[$0] }
    }

    public init?(_ text: String) {
        let words = text.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard words.count == Self.wordCount else { return nil }
        let indices = words.compactMap { RecoveryWords.index[$0] }
        guard indices.count == words.count else { return nil }
        let bytes = Bits.joining(indices, bitsEach: Self.bitsPerWord)
        let root = bytes.prefix(Self.rootByteCount)
        guard Data(SHA256.hash(data: root)).prefix(1) == bytes.suffix(1) else { return nil }
        self.words = words
    }

    package var root: Data {
        Bits.joining(words.map { RecoveryWords.index[$0]! }, bitsEach: Self.bitsPerWord).prefix(Self.rootByteCount)
    }

    public var person: PersonID { try! SigningKey(seed: root).verifyingKey.person }

    public var text: String { words.joined(separator: " ") }

    public var description: String { "RecoveryPhrase(\(words.count) words)" }
}

extension Suite {
    package func comparisonWords(for transcript: Data, count: Int) -> [String] {
        Bits(digest(.comparisonWords, transcript).bytes).chunks(of: RecoveryPhrase.bitsPerWord, count: count).map { RecoveryWords.english[$0] }
    }
}

extension RecoveryWords {
    static let index: [String: Int] = Dictionary(uniqueKeysWithValues: english.enumerated().map { ($1, $0) })
}

struct Bits {
    let data: Data

    init(_ data: Data) {
        self.data = data
    }

    func chunks(of width: Int, count: Int) -> [Int] {
        precondition(width * count <= data.count * 8)
        return (0..<count).map { chunk in
            (0..<width).reduce(0) { value, offset in
                let bit = chunk * width + offset
                let byte = data[data.startIndex + bit / 8]
                return value << 1 | Int(byte >> (7 - UInt8(bit % 8)) & 1)
            }
        }
    }

    static func joining(_ values: [Int], bitsEach width: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: (values.count * width + 7) / 8)
        for (index, value) in values.enumerated() {
            for offset in 0..<width where value >> (width - 1 - offset) & 1 == 1 {
                let bit = index * width + offset
                bytes[bit / 8] |= 1 << (7 - UInt8(bit % 8))
            }
        }
        return Data(bytes)
    }
}
