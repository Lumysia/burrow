import BurrowCore
import BurrowSync
import Foundation
import GRDB

extension People {
    package static let requestSchema = Schema(owner: "people requests", statements: [
        "CREATE TABLE people_requests (id BLOB PRIMARY KEY, key BLOB NOT NULL, name TEXT NOT NULL, via BLOB NOT NULL)",
    ])

    package func approve(_ request: DeviceRequest) async throws(BurrowError) {
        let id = Self.bytes(of: request.id)
        guard let key = try book.store.reading({ db in try Data.fetchOne(db, sql: "SELECT key FROM people_requests WHERE id = ?", arguments: [id]) })
            .flatMap({ try? Wire.decode(VerifyingKey.self, from: $0, limit: 4096) })
        else { throw .notFound }
        try await add(ListedDevice(of: me.person, verifyingKey: key))
        try forgetRequest(id)
        await showDevices()
    }

    package func deny(_ request: DeviceRequest) async throws(BurrowError) {
        let id = Self.bytes(of: request.id)
        try await post(PeopleKinds.deviceRequest, DeviceRequestNote.denied(id: id), in: .own(me.person))
        try forgetRequest(id)
        await showDevices()
    }

    package func add(_ device: ListedDevice, with phrase: RecoveryPhrase) async throws(BurrowError) {
        try await changingList { () async throws(BurrowError) -> Void in
            let root = RootKey(phrase)
            guard root.person == me.person, let current = try book.current(of: me.person), let listing = current.listing else { throw .notAllowed }
            guard listing.device(device.id) == nil else { return }
            guard listing.devices.count < Limits.devices else { throw .full }
            try await sign(keeper: listing.keeper, devices: listing.devices + [device], after: current, by: root)
        }
    }

    func expectLink(from peer: PeerDevice, key: Digest) {
        linkPeers[peer] = key
    }

    func endLink(from peer: PeerDevice) {
        linkPeers[peer] = nil
    }

    func ask(_ id: Data, for key: VerifyingKey, named name: String) async throws(BurrowError) {
        asked[id] = ListedDevice(of: me.person, verifyingKey: key).id
        try await post(PeopleKinds.deviceRequest, DeviceRequestNote.asked(id: id, key: key, name: name, via: me.device), in: .own(me.person))
    }

    func waitUntilListed(_ device: DeviceID) async -> Bool {
        if (try? book.listing(of: me.person)?.device(device)) != nil { return true }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pendingLinks[device.bytes, default: []].append(continuation)
            }
        } onCancel: {
            Task { await self.stopWaiting(for: device) }
        }
    }

    private func stopWaiting(for device: DeviceID) {
        for continuation in pendingLinks.removeValue(forKey: device.bytes) ?? [] { continuation.resume(returning: false) }
    }

    func settleLinks() {
        for (key, waiting) in pendingLinks {
            guard let device = try? DeviceID(bytes: key), (try? book.listing(of: me.person)?.device(device)) != nil else { continue }
            pendingLinks[key] = nil
            for continuation in waiting { continuation.resume(returning: true) }
        }
    }

    func keeperName() async -> String {
        await MainActor.run { [devices] in devices.keeper?.name } ?? ""
    }

    func takeRequest(_ note: DeviceRequestNote, _ message: LoggedMessage) async {
        guard message.scope == .own(me.person) else { return }
        switch note {
        case .asked(let id, let key, let name, let via):
            guard isKeeper, via == message.dot.device, id.count == 16, let keyBytes = try? Wire.encode(key),
                  let listing = try? book.listing(of: me.person), listing.device(ListedDevice(of: me.person, verifyingKey: key).id) == nil
            else { return }
            _ = try? book.store.writing { db in
                try db.execute(sql: "INSERT OR IGNORE INTO people_requests (id, key, name, via) VALUES (?, ?, ?, ?)", arguments: [id, keyBytes, name, via.bytes])
            }
            await showDevices()
            hub.publish(.deviceRequested(DeviceRequest(id: Self.uuid(id), name: name, via: via)))
        case .denied(let id):
            try? forgetRequest(id)
            await showDevices()
            guard let device = asked.removeValue(forKey: id) else { return }
            stopWaiting(for: device)
        case .left:
            guard isKeeper else { return }
            try? await remove(message.dot.device)
        }
    }

    func pendingRequests() throws(BurrowError) -> [DeviceRequest] {
        guard isKeeper else { return [] }
        let listed = Set(try book.listing(of: me.person)?.devices.map { device throws(BurrowError) in try Wire.encode(device.verifyingKey) } ?? [])
        var rows = try book.store.reading { db in try Row.fetchAll(db, sql: "SELECT id, key, name, via FROM people_requests") }
        for row in rows where listed.contains(row["key"]) { try forgetRequest(row["id"]) }
        rows.removeAll { listed.contains($0["key"]) }
        return rows.compactMap { row in
            (try? DeviceID(bytes: row["via"])).map { DeviceRequest(id: Self.uuid(row["id"]), name: row["name"], via: $0) }
        }
    }

    private func forgetRequest(_ id: Data) throws(BurrowError) {
        try book.store.writing { db in try db.execute(sql: "DELETE FROM people_requests WHERE id = ?", arguments: [id]) }
    }

    static func bytes(of id: UUID) -> Data {
        withUnsafeBytes(of: id.uuid) { Data($0) }
    }

    static func uuid(_ bytes: Data) -> UUID {
        var raw = UUID().uuid
        withUnsafeMutableBytes(of: &raw) { $0.copyBytes(from: bytes.prefix(16)) }
        return UUID(uuid: raw)
    }
}
