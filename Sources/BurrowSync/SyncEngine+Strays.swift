import BurrowCore
import Foundation
import GRDB

package protocol EntryGraph: Sendable {
    func heads(in scope: LogScope) -> [Digest]
    func missing(from heads: [Digest], in scope: LogScope) -> [Digest]
    func place(of id: Digest, in scope: LogScope) -> Dot?
    func id(of entry: EntryBody) -> Digest?
}

package enum StrayEntries {
    package static let schema = Schema(owner: "sync strays", statements: [
        "CREATE TABLE sync_strays (scope BLOB NOT NULL, id BLOB NOT NULL, author BLOB NOT NULL, sequence INTEGER NOT NULL, signed BLOB NOT NULL, PRIMARY KEY (scope, id)) WITHOUT ROWID",
    ])
}

extension SyncEngine {
    static let headLimit = 256
    static let strayLimit = 32

    private var graph: (any EntryGraph)? { projections.lazy.compactMap(\.graph).first }

    func sendHeads(of scope: LogScope, through session: SyncSession) {
        guard case .roster = scope, let heads = graph?.heads(in: scope), !heads.isEmpty, sessions[session.id]?.told[scope] != heads else { return }
        sessions[session.id]?.told[scope] = heads
        session.send(.heads(scope, Array(heads.prefix(Self.headLimit))))
    }

    func hear(_ heads: [Digest], of scope: LogScope, from session: SyncSession) async {
        guard heads.count <= Self.headLimit else { return }
        sessions[session.id]?.heard[scope] = heads
        sendHeads(of: scope, through: session)
        await askForStrays(in: scope, from: session)
    }

    func askForStrays(in scope: LogScope, from session: SyncSession) async {
        guard let heads = sessions[session.id]?.heard[scope], let missing = graph?.missing(from: heads, in: scope), !missing.isEmpty, await isLevel(with: session, in: scope),
              let sought = sessions[session.id]?.sought[scope, default: []]
        else { return }
        let wanted = missing.lazy.filter { !sought.contains($0) }.prefix(Self.strayLimit)
        guard !wanted.isEmpty else { return }
        sessions[session.id]?.sought[scope, default: []].formUnion(wanted)
        session.send(.wantStrays(scope, Array(wanted)))
    }

    private func isLevel(with session: SyncSession, in scope: LogScope) async -> Bool {
        let devices = await membership.devices(in: scope)
        guard let known = sessions[session.id]?.known[scope] else { return false }
        return (try? reading { db in
            try devices.allSatisfy { device in
                let mine = try db.log(scope, device.peer.device)
                return try mine.forked || mine.contiguous >= min(known[device.peer.device] ?? 0, db.furthest(of: device.peer.device, in: scope, among: devices))
            }
        }) ?? false
    }

    func sendStrays(_ ids: [Digest], of scope: LogScope, through session: SyncSession) {
        guard let graph else { return }
        guard !session.isFull else {
            let owed = sessions[session.id]?.owed[scope, default: []] ?? []
            sessions[session.id]?.owed[scope] = Array((owed + ids.prefix(Self.strayLimit)).suffix(Self.headLimit))
            return
        }
        let found = (try? reading { db in
            try ids.prefix(Self.headLimit).compactMap { id -> SignedEntry? in
                if let stray = try db.stray(id, in: scope) { return stray }
                guard let dot = graph.place(of: id, in: scope), let signed = try db.storedEntry(scope, dot.device, dot.sequence)?.signed else { return nil }
                return signed.decoded().flatMap(graph.id) == id ? signed : nil
            }
        }) ?? []
        for signed in found { session.send(.strays(scope, [signed])) }
    }

    func take(strays: [SignedEntry], of scope: LogScope, from session: SyncSession) async {
        let devices = await membership.devices(in: scope)
        for signed in strays { try? keep(stray: signed, in: scope, devices: devices) }
        await askForStrays(in: scope, from: session)
    }

    private func keep(stray signed: SignedEntry, in scope: LogScope, devices: [ScopeDevice]) throws {
        guard let graph, let body = signed.decoded(), body.scope == scope, case .message = body.content,
              let id = graph.id(of: body), graph.place(of: id, in: scope) == nil,
              let author = devices.first(where: { $0.peer.device == body.author }), signed.isSigned(by: author.verifyingKey)
        else { return }
        try? clock.witness(body.time)
        try database { db in
            if let stored = try db.storedEntry(scope, body.author, body.sequence), stored.signed.digest != signed.digest { try markForked(scope, body.author, db) }
            try db.keepStray(signed, body, id: id)
            try deliver(body, by: author.peer.person, db)
        }
    }
}

extension Database {
    func stray(_ id: Digest, in scope: LogScope) throws -> SignedEntry? {
        try Data.fetchOne(self, sql: "SELECT signed FROM sync_strays WHERE scope = ? AND id = ?", arguments: [scope.key, id.bytes])
            .flatMap { try? Wire.decode(SignedEntry.self, from: $0, limit: SignedEntry.maximumBytes) }
    }

    func keepStray(_ signed: SignedEntry, _ body: EntryBody, id: Digest) throws {
        try execute(sql: "INSERT OR IGNORE INTO sync_strays (scope, id, author, sequence, signed) VALUES (?, ?, ?, ?, ?)", arguments: [
            body.scope.key, id.bytes, body.author.bytes, Int64(body.sequence), try Wire.encode(signed),
        ])
    }

    func strays(by author: DeviceID, in scope: LogScope) throws -> [SignedEntry] {
        try Data.fetchAll(self, sql: "SELECT signed FROM sync_strays WHERE scope = ? AND author = ? ORDER BY sequence, id", arguments: [scope.key, author.bytes])
            .compactMap { try? Wire.decode(SignedEntry.self, from: $0, limit: SignedEntry.maximumBytes) }
    }
}
