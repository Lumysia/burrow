import BurrowCore
import Foundation

extension RootKey {
    package func startChain(with keeper: ListedDevice, and others: [ListedDevice] = [], at now: UInt64) throws(BurrowError) -> SignedDeviceList {
        try SignedDeviceList(
            DeviceListing(person: person, chain: now, version: 1, previous: nil, issued: now, keeper: keeper.id, devices: [keeper] + others),
            signedBy: self
        )
    }

    package func list(after current: SignedDeviceList, keeper: DeviceID, devices: [ListedDevice], at now: UInt64) throws(BurrowError) -> SignedDeviceList {
        guard let last = current.verified(), last.person == person else { throw .invalid }
        return try SignedDeviceList(
            DeviceListing(person: person, chain: last.chain, version: last.version + 1, previous: current.digest, issued: max(now, last.issued), keeper: keeper, devices: devices),
            signedBy: self
        )
    }
}
