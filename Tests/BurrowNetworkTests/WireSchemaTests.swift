import BurrowCore
import BurrowNetwork
import Foundation
import Testing

struct NetworkWireSchemaTests {
    static var types: [String: any Codable.Type] { [
        "peer-device": PeerDevice.self,
        "hello": Hello.self,
        "transcript": Transcript.self,
        "ready": Ready.self,
        "channel-header": ChannelHeader.self,
    ] }

    @Test func everyNetworkRuleHasAFixtureThatTheCodeReadsBackExactly() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Vectors/wire")
        let fixtures = try FileManager.default.contentsOfDirectory(atPath: folder.path).map { String($0.dropLast(".cbor".count)) }
        #expect(Set(fixtures) == Set(Self.types.keys))
        for (rule, type) in Self.types {
            let bytes = try Data(contentsOf: folder.appending(path: "\(rule).cbor"))
            #expect(try Wire.encode(Wire.decode(type, from: bytes, limit: 1 << 16)) == bytes, "\(rule)")
        }
    }
}
