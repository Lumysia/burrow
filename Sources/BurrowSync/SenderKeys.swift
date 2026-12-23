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
    package let sender: DeviceID
    package let recipientKey: Digest
    package let keys: [SealedSenderKey]
    package let envelopes: [Envelope]

    package static let maximumBytes = 16 * SignedEntry.maximumBytes
}

package struct SignedParcel: Hashable, Sendable, Codable {
    package let body: Data
    package let signature: Signature

    package static let maximumBytes = Parcel.maximumBytes + 8 * 1024

    init(_ parcel: Parcel, signedBy key: SigningKey) throws {
        body = try Wire.encode(parcel)
        signature = key.sign(body, for: .signedParcel)
    }

    func decoded() -> Parcel? {
        try? Wire.decode(Parcel.self, from: body, limit: Parcel.maximumBytes)
    }

    func isSigned(by key: VerifyingKey) -> Bool {
        key.isValidSignature(signature, for: body, purpose: .signedParcel)
    }
}

package struct SealedParcel: Hashable, Sendable, Codable {
    package let recipientKey: Digest
    package let sealed: Sealed

    package init(recipientKey: Digest, sealed: Sealed) {
        self.recipientKey = recipientKey
        self.sealed = sealed
    }

    package static let maximumBytes = Parcel.maximumBytes + 64 * 1024
}

package struct CarrierRoute: Hashable, Sendable {
    package let name: String

    package init(_ name: String) {
        self.name = name
    }
}

package struct ParcelDraft: Sendable {
    package let recipient: PeerDevice
    package let route: CarrierRoute
    package let sealed: SealedParcel
    package let through: [LogScope: [DeviceID: UInt64]]
}

package enum Handover: Hashable, Sendable {
    case delivered
    case held(HeldBy)
    case notTaken
}

package typealias ParcelReceiver = @Sendable (SealedParcel) async throws(BurrowError) -> Void

package protocol Carrier: Sendable {
    var route: CarrierRoute { get }
    var delay: Duration { get }
    var openings: AsyncStream<Void> { get }
    func start(receiving: @escaping ParcelReceiver) async
    func carry(_ parcel: SealedParcel, to device: PeerDevice) async -> Handover
    func collect() async
}

extension SyncEngine {
    static let senderKeyLifetime: UInt64 = 24 * 60 * 60 * 1000
    static let senderKeyKept: UInt64 = 30 * 24 * 60 * 60 * 1000

    package func draft(for peer: PeerDevice, route: CarrierRoute) async throws(BurrowError) -> ParcelDraft? {
        guard let sealing = await membership.sealingKey(of: peer) else { return nil }
        var keys: [SealedSenderKey] = []
        var envelopes: [Envelope] = []
        var through: [LogScope: [DeviceID: UInt64]] = [:]
        var stated: [LogScope] = []
        var size = 0
        let owesReceipt = owedReceipts.contains(peer.device)
        for scope in await membership.scopes(sharedWith: peer.person) {
            let devices = await membership.devices(in: scope)
            guard devices.contains(where: { $0.peer == peer && $0.isActive }) else { continue }
            let windows = await membership.windows(of: peer.person, in: scope)
            if !owesReceipt, try lacking(peer, in: scope, route: route, windows: windows).isEmpty { continue }
            let readers = devices.filter { $0.isActive && $0.peer.device != me.peer.device }.map(\.peer.device).sorted()
            let basis = await membership.basis(of: scope)
            let (key, statement, isNew) = try currentSenderKey(scope, readers: readers, basis: basis)
            if isNew { stated.append(scope) }
            let lacking = try lacking(peer, in: scope, route: route, windows: windows)
            let holdings = try reading { db in try db.holdings(scope) }
            let additional = Self.additionalData(statement: statement.digest, recipientKey: sealing.digest)
            guard let sealed = try? sealing.seal(key.seed, for: .senderKey, authenticating: additional) else { continue }
            keys.append(SealedSenderKey(statement: statement, recipient: peer.device, recipientKey: sealing.digest, sealed: sealed))
            for item in [ParcelItem.holdings(scope, holdings)] + lacking.map(ParcelItem.entry) {
                guard let bytes = try? Wire.encode(item), size + bytes.count + 1024 <= Parcel.maximumBytes / 2 else { break }
                size += bytes.count + 1024
                envelopes.append(Envelope(key: key.digest, ciphertext: key.seal(bytes, authenticating: Self.envelopeData(key.digest))))
                if case .entry(let entry) = item, let body = entry.decoded() {
                    through[scope, default: [:]][body.author] = body.sequence
                }
            }
        }
        for scope in stated { await spread(scope) }
        guard !envelopes.isEmpty,
              let signed = try? SignedParcel(Parcel(sender: me.peer.device, recipientKey: sealing.digest, keys: keys, envelopes: envelopes), signedBy: me.signer),
              let bytes = try? Wire.encode(signed),
              let sealed = try? sealing.seal(bytes, for: .parcel, authenticating: Data())
        else { return nil }
        return ParcelDraft(recipient: peer, route: route, sealed: SealedParcel(recipientKey: sealing.digest, sealed: sealed), through: through)
    }

