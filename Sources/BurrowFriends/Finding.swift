import BurrowCore
import BurrowNetwork
import Foundation

package protocol FindingBoards: Sendable {
    func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError)
    func get(_ slot: BoardSlot) async -> [BoardRecord]
    func answers(_ slot: BoardSlot) -> AsyncStream<[BoardRecord]>
}

extension Boards: FindingBoards {}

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
    static let plainBytes = Boards.valueLimit - EnvelopeKey.overhead
    package static let capacity = plainBytes - EnvelopeKey.lengthBytes

    package static func day(at now: UInt64) -> UInt64 { now / dayMilliseconds }

    package static func finding(_ secret: Data, device: DeviceID, day: UInt64) -> FindingSlot {
        FindingSlot(secret: Suite.one.derive(.findingSlot, from: secret, device.bytes, Self.bytes(day)), isFinding: true)
    }

    package static func reply(_ secret: Data, device: DeviceID, day: UInt64) -> FindingSlot {
        FindingSlot(secret: Suite.one.derive(.replySlot, from: secret, device.bytes, Self.bytes(day)))
    }

    package static let places = 0..<4

    package static func place(of device: DeviceID, among devices: [DeviceID]) -> Int {
        (devices.sorted().firstIndex(of: device) ?? 0) % places.count
    }

    package static func door(_ ticket: Ticket, day: UInt64, place: Int) -> FindingSlot {
        FindingSlot(secret: Suite.one.derive(.doorSlot, from: ticket.secret, ticket.id, Self.bytes(day), Data([UInt8(place)])))
    }

    package static func doors(_ ticket: Ticket, day: UInt64) -> [FindingSlot] {
        places.map { door(ticket, day: day, place: $0) }
    }

    package static func code(_ code: FriendCode, day: UInt64, place: Int) -> FindingSlot {
        FindingSlot(secret: Suite.one.derive(.codeSlot, from: Data(code.text.utf8), Self.bytes(day), Data([UInt8(place)])))
    }

    package static func codes(_ code: FriendCode, day: UInt64) -> [FindingSlot] {
        places.map { Self.code(code, day: day, place: $0) }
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
        key.seal(bytes, paddedTo: Self.plainBytes, authenticating: locator)
    }

    package func opened(_ value: Data) -> Data? {
        key.open(value, paddedTo: Self.plainBytes, authenticating: locator)
    }

    private static func bytes(_ day: UInt64) -> Data {
        withUnsafeBytes(of: day.bigEndian) { Data($0) }
    }
}
