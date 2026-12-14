import BurrowCore
import Foundation
import GRDB

package struct SealedSenderKey: Hashable, Sendable, Codable {
    package let statement: SignedEntry
    package let recipient: DeviceID
    package let recipientKey: Digest
    package let sealed: Sealed
}

package struct Envelope: Hashable, Sendable, Codable {
    package let key: Digest
    package let ciphertext: Data
}

package enum ParcelItem: Hashable, Sendable, Codable {
    case entry(SignedEntry)
    case holdings(LogScope, [Holding])
}

package struct Parcel: Hashable, Sendable, Codable {
    package let keys: [SealedSenderKey]
    package let envelopes: [Envelope]

    package static let maximumBytes = 16 * SignedEntry.maximumBytes
}

package enum Handover: Hashable, Sendable {
    case delivered
    case held(HeldBy)
    case notTaken
}

package protocol Carrier: Sendable {
    func carry(_ parcel: Parcel, to device: PeerDevice) async -> Handover
    var arrivals: AsyncStream<Parcel> { get }
}

extension SyncEngine {
    static let senderKeyLifetime: UInt64 = 24 * 60 * 60 * 1000
    static let senderKeyKept: UInt64 = 30 * 24 * 60 * 60 * 1000

    package func parcel(for peer: PeerDevice) async throws(BurrowError) -> Parcel? {
        guard let sealing = await membership.sealingKey(of: peer) else { return nil }
        var keys: [SealedSenderKey] = []
        var envelopes: [Envelope] = []
        var size = 0
        let owesReceipt = owedReceipts.contains(peer.device)
        for scope in await membership.scopes(sharedWith: peer.person) {
            let devices = await membership.devices(in: scope)
            guard devices.contains(where: { $0.peer == peer && $0.isActive }) else { continue }
            let readers = devices.filter { $0.isActive && $0.peer.device != me.peer.device }.map(\.peer.device).sorted()
            let basis = await membership.basis(of: scope)
            let windows = await membership.windows(of: peer.person, in: scope)
            let pending = try lacking(peer, in: scope, windows: windows)
            guard owesReceipt || !pending.isEmpty else { continue }
            let (key, statement) = try currentSenderKey(scope, readers: readers, basis: basis)
            let lacking = try lacking(peer, in: scope, windows: windows)
            let holdings = try database { db in try db.holdings(scope) }
            if let statement {
                let additional = Self.additionalData(statement: statement.digest, recipientKey: sealing.digest)
                guard let sealed = try? sealing.seal(key.seed, for: .senderKey, authenticating: additional) else { continue }
                keys.append(SealedSenderKey(statement: statement, recipient: peer.device, recipientKey: sealing.digest, sealed: sealed))
            }
            for item in [ParcelItem.holdings(scope, holdings)] + lacking.map(ParcelItem.entry) {
                guard let bytes = try? Wire.encode(item), size + bytes.count + 1024 <= Parcel.maximumBytes / 2 else { break }
                size += bytes.count + 1024
                envelopes.append(Envelope(key: key.digest, ciphertext: key.seal(bytes, authenticating: Self.envelopeData(key.digest))))
                if case .entry(let entry) = item, let body = entry.decoded() {
                    handed[peer.device, default: [:]][scope, default: [:]][body.author] = body.sequence
                }
            }
        }
        guard !envelopes.isEmpty else { return nil }
        owedReceipts.remove(peer.device)
        await spreadAll()
        return Parcel(keys: keys, envelopes: envelopes)
    }

    private func lacking(_ peer: PeerDevice, in scope: LogScope, windows: ReaderWindows?) throws(BurrowError) -> [SignedEntry] {
        let handedThrough = handed[peer.device]?[scope] ?? [:]
        return try database { db in
            try db.authors(in: scope).flatMap { author in
                let reported = try db.reports(scope, author)[peer.device]?.contiguous ?? 0
                return try db.entries(scope, author, after: max(reported, handedThrough[author] ?? 0), through: try db.log(scope, author).contiguous)
                    .filter { entry in entry.decoded().map { windows?.allows($0.sequence, of: author) ?? true } ?? false }
            }
        }
    }

