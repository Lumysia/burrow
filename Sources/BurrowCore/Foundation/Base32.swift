import Foundation

package enum Base32 {
    private static let alphabet = Array("0123456789abcdefghjkmnpqrstvwxyz")
    private static let values: [Character: UInt8] = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($1, UInt8($0)) })

    package static func encode(_ data: Data) -> String {
        var text = ""
        var buffer: UInt32 = 0
        var bits = 0
        for byte in data {
            buffer = buffer << 8 | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                text.append(alphabet[Int(buffer >> UInt32(bits) & 31)])
            }
        }
        if bits > 0 {
            text.append(alphabet[Int(buffer << UInt32(5 - bits) & 31)])
        }
        return text
    }

    static func normalized(_ text: String) -> String {
        String(text.lowercased().map { character in
            switch character {
            case "o": "0"
            case "i", "l": "1"
            default: character
            }
        })
    }

    package static func decode(_ text: String) -> Data? {
        var data = Data()
        var buffer: UInt32 = 0
        var bits = 0
        for character in normalized(text) {
            guard let value = values[character] else { return nil }
            buffer = buffer << 5 | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                data.append(UInt8(buffer >> UInt32(bits) & 0xff))
            }
        }
        guard bits < 5, buffer & ((1 << UInt32(bits)) - 1) == 0 else { return nil }
        return data
    }
}
