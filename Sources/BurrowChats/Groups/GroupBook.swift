import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation
import GRDB
import Synchronization

package final class GroupBook: LogProjection, GroupRoster, EntryGraph {
    package static let schema = Schema(owner: "groups", statements: [
        "CREATE TABLE group_changes (grp BLOB NOT NULL, id BLOB NOT NULL, author BLOB NOT NULL, device BLOB NOT NULL, sequence INTEGER NOT NULL, time BLOB NOT NULL, change BLOB NOT NULL, PRIMARY KEY (grp, id)) WITHOUT ROWID",
        "CREATE TABLE group_invites (grp BLOB PRIMARY KEY NOT NULL, inviter BLOB NOT NULL, creator BLOB, time BLOB NOT NULL) WITHOUT ROWID",
        "CREATE TABLE group_secrets (grp BLOB NOT NULL, device BLOB NOT NULL, sequence INTEGER NOT NULL, author BLOB NOT NULL, basis BLOB, time BLOB NOT NULL, secret BLOB NOT NULL, PRIMARY KEY (grp, device, sequence)) WITHOUT ROWID",
        "CREATE TABLE group_outdated (grp BLOB PRIMARY KEY NOT NULL, name TEXT NOT NULL) WITHOUT ROWID",
    ], derived: true)

    package var owner: String { Self.schema.owner }

    static let change = KindDescriptor(name: "burrow.group-change", category: .message(version: 2), maximumBytes: 120 * 1024, retention: .forever)
    static let invite = KindDescriptor(name: "burrow.group-invite", category: .message(version: 1), maximumBytes: SignedDeviceList.maximumBytes + 1024, retention: .forever)
    static let muted = KindDescriptor(name: "burrow.group-muted", category: .record(.addRemoveSet, .own), maximumBytes: 64, retention: .forever)
    static let secret = KindDescriptor(name: "burrow.group-secret", category: .message(version: 1), maximumBytes: 32, retention: .forever)
    package static let kinds = [change, invite, muted, secret]
    static let nodeBytes = max(change.maximumBytes, PeopleKinds.rootChange.maximumBytes) + 1024

    let me: PersonID
    private struct Known {
        var graphs: [GroupID: GroupGraph] = [:]
        var arriving: [GroupID: [LoggedChange]] = [:]
        var invited: [GroupID: Invitation] = [:]
        var secrets: [GroupID: [GroupSecret]] = [:]
        var outdated: [GroupID: String] = [:]

        mutating func graph(_ group: GroupID) -> GroupGraph? {
            if let changes = arriving.removeValue(forKey: group) {
                var graph = graphs.removeValue(forKey: group) ?? GroupGraph(group: group)
                graph.insert(changes)
                graphs[group] = graph
            }
            return graphs[group]
        }
    }

    private let known: Mutex<Known>

    package init(me: PersonID, store: Store) throws(BurrowError) {
        self.me = me
        var known = Known()
        try store.reading { db in
            for row in try Row.fetchAll(db, sql: "SELECT grp, id, author, device, sequence, time, change FROM group_changes") {
                guard let group = try? GroupID(bytes: row["grp"]), let logged = Self.logged(row) else { continue }
                known.arriving[group, default: []].append(logged)
            }
            for row in try Row.fetchAll(db, sql: "SELECT grp, inviter, creator, time FROM group_invites") {
                guard let group = try? GroupID(bytes: row["grp"]), let inviter = try? PersonID(bytes: row["inviter"]), let time = Self.time(row["time"]) else { continue }
                known.invited[group] = Invitation(inviter: inviter, creator: (row["creator"] as Data?).flatMap { try? PersonID(bytes: $0) }, time: time)
            }
            for row in try Row.fetchAll(db, sql: "SELECT grp, device, sequence, author, basis, time, secret FROM group_secrets") {
                guard let group = try? GroupID(bytes: row["grp"]), let secret = GroupSecret(row) else { continue }
                known.secrets[group, default: []].append(secret)
            }
            for row in try Row.fetchAll(db, sql: "SELECT grp, name FROM group_outdated") {
                if let group = try? GroupID(bytes: row["grp"]) { known.outdated[group] = row["name"] }
            }
        }
        self.known = Mutex(known)
    }

    static func time(_ bytes: Data) -> HybridTime? { try? Wire.decode(HybridTime.self, from: bytes, limit: 256) }

    static func logged(_ row: Row) -> LoggedChange? {
        guard let author = try? PersonID(bytes: row["author"]), let device = try? DeviceID(bytes: row["device"]), let time = time(row["time"]),
              let node = try? Wire.decode(GroupNode.self, from: row["change"], limit: Self.nodeBytes)
        else { return nil }
        let dot = Dot(device: device, sequence: UInt64(row["sequence"] as Int64))
        return LoggedChange(author: author, dot: dot, time: time, node: node)
    }

    package func apply(_ message: LoggedMessage, _ db: Database) throws {
        switch (message.payload.kind, message.scope) {
        case (Self.change.name, .roster(let group)):
            guard let node = Self.node(of: message.payload, basis: message.basis) else { return try noteOutdated(message, group, db) }
            try record(node, from: message, in: group, db)
        case (PeopleKinds.rootChange.name, .roster(let group)):
            guard let node = Self.node(of: message.payload, basis: message.basis),
                  ChatKinds.decoded(SignedRootChange.self, message.payload, PeopleKinds.rootChange)?.verified()?.old == message.author
            else { return }
            try record(node, from: message, in: group, db)
        case (Self.secret.name, .group(let group)):
            guard message.payload.version == 1, message.payload.bytes.count == 32 else { return }
            let secret = GroupSecret(author: message.author, dot: message.dot, time: message.time, basis: message.basis, secret: message.payload.bytes)
            try db.execute(sql: "INSERT OR IGNORE INTO group_secrets (grp, device, sequence, author, basis, time, secret) VALUES (?, ?, ?, ?, ?, ?, ?)", arguments: [
                group.bytes, secret.dot.device.bytes, Int64(secret.dot.sequence), secret.author.bytes, try secret.basis.map { try Wire.encode($0) }, try Wire.encode(secret.time), secret.secret,
            ])
            known.withLock { $0.secrets[group, default: []].append(secret) }
        case (Self.invite.name, .own), (Self.invite.name, .pair):
            guard let invite = ChatKinds.decoded(GroupInvite.self, message.payload, Self.invite) else { return }
            let creator = invite.creator?.verified()?.person
            guard invite.creator == nil || creator != nil else { return }
            try invited(invite.group, Invitation(inviter: message.author, creator: creator, time: message.time), db)
        default:
            break
        }
    }

    private func record(_ node: GroupNode, from message: LoggedMessage, in group: GroupID, _ db: Database) throws {
        let logged = LoggedChange(author: message.author, dot: message.dot, time: message.time, node: node)
        try db.execute(sql: "INSERT OR IGNORE INTO group_changes (grp, id, author, device, sequence, time, change) VALUES (?, ?, ?, ?, ?, ?, ?)", arguments: [
            group.bytes, logged.id.bytes, message.author.bytes, message.dot.device.bytes, Int64(message.dot.sequence), try Wire.encode(message.time), try Wire.encode(node),
        ])
        known.withLock { $0.arriving[group, default: []].append(logged) }
    }

    private func noteOutdated(_ message: LoggedMessage, _ group: GroupID, _ db: Database) throws {
        guard message.payload.version == 1, let first = try? Wire.decode(GroupChange.self, from: message.payload.bytes, limit: Self.change.maximumBytes),
              case .create(let salt, let name, _) = first.operation, Suite.one.digest(.groupID, message.author.bytes, salt).bytes == group.bytes
        else { return }
        try db.execute(sql: "INSERT OR IGNORE INTO group_outdated (grp, name) VALUES (?, ?)", arguments: [group.bytes, name])
        known.withLock { $0.outdated[group] = name }
    }

    func invited(_ group: GroupID, _ invitation: Invitation, _ db: Database) throws {
        guard known.withLock({ $0.invited[group].map { $0.time < invitation.time } ?? true }) else { return }
        try db.execute(sql: "INSERT OR REPLACE INTO group_invites (grp, inviter, creator, time) VALUES (?, ?, ?, ?)", arguments: [group.bytes, invitation.inviter.bytes, invitation.creator?.bytes, try Wire.encode(invitation.time)])
        known.withLock { $0.invited[group] = invitation }
    }

    package func holdingsChanged(in scope: LogScope) async {}

    package var graph: (any EntryGraph)? { self }

    package func heads(in scope: LogScope) -> [Digest] {
        guard case .roster(let group) = scope else { return [] }
        return graph(group)?.heads ?? []
    }

    package func missing(from heads: [Digest], in scope: LogScope) -> [Digest] {
        guard case .roster(let group) = scope, !outdated().keys.contains(group) else { return [] }
        return (graph(group) ?? GroupGraph(group: group)).missing(from: heads)
    }

    package func place(of id: Digest, in scope: LogScope) -> Dot? {
        guard case .roster(let group) = scope else { return nil }
        return graph(group)?.place(of: id)
    }

    package func id(of entry: EntryBody) -> Digest? {
        guard case .message(let payload) = entry.content else { return nil }
        return Self.node(of: payload, basis: entry.basis).map { GroupGraph.id(of: entry.dot, $0) }
    }

    private static func node(of payload: AppPayload, basis: Digest?) -> GroupNode? {
        if let change = ChatKinds.decoded(GroupChange.self, payload, change) { return GroupNode(change) }
        guard let basis, let signed = ChatKinds.decoded(SignedRootChange.self, payload, PeopleKinds.rootChange), let change = signed.verified() else { return nil }
        return GroupNode(parents: [basis], step: .move(to: change.new, list: signed.list))
    }

    package func awaitsBasis(of entry: EntryBody) -> Bool {
        guard case .group(let group) = entry.scope, let basis = entry.basis else { return false }
        return graph(group)?.knows(basis) != true
    }

    func graph(_ group: GroupID) -> GroupGraph? {
        known.withLock { $0.graph(group) }
    }

    func current(_ group: GroupID) -> GroupState {
        graph(group)?.state ?? GroupState()
    }

    func outdated() -> [GroupID: String] {
        known.withLock(\.outdated)
    }

    package func groups() -> [GroupID] {
        known.withLock { known in
            Set(known.graphs.keys).union(known.arriving.keys).union(known.invited.keys).filter { group in
                let graph = known.graph(group)
                if known.outdated[group] != nil { return false }
                if graph?.state.seats[me] != nil { return true }
                guard let invitation = known.invited[group] else { return false }
                return graph?.left(me).map { $0 < invitation.time } ?? true
            }.sorted()
        }
    }

    package func groups(sharedWith person: PersonID) -> [GroupID] {
        groups().filter { members(of: $0).contains(person) }
    }

    package func rosters(sharedWith person: PersonID) -> [GroupID] {
        groups().filter { authors(of: $0).contains(person) }
    }

    package func members(of group: GroupID) -> [PersonID] {
        let state = current(group)
        return state.created ? state.seats.keys.sorted() : invitees(of: group)
    }

    package func authors(of group: GroupID) -> [PersonID] {
        guard let graph = graph(group), graph.state.created else { return invitees(of: group) }
        return graph.named.subtracting(graph.state.moved.keys).sorted()
    }

    private func invitees(of group: GroupID) -> [PersonID] {
        let invitation = known.withLock { $0.invited[group] }
        return Set([me, invitation?.inviter, invitation?.creator].compactMap { $0 }).sorted()
    }

    package func former(of group: GroupID) -> [PersonID: LogCut] {
        graph(group)?.former ?? [:]
    }

    package func limited(in group: GroupID) -> [PersonID: (cut: LogCut, posts: Bool)] {
        graph(group)?.limited ?? [:]
    }

    package func moved(from group: GroupID) -> [PersonID] {
        guard let graph = graph(group) else { return [] }
        return Set(graph.state.moved.keys).subtracting(graph.former.keys).sorted()
    }

    package func basis(of group: GroupID) -> Digest? {
        graph(group)?.heads.last
    }

    package func windows(of person: PersonID, in group: GroupID) -> ReaderWindows? {
        graph(group)?.windows(of: person) ?? ReaderWindows(periods: [])
    }

    package func rosterWindows(of person: PersonID, in group: GroupID) -> ReaderWindows? {
        person == me ? nil : graph(group)?.rosterWindows(of: person)
    }

    package func named() -> [GroupID: Set<PersonID>] {
        known.withLock { known in
            Set(known.graphs.keys).union(known.arriving.keys).reduce(into: [:]) { named, group in named[group] = known.graph(group)?.named }
        }
    }

    func secrets(of group: GroupID) -> GroupSecrets {
        guard let graph = graph(group) else { return GroupSecrets(safe: [], uncovered: nil) }
        let written = known.withLock { $0.secrets[group] ?? [] }.sorted { $1.precedes($0) }
        var safe: [(secret: GroupSecret, outside: [LoggedChange])] = []
        for secret in written {
            guard let basis = secret.basis, graph.state(at: basis)?.seats[secret.author] != nil else { continue }
            let outside = graph.membershipChanges(outside: basis)
            if !outside.contains(where: \.isDeparture) { safe.append((secret, outside)) }
        }
        let uncovered = safe.first.map(\.outside) ?? graph.membershipChanges(outside: nil)
        return GroupSecrets(safe: safe.map(\.secret.secret), uncovered: uncovered.last)
    }

    func allowsPost(_ message: LoggedMessage) -> Bool {
        guard case .group(let group) = message.scope, outdated()[group] == nil else { return true }
        guard let basis = message.basis, let graph = graph(group) else { return false }
        return graph.allowsPost(by: message.author, message.dot, at: basis)
    }
}