    package func receive(_ parcel: Parcel) async {
        for sealed in parcel.keys where sealed.recipient == me.peer.device {
            await accept(sealed)
        }
        var touched = Set<LogScope>()
        var devices: [LogScope: [ScopeDevice]] = [:]
        for envelope in parcel.envelopes {
            guard let row = try? database({ db in try Row.fetchOne(db, sql: "SELECT seed, scope, author FROM sync_sender_keys WHERE id = ?", arguments: [Wire.encode(envelope.key)]) }),
                  let key = try? EnvelopeKey(seed: row["seed"]),
                  let keyScope = try? Wire.decode(LogScope.self, from: row["scope"], limit: 1024),
                  let sender = try? DeviceID(bytes: row["author"]),
                  let bytes = try? key.open(envelope.ciphertext, authenticating: Self.envelopeData(envelope.key)),
                  let item = try? Wire.decode(ParcelItem.self, from: bytes, limit: SignedEntry.maximumBytes + 1024)
            else { continue }
            switch item {
            case .holdings(let scope, let holdings):
                guard scope == keyScope else { continue }
                record(holdings, in: scope, from: sender)
            case .entry(let signed):
                guard let scope = signed.decoded()?.scope, scope == keyScope else { continue }
                if devices[scope] == nil { devices[scope] = await membership.devices(in: scope) }
                if let scope = try? receive(signed, devices: devices[scope] ?? []) {
                    touched.insert(scope)
                    owedReceipts.insert(sender)
                }
            }
        }
        await drainAdvances()
        for scope in touched { await spread(scope) }
        await refreshHistory()
    }

    private func accept(_ sealed: SealedSenderKey) async {
        guard let body = sealed.statement.decoded(), case .senderKey(let id, let readers) = body.content, readers.contains(me.peer.device),
              let author = await membership.devices(in: body.scope).first(where: { $0.peer.device == body.author }),
              sealed.statement.isSigned(by: author.verifyingKey),
              let opening = await membership.openingKey(for: sealed.recipientKey),
              let seed = try? opening.open(sealed.sealed, for: .senderKey, authenticating: Self.additionalData(statement: sealed.statement.digest, recipientKey: sealed.recipientKey)),
              let key = try? EnvelopeKey(seed: seed), key.digest == id
        else { return }
        try? database { db in try storeSenderKey(id: id, seed: seed, scope: body.scope, author: body.author, readers: readers, created: body.time.milliseconds, db) }
    }

    private func currentSenderKey(_ scope: LogScope, readers: [DeviceID], basis: Digest?) throws(BurrowError) -> (EnvelopeKey, SignedEntry?) {
        let now = clock.now()
        return try database { db in
            let encodedReaders = try Wire.encode(readers)
            if let row = try Row.fetchOne(db, sql: "SELECT id, seed, readers, created FROM sync_sender_keys WHERE scope = ? AND author = ? ORDER BY created DESC LIMIT 1", arguments: [scope.key, me.peer.device.bytes]),
               (row["readers"] as Data) == encodedReaders, UInt64(row["created"] as Int64) + Self.senderKeyLifetime > now.milliseconds,
               let key = try? EnvelopeKey(seed: row["seed"]),
               let statement = try statement(of: row["id"], scope, db) {
                return (key, statement)
            }
            let key = EnvelopeKey.generate()
            let statement = try write(.senderKey(id: key.digest, readers: readers), to: scope, basis: basis, db)
            try storeSenderKey(id: key.digest, seed: key.seed, scope: scope, author: me.peer.device, readers: readers, created: now.milliseconds, db)
            return (key, try db.storedEntry(scope, me.peer.device, statement.sequence)?.signed)
        }
    }

    private func statement(of encodedID: Data, _ scope: LogScope, _ db: Database) throws -> SignedEntry? {
        let position = try db.log(scope, me.peer.device)
        for signed in try db.entries(scope, me.peer.device, after: 0, through: position.contiguous).reversed() {
            if case .senderKey(let id, _) = signed.decoded()?.content, try Wire.encode(id) == encodedID { return signed }
        }
        return nil
    }

    private func storeSenderKey(id: Digest, seed: Data, scope: LogScope, author: DeviceID, readers: [DeviceID], created: UInt64, _ db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO sync_sender_keys (id, scope, author, seed, readers, created) VALUES (?, ?, ?, ?, ?, ?)", arguments: [
            try Wire.encode(id), scope.key, author.bytes, seed, try Wire.encode(readers), Int64(clamping: created),
        ])
    }

    func forgetOldSenderKeys(now: UInt64) throws(BurrowError) {
        try database { db in
            try db.execute(sql: "DELETE FROM sync_sender_keys WHERE created < ?", arguments: [Int64(clamping: now) - Int64(clamping: Self.senderKeyKept)])
        }
    }

    private func spreadAll() async {
        for scope in Set(sessions.values.flatMap(\.session.scopes)) { await spread(scope) }
    }

    static func additionalData(statement: Digest, recipientKey: Digest) -> Data {
        (try? Wire.encode([statement, recipientKey])) ?? Data()
    }

    static func envelopeData(_ key: Digest) -> Data {
        key.suite.digest(.entryEnvelope, (try? Wire.encode(key)) ?? Data()).bytes
    }
}
