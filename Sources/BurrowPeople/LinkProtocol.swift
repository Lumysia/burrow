import BurrowCore
import BurrowNetwork
import Foundation

package struct LinkOffer: Hashable, Sendable, Codable {
    package let peer: PeerDevice
    package let key: Digest
    package let secret: Data
    package let address: DeviceAddress?

    static let secretBytes = 16
    static let numberBytes = 32
    package static let channel: ChannelName = "burrow.link"

    package init(peer: PeerDevice, key: Digest, secret: Data, address: DeviceAddress? = nil) {
        self.peer = peer
        self.key = key
        self.secret = secret
        self.address = address
    }

    package var code: LinkCode {
        let bytes = (try? Wire.encode(self)) ?? Data()
        return LinkCode(bytes: bytes, shortCode: Suite.one.comparisonWords(for: key.suite.digest(.linkCode, secret).bytes, count: 3).joined(separator: " "))
    }

    package static func read(_ code: LinkCode) -> LinkOffer? {
        guard let offer = try? Wire.decode(LinkOffer.self, from: code.bytes, limit: 1024), offer.secret.count == secretBytes else { return nil }
        return offer
    }

    func proof(for list: SignedDeviceList) -> Digest {
        key.suite.digest(.linkCode, Data("proof".utf8), secret, list.digest.bytes)
    }

    func commitment(to number: Data) -> Digest {
        key.suite.digest(.linkCode, Data("commitment".utf8), secret, number)
    }

    func words(for list: SignedDeviceList, scanning: Data, shown: Data) -> [String] {
        let transcript = key.suite.digest(.linkCode, Data("words".utf8), (try? Wire.encode(self)) ?? Data(), list.digest.bytes, scanning, shown)
        return Suite.one.comparisonWords(for: transcript.bytes, count: 4)
    }
}

package enum LinkFrame: Hashable, Sendable, Codable {
    case hello(proof: Digest, commitment: Digest, list: SignedDeviceList, address: DeviceAddress?)
    case answer(Data)
    case reveal(Data)
    case join(name: String, key: VerifyingKey)
    case waiting(keeper: String)
    case done(list: SignedDeviceList)
    case refused

    static let answerLimit: Duration = .seconds(20)
    static let maximumBytes = SignedDeviceList.maximumBytes + 1024

    func encoded() throws(ChannelError) -> Data {
        guard let bytes = try? Wire.encode(self) else { throw .closed }
        return bytes
    }

    static func next(from frames: inout AsyncStream<LinkFrame>.Iterator) async throws(BurrowError) -> LinkFrame {
        guard let frame = await frames.next() else { throw .closed }
        return frame
    }

    static func next(from messages: inout AsyncThrowingStream<Data, any Error>.Iterator) async throws(BurrowError) -> LinkFrame {
        guard let bytes = try? await messages.next(), let frame = try? Wire.decode(LinkFrame.self, from: bytes, limit: maximumBytes) else { throw .closed }
        return frame
    }
}
