import BurrowCore
import Foundation

package struct RootChange: Hashable, Sendable, Codable {
    package let from: VerifyingKey
    package let to: VerifyingKey
    package let issued: UInt64

    package var old: PersonID { from.person }
    package var new: PersonID { to.person }
}

package struct SignedRootChange: Hashable, Sendable, Codable {
    package let body: Data
    package let byOld: Signature
    package let byNew: Signature
    package let list: SignedDeviceList

    package static let maximumBytes = SignedDeviceList.maximumBytes + 16 * 1024

    package init(from old: RootKey, to new: RootKey, list: SignedDeviceList, at now: UInt64) throws(BurrowError) {
        guard list.verified()?.person == new.person, let bytes = try? Wire.encode(RootChange(from: old.verifyingKey, to: new.verifyingKey, issued: now)) else { throw .invalid }
        body = bytes
        byOld = old.signer.sign(bytes, for: .rootChange)
        byNew = new.signer.sign(bytes, for: .rootChange)
        self.list = list
    }

    package func verified() -> RootChange? {
        guard let change = try? Wire.decode(RootChange.self, from: body, limit: 8192),
              change.old != change.new,
              change.from.isValidSignature(byOld, for: body, purpose: .rootChange),
              change.to.isValidSignature(byNew, for: body, purpose: .rootChange),
              list.verified()?.person == change.new
        else { return nil }
        return change
    }
}