    package func grown() -> AsyncStream<LogScope> {
        let (stream, continuation) = AsyncStream<LogScope>.makeStream()
        let id = UUID()
        growthWatchers[id] = continuation
        continuation.onTermination = { _ in Task { await self.unwatchGrowth(id) } }
        return stream
    }

    private func unwatchGrowth(_ id: UUID) {
        growthWatchers[id] = nil
    }

    package func written() -> AsyncStream<LogScope> {
        let (stream, continuation) = AsyncStream<LogScope>.makeStream()
        let id = UUID()
        writeWatchers[id] = continuation
        continuation.onTermination = { _ in Task { await self.unwatchWrites(id) } }
        return stream
    }

    private func unwatchWrites(_ id: UUID) {
        writeWatchers[id] = nil
    }

    func wrote(_ scope: LogScope) async {
        await spread(scope)
        for watcher in writeWatchers.values { watcher.yield(scope) }
    }

    package func taken(_ draft: ParcelDraft) {
        owedReceipts.remove(draft.recipient.device)
        for (scope, authors) in draft.through {
            handed[draft.route, default: [:]][draft.recipient.device, default: [:]][scope, default: [:]].merge(authors, uniquingKeysWith: max)
        }
    }

    private func lacking(_ peer: PeerDevice, in scope: LogScope, route: CarrierRoute, windows: ReaderWindows?) throws(BurrowError) -> [SignedEntry] {
        let handedThrough = handed[route]?[peer.device]?[scope] ?? [:]
        return try reading { db in
            try db.authors(in: scope).filter { $0 != peer.device }.flatMap { author in
                let reported = try db.reports(scope, author)[peer.device]?.contiguous ?? 0
                return try db.entries(scope, author, after: max(reported, handedThrough[author] ?? 0), through: try db.log(scope, author).contiguous)
                    .filter { windows?.allows($0) ?? true }
            }
        }
    }

    @discardableResult
    package func receive(_ sealed: SealedParcel) async throws(BurrowError) -> Bool {
        guard let opening = try await membership.openingKey(for: sealed.recipientKey),
              let bytes = try? opening.open(sealed.sealed, for: .parcel, authenticating: Data()),
              let signed = try? Wire.decode(SignedParcel.self, from: bytes, limit: SignedParcel.maximumBytes),
              let parcel = signed.decoded(), parcel.recipientKey == sealed.recipientKey
        else { return false }
        let devices = await scopes(of: parcel)
        guard let sender = devices.values.lazy.flatMap(\.self).first(where: { $0.peer.device == parcel.sender }), signed.isSigned(by: sender.verifyingKey) else { return false }
        try await receive(parcel, devices: devices)
        return true
    }

    private func readable<T>(_ body: () throws(BurrowError) -> T?) throws(BurrowError) -> T? {
        do {
            return try body()
        } catch {
            if case .store(.unwritable) = error { throw error }
            return nil
        }
    }

    private func scopes(of parcel: Parcel) async -> [LogScope: [ScopeDevice]] {
        var scopes: [LogScope: [ScopeDevice]] = [:]
        for scope in Set(parcel.keys.compactMap { $0.statement.decoded()?.scope }) {
            let devices = await membership.devices(in: scope)
            if devices.contains(where: { $0.peer.device == parcel.sender && $0.isActive }) { scopes[scope] = devices }
        }
        return scopes
    }

