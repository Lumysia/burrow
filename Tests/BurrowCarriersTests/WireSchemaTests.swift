@testable import BurrowCarriers
import BurrowCore
import Foundation
import Testing

struct CarriersWireSchemaTests {
    static var types: [String: any Codable.Type] { [
        "keep-frame": KeepFrame.self,
        "mail-address": MailAddress.self,
        "push-target": PushTarget.self,
        "push-targets": [PushTarget].self,
        "note": Note.self,
        "note-sheet": NoteSheet.self,
    ] }

    @Test func everyCarrierRuleHasAFixtureThatTheCodeReadsBackExactly() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Vectors/wire")
        let fixtures = try FileManager.default.contentsOfDirectory(atPath: folder.path).map { String($0.dropLast(".cbor".count)) }
        #expect(Set(fixtures) == Set(Self.types.keys))
        for (rule, type) in Self.types {
            let bytes = try Data(contentsOf: folder.appending(path: "\(rule).cbor"))
            #expect(try Wire.encode(Wire.decode(type, from: bytes, limit: 1 << 16)) == bytes, "\(rule)")
        }
    }
}
