import BurrowCore
import BurrowSync
import Foundation
import GRDB

extension Chats {
    package func share(_ id: MomentID, with people: Set<PersonID>) async throws(BurrowError) {
        guard let moment = try moments(where: "m.id = ?", [id.bytes]).first else { throw .notFound }
        guard moment.author == me.person, case .friends(let readers)? = moment.audience else { throw .notAllowed }
        let scopes = people.subtracting(readers).subtracting([me.person]).map { LogScope(.pair($0), me: me.person) }
        for scope in scopes where !(await canWrite(scope)) { throw .notAllowed }
        guard !scopes.isEmpty, let post = try stored(id) else { return }
        let payload = try ChatKinds.payload(MomentKinds.post, post)
        var posts: [Post] = []
        for scope in scopes.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            posts += try myChanges(to: id, missingIn: scope).map { Post($0, to: scope) } + [Post(payload, to: scope)]
        }
        _ = try await engine.commit(posts)
    }

    private func stored(_ id: MomentID) throws(BurrowError) -> MomentPost? {
        guard let row = try read({ db in try Row.fetchOne(db, sql: "SELECT time, body FROM moment_posts WHERE id = ?", arguments: [id.bytes]) }),
              let post = try? Wire.decode(MomentPost.self, from: row["body"], limit: MomentKinds.post.maximumBytes)
        else { return nil }
        return MomentPost(salt: post.salt, text: post.text, attachments: post.attachments, payload: post.payload, postedAt: UInt64(row["time"] as Int64), hasAuthorNote: post.hasAuthorNote)
    }

    func myChanges(to id: MomentID, missingIn target: LogScope, madeOn device: DeviceID? = nil) throws(BurrowError) -> [AppPayload] {
        let mine = try read { db in
            try Row.fetchAll(db, sql: "SELECT scope, device, time, change FROM moment_changes WHERE moment = ? AND person = ? AND copier IS NULL ORDER BY time, counter, device, sequence", arguments: [id.bytes, me.person.bytes]).compactMap(MyChange.init)
        }
        let there = mine.filter { $0.scope == target.key }
        var known = Set(there.map(\.action).filter { !$0.isLike })
        var owed = mine.filter { !$0.action.isLike && ($0.device == device?.bytes ?? $0.device) && known.insert($0.action).inserted }
        if let like = mine.last(where: \.action.isLike), like.device == device?.bytes ?? like.device,
           like.action != there.last(where: \.action.isLike)?.action ?? .like(false) {
            owed.append(like)
        }
        return try owed.map { change throws(BurrowError) in
            try ChatKinds.payload(MomentKinds.change, MomentChange(moment: id, action: change.action, madeAt: change.time))
        }
    }
}

private struct MyChange {
    let scope: Data
    let device: Data
    let time: UInt64
    let action: MomentAction

    init?(_ row: Row) {
        guard let change = try? Wire.decode(MomentChange.self, from: row["change"], limit: MomentKinds.change.maximumBytes) else { return nil }
        scope = row["scope"]
        device = row["device"]
        time = UInt64(row["time"] as Int64)
        action = change.action
    }
}

extension MomentAction {
    var isLike: Bool {
        if case .like = self { true } else { false }
    }
}

extension Moment {
    func stillHolds(_ change: MomentChange, by person: PersonID) -> Bool {
        guard case .comment(let salt, _, _, _) = change.action else { return true }
        let comment = MomentKinds.commentID(moment: id, author: person, salt: salt)
        return comments.contains { $0.id == comment }
    }
}
