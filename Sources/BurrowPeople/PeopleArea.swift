import BurrowCore
import BurrowNetwork
import Foundation

package final class PeopleArea: Identity {
    package let me: PersonID
    package let thisDevice: DeviceID
    package let devices: DeviceList
    let people: People
    let network: any Network
    let address: @Sendable () async -> DeviceAddress?
    let introduce: @Sendable (PeerDevice, DeviceAddress) async -> Void

    package init(
        people: People, network: any Network,
        address: @escaping @Sendable () async -> DeviceAddress? = { nil },
        introduce: @escaping @Sendable (PeerDevice, DeviceAddress) async -> Void = { _, _ in }
    ) {
        me = people.me.person
        thisDevice = people.me.device
        devices = people.devices
        self.people = people
        self.network = network
        self.address = address
        self.introduce = introduce
    }

    package func owner(of device: DeviceID) async -> PersonID? {
        try? people.book.owner(of: device)
    }

    package func myProfile() async -> Profile {
        await people.myProfile()
    }

    package func updateProfile(_ profile: Profile) async throws(BurrowError) {
        try await people.setProfile(profile)
    }

    package func addDevice(scanned code: LinkCode) -> any Linking {
        ExistingDeviceLink(people: people, code: code, network: network, address: address, introduce: introduce)
    }

    package func approve(_ request: DeviceRequest) async throws(BurrowError) {
        try await people.approve(request)
    }

    package func deny(_ request: DeviceRequest) async {
        try? await people.deny(request)
    }

    package func removeDevice(_ device: DeviceID) async throws(BurrowError) {
        try await people.remove(device)
    }

    package func handOverKeeper(to device: DeviceID) async throws(BurrowError) {
        try await people.handOver(to: device)
    }

    package func takeOverKeeper(with phrase: RecoveryPhrase) async throws(BurrowError) {
        try await people.takeOver(with: phrase)
    }

    package func renameDevice(_ device: DeviceID, to name: String, color: String?) async throws(BurrowError) {
        try await people.rename(device, to: name, color: color)
    }

    package func replaceRootKey() async throws(BurrowError) -> RecoveryPhrase {
        try await people.replaceRoot()
    }

    package func recoveryPhrase() async throws(BurrowError) -> RecoveryPhrase {
        try await people.phrase()
    }

    package func unsavedRecoveryPhrase() async throws(BurrowError) -> RecoveryPhrase? {
        try await people.unsavedPhrase()
    }

    package func confirmRecoveryPhraseSaved() async throws(BurrowError) {
        try await people.confirmPhraseSaved()
    }

    package func safetyCode(with person: PersonID) async throws(BurrowError) -> SafetyCode {
        guard person != me else { throw .invalid }
        let transcript = Data([me, person].sorted().flatMap(\.bytes))
        return SafetyCode(words: Suite.one.comparisonWords(for: transcript, count: SafetyCode.wordCount), scannable: transcript)
    }

    package func confirmIdentity(of person: PersonID) async throws(BurrowError) {
        try await people.confirm(person)
    }

    package func forgetThisDevice() async throws(BurrowError) -> Bool {
        try await people.forgetThisDevice()
    }
}

extension SafetyCode {
    static let wordCount = 8
}
