import Foundation
import SwiftCBOR

package enum WireError: Error, Sendable, Equatable {
    case tooLarge(limit: Int)
    case malformed
    case unencodable
}

package enum Wire {
    package static let maximumDepth = 64
    package static let maximumItems = 1 << 18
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

    package static func decode<Value: Decodable>(_ type: Value.Type, from data: Data, limit: Int, items: Int = maximumItems) throws(WireError) -> Value {
        guard data.count <= limit else { throw .tooLarge(limit: limit) }
        do {
            let item = try CBORReader.item(from: data, items: items)
            guard Self.same(item.encode(options: options), data) else { throw WireError.malformed }
            return try ItemDecoder.value(type, from: item)
        } catch {
            throw .malformed
        }
    }

    private static func same(_ encoded: [UInt8], _ data: Data) -> Bool {
        encoded.count == data.count && encoded.withUnsafeBytes { left in
            data.withUnsafeBytes { right in left.count == 0 || memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0 }
        }
    }
}

package enum Randomness {
    package static func bytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