    private func receive(_ parcel: Parcel, devices: [LogScope: [ScopeDevice]]) async throws(BurrowError) {
        for sealed in parcel.keys where sealed.recipient == me.peer.device {
            try await accept(sealed, from: parcel.sender, devices: devices)
        }
        var touched = Set<LogScope>()
        for envelope in parcel.envelopes {
            guard let row = try readable({ () throws(BurrowError) -> Row? in
                      try reading { db in try Row.fetchOne(db, sql: "SELECT seed, scope, author FROM sync_sender_keys WHERE id = ?", arguments: [Wire.encode(envelope.key)]) }
                  }),
                  let key = try? EnvelopeKey(seed: row["seed"]),
                  let keyScope = try? Wire.decode(LogScope.self, from: row["scope"], limit: 1024),
                  let scopeDevices = devices[keyScope], (try? DeviceID(bytes: row["author"])) == parcel.sender,
                  let bytes = try? key.open(envelope.ciphertext, authenticating: Self.envelopeData(envelope.key)),
                  let item = try? Wire.decode(ParcelItem.self, from: bytes, limit: SignedEntry.maximumBytes + 1024)
            else { continue }
            switch item {
            case .holdings(let scope, let holdings):
                guard scope == keyScope else { continue }
                _ = await record(holdings, in: scope, from: parcel.sender)
            case .entry(let signed):
                guard let scope = signed.decoded()?.scope, scope == keyScope else { continue }
                if let scope = try readable({ () throws(BurrowError) -> LogScope? in try receive(signed, devices: scopeDevices) }) {
                    touched.insert(scope)
                    owedReceipts.insert(parcel.sender)
                }
            }
        }
        await drainAdvances()
        for scope in touched { await spread(scope) }
        await refreshHistory()
    }

    private func accept(_ sealed: SealedSenderKey, from sender: DeviceID, devices: [LogScope: [ScopeDevice]]) async throws(BurrowError) {
        guard let body = sealed.statement.decoded(), case .senderKey(let id, let readers) = body.content, readers.contains(me.peer.device),
              body.author == sender, let author = devices[body.scope]?.first(where: { $0.peer.device == sender }),
              sealed.statement.isSigned(by: author.verifyingKey),
              let opening = try await membership.openingKey(for: sealed.recipientKey),
              let seed = try? opening.open(sealed.sealed, for: .senderKey, authenticating: Self.additionalData(statement: sealed.statement.digest, recipientKey: sealed.recipientKey)),
              let key = try? EnvelopeKey(seed: seed), key.digest == id
        else { return }
        _ = try readable { () throws(BurrowError) -> Void? in
            try database { db in try storeSenderKey(id: id, seed: seed, scope: body.scope, author: body.author, readers: readers, created: body.time.milliseconds, db) }
        }
    }

    private func currentSenderKey(_ scope: LogScope, readers: [DeviceID], basis: Digest?) throws(BurrowError) -> (EnvelopeKey, SignedEntry, Bool) {
        let now = clock.now()
        return try database { db in
            let encodedReaders = try Wire.encode(readers)
            if let row = try Row.fetchOne(db, sql: "SELECT id, seed, readers, created FROM sync_sender_keys WHERE scope = ? AND author = ? ORDER BY created DESC LIMIT 1", arguments: [scope.key, me.peer.device.bytes]),
               (row["readers"] as Data) == encodedReaders, UInt64(row["created"] as Int64) + Self.senderKeyLifetime > now.milliseconds,
               let key = try? EnvelopeKey(seed: row["seed"]),
               let statement = try statement(of: row["id"], scope, db) {
                return (key, statement, false)
            }
            let key = EnvelopeKey.generate()
            let statement = try write(.senderKey(id: key.digest, readers: readers), to: scope, basis: basis, db)
            try storeSenderKey(id: key.digest, seed: key.seed, scope: scope, author: me.peer.device, readers: readers, created: now.milliseconds, db)
            guard let signed = try db.storedEntry(scope, me.peer.device, statement.sequence)?.signed else { throw BurrowError.store(.unreadable("sender key statement")) }
            return (key, signed, true)
        }
    }

    private func statement(of encodedID: Data, _ scope: LogScope, _ db: Database) throws -> SignedEntry? {
        let newestFirst = try Data.fetchCursor(db, sql: "SELECT signed FROM sync_entries WHERE scope = ? AND author = ? AND applied = 1 ORDER BY sequence DESC", arguments: [scope.key, me.peer.device.bytes])
        while let bytes = try newestFirst.next() {
            let signed = try Wire.decode(SignedEntry.self, from: bytes, limit: SignedEntry.maximumBytes)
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

    static func additionalData(statement: Digest, recipientKey: Digest) -> Data {
        (try? Wire.encode([statement, recipientKey])) ?? Data()
    }

    static func envelopeData(_ key: Digest) -> Data {
        key.suite.digest(.entryEnvelope, (try? Wire.encode(key)) ?? Data()).bytes
    }
}
