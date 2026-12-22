import BurrowCore
import BurrowNetwork
import Foundation
import GRDB

package struct KeptAddresses: Sendable {
    package static let schema = Schema(owner: "friends addresses", statements: [
        "CREATE TABLE friends_addresses (person BLOB NOT NULL, device BLOB NOT NULL, address BLOB NOT NULL, sequence INTEGER NOT NULL, learned INTEGER NOT NULL, PRIMARY KEY (person, device)) WITHOUT ROWID",
    ], derived: true)
    static let life: UInt64 = 30 * 86_400_000
    static let addressLimit = 4096

    private let store: Store
    private let now: @Sendable () -> UInt64

    package init(store: Store, now: @escaping @Sendable () -> UInt64) {
        self.store = store
        self.now = now
    }

    func all() -> [PeerDevice: (address: DeviceAddress, sequence: Int64)] {
        let oldest = Int64(clamping: now()) - Int64(Self.life)
        return (try? store.write { db in
            try db.settleRebuilds([Self.schema.owner])
            try db.execute(sql: "DELETE FROM friends_addresses WHERE learned < ?", arguments: [oldest])
            return try Row.fetchAll(db, sql: "SELECT person, device, address, sequence FROM friends_addresses").reduce(into: [:]) { kept, row in
                guard let person = try? PersonID(bytes: row["person"]), let device = try? DeviceID(bytes: row["device"]),
                      let address = try? Wire.decode(DeviceAddress.self, from: row["address"], limit: Self.addressLimit)
                else { return }
                kept[PeerDevice(person: person, device: device)] = (address, row["sequence"])
            }
        }) ?? [:]
    }

    func keep(_ address: DeviceAddress, of peer: PeerDevice, sequence: Int64) {
        guard let bytes = try? Wire.encode(address), bytes.count <= Self.addressLimit else { return }
        try? store.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO friends_addresses (person, device, address, sequence, learned) VALUES (?, ?, ?, ?, ?)", arguments: [peer.person.bytes, peer.device.bytes, bytes, sequence, Int64(clamping: now())])
        }
    }
}
