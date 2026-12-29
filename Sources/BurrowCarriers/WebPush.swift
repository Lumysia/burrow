import BurrowCore
import Crypto
import Foundation

package struct WebPush: Hashable, Sendable {
    static let maximumNotice = 1024
    static let recordBytes: UInt32 = 4096
    static let subject = "https://github.com/potoo-app/burrow"
    static let tokenLife: UInt64 = 12 * 60 * 60

    let key: Data
    let secret: Data
    let signer: Data
    let waiting: Data
    let call: Data

    init?(key: Data, secret: Data, signer: Data, waiting: Data, call: Data) {
        guard key.count == 65, (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil,
              secret.count == 16,
              signer.count == 32, (try? P256.Signing.PrivateKey(rawRepresentation: signer)) != nil,
              [waiting, call].allSatisfy({ (1...Self.maximumNotice).contains($0.count) })
        else { return nil }
        self.key = key
        self.secret = secret
        self.signer = signer
        self.waiting = waiting
        self.call = call
    }

    static func life(of reason: RingReason) -> Int {
        reason == .call ? 60 : 24 * 60 * 60
    }

    func sealed(for reason: RingReason) -> Data? {
        try? seal(reason == .call ? call : waiting, from: P256.KeyAgreement.PrivateKey(), salt: Randomness.bytes(16))
    }

    func seal(_ notice: Data, from sender: P256.KeyAgreement.PrivateKey, salt: Data) throws -> Data {
        let receiver = try P256.KeyAgreement.PublicKey(x963Representation: key)
        let own = sender.publicKey.x963Representation
        let shared = try sender.sharedSecretFromKeyAgreement(with: receiver)
        let input = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: secret, sharedInfo: Data("WebPush: info\0".utf8) + key + own, outputByteCount: 32)
        let content = HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: salt, info: Data("Content-Encoding: aes128gcm\0".utf8), outputByteCount: 16)
        let nonce = HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: salt, info: Data("Content-Encoding: nonce\0".utf8), outputByteCount: 12)
        let box = try AES.GCM.seal(notice + [2], using: content, nonce: AES.GCM.Nonce(data: nonce.withUnsafeBytes { Data($0) }))
        let size = withUnsafeBytes(of: Self.recordBytes.bigEndian) { Data($0) }
        return salt + size + [UInt8(own.count)] + own + box.ciphertext + box.tag
    }

    func authorization(to url: URL, at now: UInt64) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(),
              let signing = try? P256.Signing.PrivateKey(rawRepresentation: signer)
        else { return nil }
        let origin = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
        let header = Data(#"{"typ":"JWT","alg":"ES256"}"#.utf8).base64URL
        let claims = Data(#"{"aud":"\#(origin)","exp":\#(now / 1000 + Self.tokenLife),"sub":"\#(Self.subject)"}"#.utf8).base64URL
        guard let signature = try? signing.signature(for: Data("\(header).\(claims)".utf8)) else { return nil }
        return "vapid t=\(header).\(claims).\(signature.rawRepresentation.base64URL), k=\(signing.publicKey.x963Representation.base64URL)"
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }
}
