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
        guard let person = try place.person() else {
            place.store.close()
            return .needsSetup(DeviceSetup(configuration: configuration, defaults: defaults))
        }
        return .ready(try await Node.open(person, at: place))
    }

    public static func resetNetwork(_ configuration: BurrowConfiguration) throws(BurrowError) {
        guard FileManager.default.fileExists(atPath: configuration.identityFolder.path) else { return }
        let place = try Place(configuration, defaults: .standard)
        defer { place.store.close() }
        try place.book.reset()
    }

    /// Removes an identity from this device without opening it or going online: its stored data
    /// and every secret under its name. Like `forgetThisDevice`, it refuses (`notAllowed`) when
    /// this device is the keeper and the person has other devices; hand the keeper role over
    /// first. Call it while that identity isn't open. Returns whether no device list names this
    /// device any more; `false` means the main device still lists it, since it wasn't told.
    @discardableResult
    public static func forget(_ configuration: BurrowConfiguration) throws(BurrowError) -> Bool {
        let folder = configuration.identityFolder
        let exists = FileManager.default.fileExists(atPath: folder.path)
        let staysListed = exists ? try refusingKeeperWithOtherDevices(in: folder, secrets: configuration.identitySecrets) : false
        try configuration.erase()
        return !staysListed
    }

    /// Whether the person's device list, kept by another device, names this one.
    private static func refusingKeeperWithOtherDevices(in folder: URL, secrets: any SecretStore) throws(BurrowError) -> Bool {
        let store: Store
        do { store = try Store(folder: folder, schemas: Place.schemas) } catch { throw .store(error) }
        guard let person = try LocalPerson.load(from: store, secrets: secrets) else { return false }
        let listing = try DeviceBook(store: store).listing(of: person.peer.person)
        guard person.root != nil else { return listing?.device(person.peer.device) != nil }
        if (listing?.devices.count ?? 1) > 1 { throw .notAllowed }
        return false
    }
}

extension Place {
    init(_ configuration: BurrowConfiguration, defaults: ServerDefaults) throws(BurrowError) {
        folder = configuration.identityFolder
        do { store = try Store(folder: folder, schemas: Self.schemas) } catch { throw .store(error) }
        secrets = configuration.identitySecrets
        book = NetworkBook(store: store, secrets: secrets, defaults: defaults, initial: configuration.network)
        fileRoots = configuration.fileRoots
        now = { UInt64(Date().timeIntervalSince1970 * 1000) }
    }

    static func forSetup(_ configuration: BurrowConfiguration, defaults: ServerDefaults) throws(BurrowError) -> Place {
        let place = try Place(configuration, defaults: defaults)
        let (held, unfinished) = (try place.person() != nil, try place.isUnfinished())
        guard held || unfinished else { return place }
        place.store.close()
        guard unfinished else { throw .notAllowed }
        try configuration.erase()
        return try Place(configuration, defaults: defaults)
    }
}

extension BurrowConfiguration {
    var identityFolder: URL { folder.appending(path: identityName) }

    var identitySecrets: any SecretStore { secrets.store(namespace: identityName, folder: identityFolder) }

    func erase() throws(BurrowError) {
        do {
            try identitySecrets.deleteAll()
            if FileManager.default.fileExists(atPath: identityFolder.path) { try FileManager.default.removeItem(at: identityFolder) }
        } catch {
            throw .store(.unreadable(String(describing: error)))
        }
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
