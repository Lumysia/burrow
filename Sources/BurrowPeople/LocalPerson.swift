import BurrowCore
import Foundation
import GRDB

package struct LocalPerson: Sendable {
    package let peer: PeerDevice
    package let signer: SigningKey
    package let root: RootKey?

    static let deviceSecret = "device"
    static let rootSecret = "root"
    static let pendingRootSecret = "root pending"

    package static let schema = Schema(owner: "people self", statements: [
        "CREATE TABLE people_self (person BLOB NOT NULL, device BLOB NOT NULL, published BLOB)",
        "CREATE TABLE people_handover (list BLOB PRIMARY KEY, target BLOB NOT NULL, offered INTEGER NOT NULL)",
    ])

    package init(person: PersonID, signer: SigningKey, root: RootKey?) {
        peer = PeerDevice(person: person, device: ListedDevice(of: person, verifyingKey: signer.verifyingKey).id)
        self.signer = signer
        self.root = root
    }

    package var listed: ListedDevice { ListedDevice(of: peer.person, verifyingKey: signer.verifyingKey) }

    package static func create(at now: UInt64) throws(BurrowError) -> (person: LocalPerson, list: SignedDeviceList) {
        try recover(RootKey.generate(), at: now)
    }

    package static func recover(_ root: RootKey, at now: UInt64) throws(BurrowError) -> (person: LocalPerson, list: SignedDeviceList) {
        let person = LocalPerson(person: root.person, signer: .generate(), root: root)
        return (person, try root.startChain(with: person.listed, at: now))
    }

    package func save(_ list: SignedDeviceList, in store: Store, secrets: any SecretStore) throws(BurrowError) {
        guard list.verified()?.device(peer.device) != nil else { throw .invalid }
        try secrets.writing(signer.seed, as: Self.deviceSecret)
        if let root { try secrets.writing(root.seed, as: Self.rootSecret) }
        guard case .updated = try DeviceBook(store: store).learn(list) else { throw .invalid }
        try store.writing { db in
            try db.execute(sql: "DELETE FROM people_self")
            try db.execute(sql: "INSERT INTO people_self (person, device) VALUES (?, ?)", arguments: [peer.person.bytes, peer.device.bytes])
        }
    }

    package static func load(from store: Store, secrets: any SecretStore) throws(BurrowError) -> LocalPerson? {
        guard let person = try store.reading({ db in try Data.fetchOne(db, sql: "SELECT person FROM people_self") }).flatMap({ try? PersonID(bytes: $0) }),
              let seed = try secrets.reading(deviceSecret), let signer = try? SigningKey(seed: seed)
        else { return nil }
        return LocalPerson(person: person, signer: signer, root: try settledRoot(of: person, in: secrets))
    }

    static func settledRoot(of person: PersonID, in secrets: any SecretStore) throws(BurrowError) -> RootKey? {
        let stored = try secrets.reading(rootSecret).flatMap { try? RootKey(seed: $0) }
        guard let pending = try secrets.reading(pendingRootSecret).flatMap({ try? RootKey(seed: $0) }) else { return stored?.person == person ? stored : nil }
        if pending.person == person { try secrets.writing(pending.seed, as: rootSecret) }
        try secrets.deleting(pendingRootSecret)
        return [pending, stored].compactMap { $0 }.first { $0.person == person }
    }

    static func move(to person: PersonID, signer: SigningKey, _ db: Database) throws {
        let device = ListedDevice(of: person, verifyingKey: signer.verifyingKey).id
        try db.execute(sql: "UPDATE people_self SET person = ?, device = ?, published = NULL", arguments: [person.bytes, device.bytes])
    }
}
