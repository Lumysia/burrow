import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation
import GRDB

package final class MomentProjection: LogProjection {
    package static let schema = Schema(owner: "moments", statements: [
        "CREATE TABLE moment_posts (id BLOB PRIMARY KEY NOT NULL, author BLOB NOT NULL, time INTEGER NOT NULL, body BLOB NOT NULL, origin BLOB NOT NULL) WITHOUT ROWID",
        "CREATE INDEX moment_posts_time ON moment_posts (time, id)",
        "CREATE TABLE moment_scopes (moment BLOB NOT NULL, scope BLOB NOT NULL, PRIMARY KEY (moment, scope)) WITHOUT ROWID",
        "CREATE TABLE moment_changes (moment BLOB NOT NULL, via BLOB NOT NULL, scope BLOB NOT NULL, device BLOB NOT NULL, sequence INTEGER NOT NULL, person BLOB NOT NULL, copier BLOB, time INTEGER NOT NULL, counter INTEGER NOT NULL, action TEXT NOT NULL, change BLOB NOT NULL, PRIMARY KEY (moment, via, scope, device, sequence)) WITHOUT ROWID",
        "CREATE TABLE moment_author_notes (moment BLOB PRIMARY KEY NOT NULL, time INTEGER NOT NULL, note BLOB NOT NULL) WITHOUT ROWID",
    ] + FileList.moments.statements, derived: true)

    package static let keptSchema = Schema(owner: "moments kept", statements: [
        "CREATE TABLE moment_copies (scope BLOB NOT NULL, device BLOB NOT NULL, sequence INTEGER NOT NULL, time INTEGER NOT NULL, counts INTEGER NOT NULL, PRIMARY KEY (scope, device, sequence)) WITHOUT ROWID",
    ])

    package static let schemas = [schema, keptSchema]

    package var owner: String { Self.schema.owner }

    static let admitted = "((c.copier IS NULL AND EXISTS (SELECT 1 FROM moment_scopes s WHERE s.moment = c.moment AND s.scope = c.scope)) OR c.copier = m.author)"
    static let deleted = "EXISTS (SELECT 1 FROM moment_changes c WHERE c.moment = m.id AND c.action = 'delete' AND c.person = m.author AND \(admitted))"

    let groups: GroupBook
    let files: FileScopes

    package init(groups: GroupBook, files: FileScopes) {
        self.groups = groups
        self.files = files
    }

    package func apply(_ message: LoggedMessage, _ db: Database) throws {
        guard groups.allowsPost(message) else { return }
        switch message.payload.kind {
        case MomentKinds.post.name:
            guard let post = ChatKinds.decoded(MomentPost.self, message.payload, MomentKinds.post), let id = MomentKinds.id(author: message.author, salt: post.salt) else { return }
            let time = message.shownTime.moved(backTo: post.postedAt)
            try db.execute(sql: "INSERT OR IGNORE INTO moment_posts (id, author, time, body, origin) VALUES (?, ?, ?, ?, ?)", arguments: [
                id.bytes, message.author.bytes, Int64(clamping: time.milliseconds), message.payload.bytes, try Wire.encode(MessageMark(scope: message.scope, dot: message.dot)),
            ])
            try db.execute(sql: "INSERT OR IGNORE INTO moment_scopes (moment, scope) VALUES (?, ?)", arguments: [id.bytes, message.scope.key])
            for attachment in post.attachments { try files.offer(attachment, in: message.scope, at: time, listedIn: .moments, db) }
        case MomentKinds.change.name:
            guard let change = ChatKinds.decoded(MomentChange.self, message.payload, MomentKinds.change) else { return }
            let time = message.shownTime.moved(backTo: change.madeAt)
            try insert(change, via: message.scope, scope: message.scope, dot: message.dot, person: message.author, copier: nil, time: time, db)
            try offerFiles(of: change, in: message.scope, at: time, db)
        case MomentKinds.copy.name:
            guard case .pair = message.scope,
                  let copy = ChatKinds.decoded(MomentCopy.self, message.payload, MomentKinds.copy),
                  let original = Self.verified(copy, copiedBy: message.author),
                  try counts(message, signedBy: original.body.author, on: original.listing, copy.list.digest, db)
            else { return }
            try insert(original.change, via: message.scope, scope: original.body.scope, dot: Dot(device: original.body.author, sequence: original.body.sequence), person: original.listing.person, copier: message.author, time: min(original.body.time, message.shownTime), db)
            try offerFiles(of: original.change, in: message.scope, at: min(original.body.time, message.shownTime), db)
        case MomentKinds.authorNote.name:
            guard case .own = message.scope, let note = ChatKinds.decoded(MomentAuthorNote.self, message.payload, MomentKinds.authorNote) else { return }
            try db.execute(sql: "INSERT OR IGNORE INTO moment_author_notes (moment, time, note) VALUES (?, ?, ?)", arguments: [
                note.moment.bytes, Int64(clamping: message.shownTime.milliseconds), message.payload.bytes,
            ])
        default:
            break
        }
    }

    package func holdingsChanged(in scope: LogScope) async {}

    package static func verified(_ copy: MomentCopy, copiedBy copier: PersonID) -> (body: EntryBody, listing: DeviceListing, change: MomentChange)? {
        guard let listing = copy.list.verified(), listing.person != copier,
              let body = copy.entry.decoded(), body.scope == LogScope(.pair(listing.person), me: copier),
              let device = listing.device(body.author), copy.entry.isSigned(by: device.verifyingKey),
              case .message(let payload) = body.content,
              let change = ChatKinds.decoded(MomentChange.self, payload, MomentKinds.change), change.action != .delete
        else { return nil }
        return (body, listing, change)
    }

    private func counts(_ copy: LoggedMessage, signedBy device: DeviceID, on listing: DeviceListing, _ list: Digest, _ db: Database) throws -> Bool {
        let place: StatementArguments = [copy.scope.key, copy.dot.device.bytes, Int64(copy.dot.sequence)]
        if let counts = try Bool.fetchOne(db, sql: "SELECT counts FROM moment_copies WHERE scope = ? AND device = ? AND sequence = ?", arguments: place) { return counts }
        let counts = try DeviceBook.vouches(listing, list, for: device, db)
        try db.execute(sql: "INSERT INTO moment_copies (scope, device, sequence, time, counts) VALUES (?, ?, ?, ?, ?)", arguments: place + [Int64(clamping: copy.time.milliseconds), counts])
        return counts
    }

    private func offerFiles(of change: MomentChange, in scope: LogScope, at time: HybridTime, _ db: Database) throws {
        guard case .comment(_, _, let attachments?, _) = change.action else { return }
        for attachment in attachments { try files.offer(attachment, in: scope, at: time, listedIn: .moments, db) }
    }

    private func insert(_ change: MomentChange, via: LogScope, scope: LogScope, dot: Dot, person: PersonID, copier: PersonID?, time: HybridTime, _ db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO moment_changes (moment, via, scope, device, sequence, person, copier, time, counter, action, change) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", arguments: [
            change.moment.bytes, via.key, scope.key, dot.device.bytes, Int64(dot.sequence), person.bytes, copier?.bytes, Int64(clamping: time.milliseconds), Int64(time.counter), change.action.name, try Wire.encode(change),
        ])
    }
}

extension HybridTime {
    func moved(backTo original: UInt64?) -> HybridTime {
        guard let original, original < milliseconds else { return self }
        return HybridTime(milliseconds: original, counter: 0, device: device)
    }
}

extension MomentAction {
    var name: String {
        switch self {
        case .comment: "comment"
        case .like: "like"
        case .delete: "delete"
        case .deleteComment: "delete-comment"
        }
    }
}
