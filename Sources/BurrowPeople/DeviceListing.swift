import BurrowCore
import Foundation

package struct ListedDevice: Hashable, Sendable, Codable {
    package let id: DeviceID
    package let verifyingKey: VerifyingKey

    package init(of person: PersonID, verifyingKey: VerifyingKey) {
        id = Self.id(of: person, verifyingKey)
        self.verifyingKey = verifyingKey
    }

    static func id(of person: PersonID, _ key: VerifyingKey) -> DeviceID {
        try! DeviceID(bytes: key.suite.digest(.deviceID, person.bytes, key.mlDSA, key.ed25519).bytes)
    }

    func belongs(to person: PersonID) -> Bool {
        id == Self.id(of: person, verifyingKey)
    }
}

package struct DeviceListing: Hashable, Sendable, Codable {
    package let person: PersonID
    package let chain: UInt64
    package let version: UInt64
    package let previous: Digest?
    package let issued: UInt64
    package let keeper: DeviceID
    package let devices: [ListedDevice]

    package init(person: PersonID, chain: UInt64, version: UInt64, previous: Digest?, issued: UInt64, keeper: DeviceID, devices: [ListedDevice]) {
        self.person = person
        self.chain = chain
        self.version = version
        self.previous = previous
        self.issued = issued
        self.keeper = keeper
        self.devices = devices
    }

    package func device(_ id: DeviceID) -> ListedDevice? {
        devices.first { $0.id == id }
    }

    var isWellFormed: Bool {
        (1...Limits.devices).contains(devices.count)
            && Set(devices.map(\.id)).count == devices.count
            && devices.allSatisfy { $0.belongs(to: person) }
            && device(keeper) != nil
            && version >= 1 && version < UInt64(Int64.max)
            && (version == 1) == (previous == nil)
            && issued >= chain && issued < UInt64(Int64.max)
    }
}

package struct SignedDeviceList: Hashable, Sendable, Codable {
    package static let maximumBytes = 64 * 1024

    package let body: Data
    package let root: VerifyingKey
    package let signature: Signature

    package init(body: Data, root: VerifyingKey, signature: Signature) {
        self.body = body
        self.root = root
        self.signature = signature
    }

    package init(_ listing: DeviceListing, signedBy root: RootKey) throws(BurrowError) {
        guard listing.person == root.person, listing.isWellFormed, let bytes = try? Wire.encode(listing) else { throw .invalid }
        self.init(body: bytes, root: root.verifyingKey, signature: root.signer.sign(bytes, for: .deviceList))
    }

    package var digest: Digest { signature.suite.digest(.deviceListID, body) }

    package var listing: DeviceListing? {
        try? Wire.decode(DeviceListing.self, from: body, limit: Self.maximumBytes)
    }

    package func verified() -> DeviceListing? {
        guard let listing,
              listing.person == root.person,
              listing.isWellFormed,
              root.isValidSignature(signature, for: body, purpose: .deviceList)
        else { return nil }
        return listing
    }

    package static func decode(_ bytes: Data) -> SignedDeviceList? {
        try? Wire.decode(SignedDeviceList.self, from: bytes, limit: maximumBytes)
    }
}
