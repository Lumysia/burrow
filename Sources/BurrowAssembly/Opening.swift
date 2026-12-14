import BurrowCore
import BurrowNetwork
import BurrowPeople
import Foundation

extension Burrow {
    public static func open(_ configuration: BurrowConfiguration) async throws(BurrowError) -> Opened {
        try await open(configuration, defaults: .standard)
    }

    package static func open(_ configuration: BurrowConfiguration, defaults: ServerDefaults) async throws(BurrowError) -> Opened {
        let place = try Place(configuration, defaults: defaults)
        guard let person = try LocalPerson.load(from: place.store, secrets: place.secrets) else { return .needsSetup(DeviceSetup(place: place)) }
        return .ready(try await Node.open(person, at: place))
    }

    /// Removes an identity from this device without opening it or going online: its stored data
    /// and every secret under its name. Like `forgetThisDevice`, it refuses (`notAllowed`) when
    /// this device is the keeper and the person has other devices; hand the keeper role over
    /// first. Call it while that identity isn't open.
    public static func forget(_ configuration: BurrowConfiguration) throws(BurrowError) {
        let folder = configuration.folder.appending(path: configuration.identityName)
        let secrets = configuration.secrets.store(namespace: configuration.identityName, folder: folder)
        if FileManager.default.fileExists(atPath: folder.path) {
            try refuseKeeperWithOtherDevices(in: folder, secrets: secrets)
        }
        do { try secrets.deleteAll() } catch { throw .store(.unreadable(String(describing: error))) }
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        do { try FileManager.default.removeItem(at: folder) } catch { throw .store(.unreadable(String(describing: error))) }
    }

    private static func refuseKeeperWithOtherDevices(in folder: URL, secrets: any SecretStore) throws(BurrowError) {
        let store: Store
        do { store = try Store(folder: folder, schemas: Place.schemas) } catch { throw .store(error) }
        guard let person = try LocalPerson.load(from: store, secrets: secrets), person.root != nil else { return }
        if (try DeviceBook(store: store).listing(of: person.peer.person)?.devices.count ?? 1) > 1 { throw .notAllowed }
    }
}

extension Place {
    init(_ configuration: BurrowConfiguration, defaults: ServerDefaults) throws(BurrowError) {
        folder = configuration.folder.appending(path: configuration.identityName)
        do { store = try Store(folder: folder, schemas: Self.schemas) } catch { throw .store(error) }
        secrets = configuration.secrets.store(namespace: configuration.identityName, folder: folder)
        book = NetworkBook(store: store, secrets: secrets, defaults: defaults, initial: configuration.network)
        fileRoots = configuration.fileRoots
        now = { UInt64(Date().timeIntervalSince1970 * 1000) }
    }
}

enum LocalDiscovery {
    static func start() -> (any LocalNetwork)? {
        #if canImport(Network)
        BonjourNetwork()
        #else
        nil
        #endif
    }
}
