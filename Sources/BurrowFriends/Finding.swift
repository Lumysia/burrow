import BurrowCore
import BurrowNetwork
import Foundation

package protocol FindingBoards: Sendable {
    func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError)
    func get(_ slot: BoardSlot) async -> [BoardRecord]
}

extension Boards: FindingBoards {}

package protocol AddressSource: Sendable {
    var address: DeviceAddress { get }
    func addressChanged(from known: DeviceAddress, within limit: Duration) async -> DeviceAddress
}

extension IrohNetwork: AddressSource {}

package struct AddressCard: Hashable, Sendable, Codable {
    package let device: PeerDevice
    package let address: DeviceAddress
    package let salt: Data?

    package init(device: PeerDevice, address: DeviceAddress, salt: Data? = nil) {
        self.device = device
        self.address = address
        self.salt = salt
    }
}

package struct BoardPointer: Hashable, Sendable, Codable {
    package let locator: Data
    package let sequence: Int64
    package let value: Data

    package init(locator: Data, sequence: Int64, value: Data) {
        self.locator = locator
        self.sequence = sequence
        self.value = value
    }
}

package struct FindingSlot: Hashable, Sendable {
    package let secret: Data
    package var isFinding = false

    static let dayMilliseconds: UInt64 = 86_400_000
    static let plainBytes = Boards.valueLimit - 28
    static let lengthBytes = 2
    package static let capacity = plainBytes - lengthBytes

    package static func day(at now: UInt64) -> UInt64 { now / dayMilliseconds }

    package static func finding(_ secret: Data, device: DeviceID, day: UInt64) -> FindingSlot {
        FindingSlot(secret: Suite.one.derive(.findingSlot, from: secret, device.bytes, Self.bytes(day)), isFinding: true)
    }

    package static func reply(_ secret: Data, device: DeviceID, day: UInt64) -> FindingSlot {
        FindingSlot(secret: Suite.one.derive(.replySlot, from: secret, device.bytes, Self.bytes(day)))
    }

    package static func door(_ ticket: Ticket, day: UInt64) -> FindingSlot {
        FindingSlot(secret: Suite.one.derive(.doorSlot, from: ticket.secret, ticket.id, Self.bytes(day)))
    }

    package static func code(_ code: FriendCode, day: UInt64) -> FindingSlot {
        FindingSlot(secret: Suite.one.derive(.codeSlot, from: Data(code.text.utf8), Self.bytes(day)))
    }

    package static func group(_ secret: Data, device: DeviceID, day: UInt64) -> FindingSlot {
        FindingSlot(secret: Suite.one.derive(.groupSlot, from: secret, device.bytes, Self.bytes(day)))
    }

    package static func note(_ key: Data, day: UInt64) -> FindingSlot {
        FindingSlot(secret: Suite.one.derive(.noteSlot, from: key, Self.bytes(day)))
    }

    package static func recovery(_ secret: Data, day: UInt64) -> FindingSlot {
        FindingSlot(secret: Suite.one.derive(.recoverySlot, from: secret, Self.bytes(day)))
    }

    package var board: BoardSlot { BoardSlot(secret: secret) }

    package var locator: Data { Suite.one.digest(.boardLocator, secret).bytes }

    private var key: EnvelopeKey { try! EnvelopeKey(seed: Suite.one.derive(.boardRecord, from: secret)) }

    package func seal(_ card: AddressCard) -> Data? {
        var card = card
        while true {
            guard let bytes = try? Wire.encode(card) else { return nil }
            if let sealed = seal(bytes) { return sealed }
            guard !card.address.direct.isEmpty || card.address.relays.count > 1 else { return nil }
            let address = card.address.direct.isEmpty
                ? DeviceAddress(endpoint: card.address.endpoint, relays: Array(card.address.relays.dropLast()), direct: [])
                : DeviceAddress(endpoint: card.address.endpoint, relays: card.address.relays, direct: Array(card.address.direct.dropLast()))
            card = AddressCard(device: card.device, address: address, salt: card.salt)
        }
    }

    package func open(_ value: Data) -> AddressCard? {
        opened(value).flatMap { try? Wire.decode(AddressCard.self, from: $0, limit: Self.plainBytes) }
    }

    package func seal(_ bytes: Data) -> Data? {
        guard bytes.count <= Self.capacity else { return nil }
        var plain = withUnsafeBytes(of: UInt16(bytes.count).bigEndian) { Data($0) } + bytes
        plain.append(Data(count: Self.plainBytes - plain.count))
        return key.seal(plain, authenticating: locator)
    }

    package func opened(_ value: Data) -> Data? {
        guard let plain = try? key.open(value, authenticating: locator), plain.count == Self.plainBytes else { return nil }
        let length = Int(plain[plain.startIndex]) << 8 | Int(plain[plain.startIndex + 1])
        guard length <= plain.count - Self.lengthBytes else { return nil }
        return plain.dropFirst(Self.lengthBytes).prefix(length)
    }

    private static func bytes(_ day: UInt64) -> Data {
        withUnsafeBytes(of: day.bigEndian) { Data($0) }
    }
}
