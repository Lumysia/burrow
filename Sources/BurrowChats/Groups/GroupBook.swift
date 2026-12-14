import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation
import GRDB
import Synchronization

package final class GroupBook: LogProjection, GroupRoster {
    package static let schema = Schema(owner: "groups", statements: [
        "CREATE TABLE group_changes (grp BLOB NOT NULL, id BLOB NOT NULL, author BLOB NOT NULL, device BLOB NOT NULL, sequence INTEGER NOT NULL, change BLOB NOT NULL, PRIMARY KEY (grp, id)) WITHOUT ROWID",
        "CREATE TABLE group_invites (grp BLOB PRIMARY KEY NOT NULL, inviter BLOB NOT NULL) WITHOUT ROWID",
    ])
    static let change = KindDescriptor(name: "burrow.group-change", category: .message(version: 1), maximumBytes: 120 * 1024, retention: .forever)
    static let invite = KindDescriptor(name: "burrow.group-invite", category: .message(version: 1), maximumBytes: 256, retention: .forever)
    static let muted = KindDescriptor(name: "burrow.group-muted", category: .record(.addRemoveSet, .own), maximumBytes: 64, retention: .forever)
    static let kinds = [change, invite, muted]

    let me: PersonID
    private let state = Mutex<(graphs: [GroupID: GroupGraph], invited: [GroupID: PersonID])>(([:], [:]))

    package init(me: PersonID, store: Store) throws(BurrowError) {
        self.me = me
        let rows: ([Row], [Row])
        do {
            rows = try store.database.read { db in
                (try Row.fetchAll(db, sql: "SELECT grp, id, author, device, sequence, change FROM group_changes"), try Row.fetchAll(db, sql: "SELECT grp, inviter FROM group_invites"))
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
            state.withLock { $0.invited[group] = inviter }
        }
    }

    static func logged(_ row: Row) -> LoggedChange? {
        guard let author = try? PersonID(bytes: row["author"]), let device = try? DeviceID(bytes: row["device"]),
              let change = try? Wire.decode(GroupChange.self, from: row["change"], limit: Self.change.maximumBytes)
        else { return nil }
        let dot = Dot(device: device, sequence: UInt64(row["sequence"] as Int64))
        return LoggedChange(id: GroupGraph.id(of: dot), author: author, dot: dot, change: change)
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
            let id = GroupGraph.id(of: message.dot)
            try db.execute(sql: "INSERT OR IGNORE INTO group_changes (grp, id, author, device, sequence, change) VALUES (?, ?, ?, ?, ?, ?)", arguments: [
                group.bytes, id.bytes, message.author.bytes, message.dot.device.bytes, Int64(message.dot.sequence), message.payload.bytes,
            ])
            remember(LoggedChange(id: id, author: message.author, dot: message.dot, change: change), in: group)
        case (Self.invite.name, .own), (Self.invite.name, .pair):
            guard let invite = ChatKinds.decoded(GroupInvite.self, message.payload, Self.invite) else { return }
            try invited(invite.group, by: message.author, db)
        default:
            break
        }
    }

    func invited(_ group: GroupID, by inviter: PersonID, _ db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO group_invites (grp, inviter) VALUES (?, ?)", arguments: [group.bytes, inviter.bytes])
        state.withLock { state in
            if state.invited[group] == nil { state.invited[group] = inviter }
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
        guard state.created else { return [me] + (self.state.withLock { $0.invited[group] }.map { [$0] } ?? []) }
        return state.members.keys.sorted()
    }

    package func former(of group: GroupID) -> [PersonID: [DeviceID: UInt64]] {
        current(group).cuts.mapValues(GroupGraph.positions)
    }

    package func basis(of group: GroupID) -> Digest? {
        graph(group)?.heads.last
    }

    package func windows(of person: PersonID, in group: GroupID) -> ReaderWindows? {
        graph(group)?.windows(of: person) ?? ReaderWindows(periods: [])
    }

    func allowsPost(by person: PersonID, in group: GroupID, at basis: Digest?) -> Bool {
        guard let graph = graph(group) else { return true }
        guard let basis, let state = graph.state(at: basis) else { return true }
        return (state.members[person] ?? .reader) >= .member
    }
}