struct Invitation: Sendable {
    let inviter: PersonID
    let creator: PersonID?
    let time: HybridTime
}

struct GroupSecret: Sendable {
    let author: PersonID
    let dot: Dot
    let time: HybridTime
    let basis: Digest?
    let secret: Data

    init(author: PersonID, dot: Dot, time: HybridTime, basis: Digest?, secret: Data) {
        self.author = author
        self.dot = dot
        self.time = time
        self.basis = basis
        self.secret = secret
    }

    func precedes(_ other: GroupSecret) -> Bool {
        if time != other.time { return time < other.time }
        if dot.device != other.dot.device { return dot.device.bytes.lexicographicallyPrecedes(other.dot.device.bytes) }
        return dot.sequence < other.dot.sequence
    }

    init?(_ row: Row) {
        guard let author = try? PersonID(bytes: row["author"]), let device = try? DeviceID(bytes: row["device"]),
              let time = GroupBook.time(row["time"])
        else { return nil }
        let basis: Data? = row["basis"]
        self.init(author: author, dot: Dot(device: device, sequence: UInt64(row["sequence"] as Int64)), time: time, basis: basis.flatMap { try? Wire.decode(Digest.self, from: $0, limit: 256) }, secret: row["secret"])
    }
}

struct GroupSecrets: Sendable {
    let safe: [Data]
    let uncovered: LoggedChange?
}
