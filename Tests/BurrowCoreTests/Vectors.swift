import Foundation
import Testing

struct Vector {
    let fields: [String: Any]

    func string(_ key: String) -> String { fields[key] as? String ?? "" }

    func hex(_ key: String) -> Data {
        let text = Array(string(key).utf8)
        return Data(stride(from: 0, to: text.count, by: 2).map { UInt8(String(decoding: text[$0..<$0 + 2], as: UTF8.self), radix: 16)! })
    }

    func list(_ key: String) -> [Vector] {
        (fields[key] as? [[String: Any]] ?? []).map(Vector.init)
    }
}

enum Vectors {
    static func url(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Vectors"))
    }

    static func object(_ name: String) throws -> Vector {
        Vector(fields: try JSONSerialization.jsonObject(with: Data(contentsOf: url(name))) as? [String: Any] ?? [:])
    }

    static func list(_ name: String) throws -> [Vector] {
        (try JSONSerialization.jsonObject(with: Data(contentsOf: url(name))) as? [[String: Any]] ?? []).map(Vector.init)
    }
}
