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
