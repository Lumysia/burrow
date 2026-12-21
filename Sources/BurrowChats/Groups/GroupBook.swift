import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation
import GRDB
import Synchronization

package final class GroupBook: LogProjection, GroupRoster {
    package static let schema = Schema(owner: "groups", statements: [
        "CREATE TABLE group_changes (grp BLOB NOT NULL, id BLOB NOT NULL, author BLOB NOT NULL, device BLOB NOT NULL, sequence INTEGER NOT NULL, change BLOB NOT NULL, PRIMARY KEY (grp, id)) WITHOUT ROWID",
        "CREATE TABLE group_invites (grp BLOB PRIMARY KEY NOT NULL, inviter BLOB NOT NULL, creator BLOB) WITHOUT ROWID",
        "CREATE TABLE group_secrets (grp BLOB NOT NULL, device BLOB NOT NULL, sequence INTEGER NOT NULL, author BLOB NOT NULL, basis BLOB, time BLOB NOT NULL, secret BLOB NOT NULL, PRIMARY KEY (grp, device, sequence)) WITHOUT ROWID",
    ], derived: true)

    package var owner: String { Self.schema.owner }

    static let change = KindDescriptor(name: "burrow.group-change", category: .message(version: 1), maximumBytes: 120 * 1024, retention: .forever)
    static let invite = KindDescriptor(name: "burrow.group-invite", category: .message(version: 1), maximumBytes: SignedDeviceList.maximumBytes + 1024, retention: .forever)
    static let muted = KindDescriptor(name: "burrow.group-muted", category: .record(.addRemoveSet, .own), maximumBytes: 64, retention: .forever)
    static let secret = KindDescriptor(name: "burrow.group-secret", category: .message(version: 1), maximumBytes: 32, retention: .forever)
    static let kinds = [change, invite, muted, secret]
    static let nodeBytes = max(change.maximumBytes, PeopleKinds.rootChange.maximumBytes) + 1024

    let me: PersonID
    private let state = Mutex<(graphs: [GroupID: GroupGraph], invited: [GroupID: Invitation], secrets: [GroupID: [GroupSecret]])>(([:], [:], [:]))

    package init(me: PersonID, store: Store) throws(BurrowError) {
        self.me = me
        let rows: ([Row], [Row], [Row])
        do {
            rows = try store.database.read { db in
                (try Row.fetchAll(db, sql: "SELECT grp, id, author, device, sequence, change FROM group_changes"), try Row.fetchAll(db, sql: "SELECT grp, inviter, creator FROM group_invites"),
                 try Row.fetchAll(db, sql: "SELECT grp, device, sequence, author, basis, time, secret FROM group_secrets"))
            }
        } catch {
            throw .store(.unreadable(String(describing: error)))
        }
        for row in rows.0 {
            guard let group = try? GroupID(bytes: row["grp"]), let logged = Self.logged(row) else { continue }
            remember(logged, in: group)
        }
        for row in rows.1 {
            guard let group = try? GroupID(bytes: row["grp"]), let inviter = try? PersonID(bytes: row["inviter"]) else { continue }
            let creator = (row["creator"] as Data?).flatMap { try? PersonID(bytes: $0) }
            state.withLock { $0.invited[group] = Invitation(inviter: inviter, creator: creator) }
        }
        for row in rows.2 {
            guard let group = try? GroupID(bytes: row["grp"]), let secret = GroupSecret(row) else { continue }
            state.withLock { $0.secrets[group, default: []].append(secret) }
        }
    }

    static func logged(_ row: Row) -> LoggedChange? {
        guard let author = try? PersonID(bytes: row["author"]), let device = try? DeviceID(bytes: row["device"]),
              let node = try? Wire.decode(GroupNode.self, from: row["change"], limit: Self.nodeBytes)
        else { return nil }
        let dot = Dot(device: device, sequence: UInt64(row["sequence"] as Int64))
        return LoggedChange(id: GroupGraph.id(of: dot), author: author, dot: dot, node: node)
    }

    private func remember(_ logged: LoggedChange, in group: GroupID) {
        state.withLock { state in
            var graph = state.graphs[group] ?? GroupGraph(group: group)
            graph.insert(logged)
            state.graphs[group] = graph
        }
    }

    package func apply(_ message: LoggedMessage, _ db: Database) throws {
        switch (message.payload.kind, message.scope) {
        case (Self.change.name, .roster(let group)):
            guard let change = ChatKinds.decoded(GroupChange.self, message.payload, Self.change) else { return }
            try record(GroupNode(change), from: message, in: group, db)
        case (PeopleKinds.rootChange.name, .roster(let group)):
            guard let signed = ChatKinds.decoded(SignedRootChange.self, message.payload, PeopleKinds.rootChange), let basis = message.basis,
                  let change = signed.verified(), change.old == message.author
            else { return }
            try record(GroupNode(parents: [basis], step: .move(to: change.new, list: signed.list)), from: message, in: group, db)
        case (Self.secret.name, .group(let group)):
            guard message.payload.version == 1, message.payload.bytes.count == 32 else { return }
            let secret = GroupSecret(author: message.author, dot: message.dot, time: message.time, basis: message.basis, secret: message.payload.bytes)
            try db.execute(sql: "INSERT OR IGNORE INTO group_secrets (grp, device, sequence, author, basis, time, secret) VALUES (?, ?, ?, ?, ?, ?, ?)", arguments: [
                group.bytes, secret.dot.device.bytes, Int64(secret.dot.sequence), secret.author.bytes, try secret.basis.map { try Wire.encode($0) }, try Wire.encode(secret.time), secret.secret,
            ])
            state.withLock { $0.secrets[group, default: []].append(secret) }
        case (Self.invite.name, .own), (Self.invite.name, .pair):
            guard let invite = ChatKinds.decoded(GroupInvite.self, message.payload, Self.invite) else { return }
            let creator = invite.creator?.verified()?.person
            guard invite.creator == nil || creator != nil else { return }
            try invited(invite.group, Invitation(inviter: message.author, creator: creator), db)
        default:
            break
        }
    }

    private func record(_ node: GroupNode, from message: LoggedMessage, in group: GroupID, _ db: Database) throws {
        let id = GroupGraph.id(of: message.dot)
        try db.execute(sql: "INSERT OR IGNORE INTO group_changes (grp, id, author, device, sequence, change) VALUES (?, ?, ?, ?, ?, ?)", arguments: [
            group.bytes, id.bytes, message.author.bytes, message.dot.device.bytes, Int64(message.dot.sequence), try Wire.encode(node),
        ])
        remember(LoggedChange(id: id, author: message.author, dot: message.dot, node: node), in: group)
    }

    func invited(_ group: GroupID, _ invitation: Invitation, _ db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO group_invites (grp, inviter, creator) VALUES (?, ?, ?)", arguments: [group.bytes, invitation.inviter.bytes, invitation.creator?.bytes])
        state.withLock { state in
            if state.invited[group] == nil { state.invited[group] = invitation }
        }
    }

    package func holdingsChanged(in scope: LogScope) async {}

    func graph(_ group: GroupID) -> GroupGraph? {
        state.withLock { $0.graphs[group] }
    }

    func current(_ group: GroupID) -> GroupState {
        graph(group)?.state ?? GroupState()
    }

    package func groups() -> [GroupID] {
        let (graphs, invited) = state.withLock { ($0.graphs, $0.invited) }
        return Set(graphs.keys).union(invited.keys).filter { group in
            let state = graphs[group]?.state ?? GroupState()
            return state.members[me] != nil || (invited[group] != nil && state.cuts[me] == nil)
        }.sorted()
    }

    package func groups(sharedWith person: PersonID) -> [GroupID] {
        groups().filter { members(of: $0).contains(person) }
    }

    package func rosters(sharedWith person: PersonID) -> [GroupID] {
        groups().filter { current($0).cuts[person] != nil || members(of: $0).contains(person) }
    }

    package func members(of group: GroupID) -> [PersonID] {
        let state = current(group)
        guard state.created else { return Set([me] + (self.state.withLock { $0.invited[group] }.map { [$0.inviter, $0.creator].compactMap { $0 } } ?? [])).sorted() }
        return state.members.keys.sorted()
    }

    package func former(of group: GroupID) -> [PersonID: [DeviceID: UInt64]] {
        current(group).cuts.mapValues(GroupGraph.positions)
    }

    package func moved(from group: GroupID) -> [PersonID] {
        current(group).moved.keys.sorted()
    }

    package func basis(of group: GroupID) -> Digest? {
        graph(group)?.heads.last
    }

    package func windows(of person: PersonID, in group: GroupID) -> ReaderWindows? {
        graph(group)?.windows(of: person) ?? ReaderWindows(periods: [])
    }

    func secrets(of group: GroupID) -> GroupSecrets {
        guard let graph = graph(group) else { return GroupSecrets(safe: [], uncovered: nil) }
        let known = state.withLock { $0.secrets[group] ?? [] }.sorted { $1.precedes($0) }
        var safe: [(secret: GroupSecret, outside: [LoggedChange])] = []
        for secret in known {
            guard let basis = secret.basis, graph.state(at: basis)?.members[secret.author] != nil else { continue }
            let outside = graph.membershipChanges(outside: basis)
            if !outside.contains(where: { if case .remove = $0.operation { true } else { false } }) { safe.append((secret, outside)) }
        }
        let uncovered = safe.first.map(\.outside) ?? graph.membershipChanges(outside: nil)
        return GroupSecrets(safe: safe.map(\.secret.secret), uncovered: uncovered.last)
    }

    func allowsPost(by person: PersonID, in group: GroupID, at basis: Digest?) -> Bool {
        guard let graph = graph(group) else { return true }
        guard let basis, let state = graph.state(at: basis) else { return true }
        return (state.members[person] ?? .reader) >= .member
    }
}

struct Invitation: Sendable {
    let inviter: PersonID
    let creator: PersonID?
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
              let time = try? Wire.decode(HybridTime.self, from: row["time"], limit: 256)
        else { return nil }
        let basis: Data? = row["basis"]
        self.init(author: author, dot: Dot(device: device, sequence: UInt64(row["sequence"] as Int64)), time: time, basis: basis.flatMap { try? Wire.decode(Digest.self, from: $0, limit: 256) }, secret: row["secret"])
    }
}

struct GroupSecrets: Sendable {
    let safe: [Data]
    let uncovered: LoggedChange?
}
