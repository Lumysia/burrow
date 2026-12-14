import BurrowCore
import BurrowNetwork
import BurrowPeople
import Foundation
import Synchronization

struct DeviceSetup: Setup {
    let place: Place

    func create(_ profile: Profile, deviceName: String) async throws(BurrowError) -> NewIdentity {
        let created = try LocalPerson.create(at: place.now())
        guard let root = created.person.root else { throw .invalid }
        let burrow = try await place.start(created.person, list: created.list, deviceName: deviceName)
        try await burrow.identity.updateProfile(profile)
        return NewIdentity(burrow: burrow, recoveryPhrase: root.phrase)
    }

    func link(deviceName: String) -> any Linking {
        JoiningLink(place: place, deviceName: deviceName)
    }

    func recover(_ phrase: RecoveryPhrase, deviceName: String) async throws(BurrowError) -> Burrow {
        let recovered = try LocalPerson.recover(RootKey(phrase), at: place.now())
        return try await place.start(recovered.person, list: recovered.list, deviceName: deviceName)
    }
}

extension Place {
    func start(_ person: LocalPerson, list: SignedDeviceList, deviceName: String) async throws(BurrowError) -> Burrow {
        try person.save(list, in: store, secrets: secrets)
        let burrow = try await Node.open(person, at: self)
        try await burrow.identity.renameDevice(person.peer.device, to: deviceName, color: nil)
        return burrow
    }
}

final class JoiningLink: Linking {
    let steps: AsyncThrowingStream<LinkingStep, any Error>
    private let current = Mutex<(link: NewDeviceLink, network: IrohNetwork)?>(nil)
    private let work = Mutex<Task<Void, Never>?>(nil)

    init(place: Place, deviceName: String) {
        let (steps, output) = AsyncThrowingStream<LinkingStep, any Error>.makeStream()
        self.steps = steps
        work.withLock { work in
            work = Task {
                do {
                    output.yield(.ready(try await self.join(place: place, deviceName: deviceName, output: output)))
                    output.finish()
                } catch {
                    output.finish(throwing: error)
                }
            }
        }
    }

    private func join(place: Place, deviceName: String, output: AsyncThrowingStream<LinkingStep, any Error>.Continuation) async throws(BurrowError) -> Burrow {
        let choice = try place.book.choice()
        let signer = SigningKey.generate()
        let waiting = LocalDevice(peer: PeerDevice(person: .random(), device: .random()), signer: signer)
        let network: IrohNetwork
        do { network = try await IrohNetwork.start(device: waiting, directory: LinkDirectory(), addresses: NoAddresses(), settings: choice.endpoint) } catch { throw .unreachable }
        var address = network.address
        if address.relays.isEmpty { address = await network.addressChanged(from: address, within: .seconds(10)) }
        let link = NewDeviceLink(named: deviceName, signer: signer, network: network, at: waiting.peer, address: address)
        current.withLock { $0 = (link, network) }
        let finished: Bool
        do {
            for try await step in link.steps { output.yield(step) }
            finished = true
        } catch {
            finished = false
        }
        await network.close()
        guard finished, let joined = link.joined else { throw .closed }
        return try await place.start(joined.person, list: joined.list, deviceName: deviceName)
    }

    func confirm(wordsMatch: Bool) async {
        await current.withLock { $0?.link }?.confirm(wordsMatch: wordsMatch)
    }

    func approve(with phrase: RecoveryPhrase) async throws(BurrowError) {
        throw .notAllowed
    }

    func cancel() async {
        let running = current.withLock { $0 }
        await running?.link.cancel()
        await running?.network.close()
        work.withLock { $0?.cancel() }
    }
}

struct NoAddresses: AddressBook {
    func address(of peer: PeerDevice) async -> DeviceAddress? { nil }
}
