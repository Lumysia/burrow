import Foundation
import SwiftCBOR

public enum WireError: Error, Sendable, Equatable {
    case tooLarge(limit: Int)
    case malformed
}

package enum Wire {
    package static func encode(_ value: some Encodable) -> Data {
        do {
            return try CodableCBOREncoder().encode(value)
        } catch {
            preconditionFailure("Burrow's own types always encode: \(error)")
        }
    }

    package static func decode<Value: Decodable>(_ type: Value.Type, from data: Data, limit: Int) throws(WireError) -> Value {
        guard data.count <= limit else { throw .tooLarge(limit: limit) }
        do {
            let input = WholeInput(data)
            guard try CBORDecoder(stream: input).decodeItem() != nil, input.bytes.isEmpty else { throw WireError.malformed }
            return try CodableCBORDecoder().decode(type, from: data)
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
