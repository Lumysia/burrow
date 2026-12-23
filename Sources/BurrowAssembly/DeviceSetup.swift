import BurrowCore
import BurrowNetwork
import BurrowPeople
import Foundation
import GRDB
import Synchronization

struct DeviceSetup: Setup {
    let configuration: BurrowConfiguration
    let defaults: ServerDefaults

    func create(_ profile: Profile, deviceName: String) async throws(BurrowError) -> NewIdentity {
        let root = RootKey.generate()
        let burrow = try await start(root, deviceName: deviceName) { burrow, place throws(BurrowError) in
            try await burrow.identity.updateProfile(profile)
            try place.expectPhraseSaved(of: root.person)
        }
        return NewIdentity(burrow: burrow, recoveryPhrase: root.phrase)
    }

    func link(deviceName: String) -> any Linking {
        JoiningLink(configuration: configuration, defaults: defaults, deviceName: deviceName)
    }

    func recover(_ phrase: RecoveryPhrase, deviceName: String) async throws(BurrowError) -> Burrow {
        try await start(RootKey(phrase), deviceName: deviceName)
    }

    private func start(_ root: RootKey, deviceName: String, finishing: (Burrow, Place) async throws(BurrowError) -> Void = { _, _ in }) async throws(BurrowError) -> Burrow {
        let place = try Place.forSetup(configuration, defaults: defaults)
        let burrow: Burrow
        do {
            let (person, list) = try LocalPerson.recover(root, at: place.now())
            try place.setUnfinished(true)
            burrow = try await place.start(person, list: list, deviceName: deviceName)
        } catch {
            place.store.close()
            throw error
        }
        do {
            try await finishing(burrow, place)
            try place.setUnfinished(false)
        } catch {
            await burrow.close()
            throw error
        }
        return burrow
    }
}

extension Place {
    static let setupSchema = Schema(owner: "assembly setup", statements: ["CREATE TABLE assembly_setup (unfinished INTEGER NOT NULL)"])

    func person() throws(BurrowError) -> LocalPerson? {
        guard try !isUnfinished() else { return nil }
        return try LocalPerson.load(from: store, secrets: secrets)
    }

    func isUnfinished() throws(BurrowError) -> Bool {
        do { return try store.read { db in try Bool.fetchOne(db, sql: "SELECT unfinished FROM assembly_setup") } ?? false } catch { throw .store(.unreadable(String(describing: error))) }
    }

    func setUnfinished(_ unfinished: Bool) throws(BurrowError) {
        do {
            try store.write { db in
                try db.execute(sql: "DELETE FROM assembly_setup")
                try db.execute(sql: "INSERT INTO assembly_setup (unfinished) VALUES (?)", arguments: [unfinished])
            }
        } catch {
            throw .store(.unreadable(String(describing: error)))
        }
    }

    func expectPhraseSaved(of person: PersonID) throws(BurrowError) {
        do { try store.write { db in try UnsavedPhrase.expect(of: person, db) } } catch { throw .store(.unreadable(String(describing: error))) }
    }

    func start(_ person: LocalPerson, list: SignedDeviceList, deviceName: String, knowing known: [PeerDevice: DeviceAddress] = [:]) async throws(BurrowError) -> Burrow {
        try person.save(list, in: store, secrets: secrets)
        let burrow = try await Node.open(person, at: self, knowing: known)
        do {
            try await burrow.identity.renameDevice(person.peer.device, to: deviceName, color: nil)
        } catch {
            await burrow.close()
            throw error
        }
        return burrow
    }
}

final class JoiningLink: Linking {
    let steps: AsyncThrowingStream<LinkingStep, any Error>
    private let current = Mutex<(link: NewDeviceLink, network: IrohNetwork)?>(nil)
    private let work = Mutex<Task<Void, Never>?>(nil)

    init(configuration: BurrowConfiguration, defaults: ServerDefaults, deviceName: String) {
        let (steps, output) = AsyncThrowingStream<LinkingStep, any Error>.makeStream()
        self.steps = steps
        work.withLock { work in
            work = Task {
                do {
                    let place = try Place.forSetup(configuration, defaults: defaults)
                    let burrow: Burrow
                    do {
                        burrow = try await self.join(place: place, deviceName: deviceName, output: output)
                    } catch {
                        place.store.close()
                        throw error
                    }
                    output.yield(.catchingUp)
                    _ = await burrow.settled(within: Self.firstSync)
                    guard !Task.isCancelled else {
                        await burrow.close()
                        throw BurrowError.closed
                    }
                    output.yield(.ready(burrow))
                    output.finish()
                } catch {
                    output.finish(throwing: error)
                }
            }
        }
    }

    static let firstSync: Duration = .seconds(30)

    private func join(place: Place, deviceName: String, output: AsyncThrowingStream<LinkingStep, any Error>.Continuation) async throws(BurrowError) -> Burrow {
        let choice = try await place.book.choice()
        let signer = SigningKey.generate()
        let waiting = LocalDevice(peer: PeerDevice(person: .random(), device: .random()), signer: signer)
        let network: IrohNetwork
        do { network = try await IrohNetwork.start(device: waiting, directory: LinkDirectory(), addresses: NoAddresses(), settings: choice.endpoint) } catch { throw .unreachable }
        let link = NewDeviceLink(named: deviceName, signer: signer, network: network, at: waiting.peer, address: await network.reachable())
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
        let known = joined.introducerAddress.map { [joined.introducer: $0] } ?? [:]
        return try await place.start(joined.person, list: joined.list, deviceName: deviceName, knowing: known)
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
    func addresses(of peer: PeerDevice) -> AsyncStream<DeviceAddress> { AsyncStream { $0.finish() } }
}
