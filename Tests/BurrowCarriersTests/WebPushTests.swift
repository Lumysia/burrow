@testable import BurrowCarriers
@testable import BurrowCore
import Crypto
import Foundation
import Testing

struct WebPushTests {
    private static let key = bytes("BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4")
    private static let secret = bytes("BTBZMqHH6r4Tts7J_aSIgg")

    @Test func theExampleOfRFC8291IsSealedToTheSameBytes() throws {
        let notice = Data("When I grow up, I want to be a watermelon".utf8)
        let push = try #require(WebPush(key: Self.key, secret: Self.secret, signer: P256.Signing.PrivateKey().rawRepresentation, waiting: notice, call: notice))
        let sender = try P256.KeyAgreement.PrivateKey(rawRepresentation: Self.bytes("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw"))
        let body = try push.seal(notice, from: sender, salt: Self.bytes("DGv6ra1nlYgDCS1FRnbzlw"))
        #expect(body.base64URL == "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN")
    }

    @Test(arguments: [
        ("https://Push.example:8443/a/b?c", "https://push.example:8443"), ("https://push.example:443/a", "https://push.example"),
        ("https://[2606:4700:4700::1111]/a", "https://[2606:4700:4700::1111]"), ("https://[2606:4700:4700::1111]:8443/a", "https://[2606:4700:4700::1111]:8443"),
        ("https://a%22b.example/a", "https://a%22b.example"),
    ])
    func thePushServiceCanCheckWhoSignedForItAndUntilWhen(_ address: String, _ origin: String) throws {
        struct Claims: Decodable, Equatable {
            let aud: String
            let exp: UInt64
            let sub: String
        }
        let signer = P256.Signing.PrivateKey()
        let push = try #require(WebPush(key: Self.key, secret: Self.secret, signer: signer.rawRepresentation, waiting: Data([1]), call: Data([1])))
        let url = try #require(URL(string: address))
        let header = try #require(push.authorization(to: url, at: 1_000_000))
        let token = try #require(header.wholeMatch(of: /vapid t=(.+), k=.+/)?.1).split(separator: ".").map(String.init)
        #expect(try JSONDecoder().decode(Claims.self, from: Self.bytes(token[1])) == Claims(aud: origin, exp: 1000 + 12 * 60 * 60, sub: WebPush.subject))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: Self.bytes(token[2]))
        #expect(signer.publicKey.isValidSignature(signature, for: Data("\(token[0]).\(token[1])".utf8)))
    }

    @Test(arguments: [
        (Data(count: 65), secret, 32, 1), (key, Data(count: 15), 32, 1), (key, secret, 31, 1), (key, secret, 32, 0), (key, secret, 32, WebPushBell.maximumNotice + 1),
    ])
    func aSubscriptionThatCouldNeverRingIsRefused(_ key: Data, _ secret: Data, _ signer: Int, _ notice: Int) throws {
        let url = try #require(URL(string: "https://push.example/a"))
        let bell = WebPushBell(url: url, key: key, secret: secret, signer: Data(repeating: 1, count: signer), waiting: Data(count: notice), call: Data([1]))
        #expect(throws: BurrowError.invalid) { try PushTarget(.webPush(bell)) }
    }

    private static func bytes(_ text: String) -> Data {
        let plain = text.replacing("-", with: "+").replacing("_", with: "/")
        return Data(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))!
    }
}
