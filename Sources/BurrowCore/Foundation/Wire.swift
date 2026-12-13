import Foundation
import SwiftCBOR

package enum WireError: Error, Sendable, Equatable {
    case tooLarge(limit: Int)
    case malformed
    case unencodable
}

package enum Wire {
    package static let maximumDepth = 64
    static var options: CBOROptions { CBOROptions(maximumDepth: maximumDepth, rejectDuplicateMapKeys: true) }

    package static func encode(_ value: some Encodable) throws(WireError) -> Data {
        do {
            return Data(try ItemEncoder.item(for: value).encode(options: options))
        } catch {
            throw .unencodable
        }
    }

    package static func identity(_ value: some Encodable) throws(WireError) -> Data {
        do {
            return Data(try ItemEncoder.item(for: value, forIdentity: true).encode(options: options))
        } catch {
            throw .unencodable
        }
    }

    package static func decode<Value: Decodable>(_ type: Value.Type, from data: Data, limit: Int) throws(WireError) -> Value {
        guard data.count <= limit else { throw .tooLarge(limit: limit) }
        do {
            let input = WholeInput(data)
            guard let item = try CBORDecoder(stream: input, options: options).decodeItem(), input.bytes.isEmpty,
                  item.encode(options: options).elementsEqual(data)
            else { throw WireError.malformed }
            return try ItemDecoder.value(type, from: item)
        } catch {
            throw .malformed
        }
    }
}

private final class WholeInput: CBORInputStream {
    var bytes: ArraySlice<UInt8>

    init(_ data: Data) {
        bytes = ArraySlice(data)
    }

    func popByte() throws -> UInt8 {
        guard let byte = bytes.popFirst() else { throw CBORError.unfinishedSequence }
        return byte
    }

    func popBytes(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count <= bytes.count else { throw CBORError.unfinishedSequence }
        defer { bytes = bytes.dropFirst(count) }
        return bytes.prefix(count)
    }
}

package enum Randomness {
    package static func bytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
