import Crypto
import Foundation

package struct WebPush: Hashable, Sendable {
    static let recordBytes: UInt32 = 4096
    static let subject = "https://github.com/potoo-app/burrow"
    static let tokenLife: UInt64 = 12 * 60 * 60

    package let key: Data
    package let secret: Data
    package let signer: Data
    package let waiting: Data
    package let call: Data

    package init?(key: Data, secret: Data, signer: Data, waiting: Data, call: Data) {
        guard WebPushBell.canSeal(key: key, secret: secret, signer: signer, waiting: waiting, call: call) else { return nil }
        self.key = key
        self.secret = secret
        self.signer = signer
        self.waiting = waiting
        self.call = call
    }

    package func seal(_ notice: Data) -> Data? {
        try? seal(notice, from: P256.KeyAgreement.PrivateKey(), salt: Randomness.bytes(16))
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

    package func authorization(to url: URL, at now: UInt64) -> String? {
        guard let origin = Self.origin(of: url), let signing = try? P256.Signing.PrivateKey(rawRepresentation: signer),
              let claims = try? JSONEncoder().encode(Claims(aud: origin, exp: now / 1000 + Self.tokenLife, sub: Self.subject)).base64URL
        else { return nil }
        let header = Data(#"{"typ":"JWT","alg":"ES256"}"#.utf8).base64URL
        guard let signature = try? signing.signature(for: Data("\(header).\(claims)".utf8)) else { return nil }
        return "vapid t=\(header).\(claims).\(signature.rawRepresentation.base64URL), k=\(signing.publicKey.x963Representation.base64URL)"
    }

    private static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
        let name = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let port = url.port.flatMap { $0 == ["https": 443, "http": 80][scheme] ? nil : ":\($0)" } ?? ""
        return "\(scheme)://\(name)\(port)"
    }

    private struct Claims: Encodable {
        let aud: String
        let exp: UInt64
        let sub: String
    }
}

extension Data {
    package var base64URL: String {
        base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }
}

package extension WebPushBell {
    static let maximumNotice = 1024

    static func canSeal(key: Data, secret: Data, signer: Data, waiting: Data, call: Data) -> Bool {
        key.count == 65 && (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil
            && secret.count == 16
            && signer.count == 32 && (try? P256.Signing.PrivateKey(rawRepresentation: signer)) != nil
            && [waiting, call].allSatisfy { (1...maximumNotice).contains($0.count) }
    }
}
