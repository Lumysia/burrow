import BurrowCore
import BurrowSync
import Foundation
import GRDB

extension Chats {
    package func momentFeed() async -> MomentFeed {
        if let feed { return feed }
        let feed = await MainActor.run {
            MomentFeed { [weak self] before, limit throws(BurrowError) in
                guard let self else { throw .closed }
                return try await self.momentPage(before: before, limit: limit)
            }
        }
        self.feed = feed
        try? await feed.loadOlder()
        return feed
    }

    package func post(_ text: String, attachments: [AttachmentDraft], payload app: AppPayload?, authorNote: AppPayload?, to audience: MomentAudience) async throws(BurrowError) -> MomentID {
        try Self.check(.text(text))
        try Self.check(app)
        try Self.check(authorNote)
        let scopes: [LogScope]
        switch audience {
        case .friends(let people):
            let readers = people.subtracting([me.person])
            scopes = readers.isEmpty ? [.own(me.person)] : readers.map { LogScope(.pair($0), me: me.person) }
            for scope in scopes where !(await canWrite(scope)) { throw .notAllowed }
        case .group(let group):
            scopes = [.group(group)]
            guard try await mayPost(.group(group)) else { throw .notAllowed }
        }
        let salt = MomentKinds.salt()
        guard let id = MomentKinds.id(author: me.person, salt: salt) else { throw .invalid }
        let payload = try ChatKinds.payload(MomentKinds.post, MomentPost(salt: salt, text: text, attachments: try await attach(attachments), payload: app, postedAt: nil, hasAuthorNote: authorNote == nil ? nil : true))
        var posts = scopes.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map { Post(payload, to: $0) }
        if let authorNote {
            posts.append(Post(try ChatKinds.payload(MomentKinds.authorNote, MomentAuthorNote(moment: id, note: authorNote)), to: .own(me.person)))
        }
        _ = try await engine.commit(posts)
        return id
    }

    package func posts(by person: PersonID) async throws(BurrowError) -> [Moment] {
        try moments(where: "m.author = ?", [person.bytes], limit: .max)
    }
    package func deleteMoment(_ id: MomentID) async throws(BurrowError) {
        try await change(id, .delete)
    }

    package func comment(_ text: String, attachments: [AttachmentDraft], replyTo: CommentID?, on id: MomentID) async throws(BurrowError) {
        try Self.check(.text(text))
        guard !text.isEmpty || !attachments.isEmpty else { throw .invalid }
        if let replyTo {
            guard let moment = try moments(where: "m.id = ?", [id.bytes]).first else { throw .notFound }
            guard moment.comments.contains(where: { $0.id == replyTo }) else { throw .invalid }
        }
        let stored = try await attach(attachments, limit: Limits.commentAttachments)
        try await change(id, .comment(salt: MomentKinds.salt(), text: text, attachments: stored.isEmpty ? nil : stored, replyTo: replyTo))
    }

    package func deleteComment(_ comment: CommentID, on id: MomentID) async throws(BurrowError) {
        guard let moment = try moments(where: "m.id = ?", [id.bytes]).first else { throw .notFound }
        guard let target = moment.comments.first(where: { $0.id == comment }) else { throw .notFound }
        guard target.author == me.person || moment.author == me.person else { throw .notAllowed }
        try await change(id, .deleteComment(comment))
    }

    package func setLiked(_ liked: Bool, _ id: MomentID) async throws(BurrowError) {
        try await change(id, .like(liked))
    }

    private func change(_ id: MomentID, _ action: MomentAction) async throws(BurrowError) {
        guard let moment = try moments(where: "m.id = ?", [id.bytes]).first else { throw .notFound }
        if action == .delete, moment.author != me.person { throw .notAllowed }
        let payload = try ChatKinds.payload(MomentKinds.change, MomentChange(moment: id, action: action, madeAt: nil))
        var scopes: [LogScope] = []
        for scope in try audience(of: id) where try await mayPost(scope) { scopes.append(scope) }
        guard !scopes.isEmpty else { throw .notAllowed }
        _ = try await engine.commit(scopes.map { Post(payload, to: $0) })
    }

    func audience(of moment: MomentID) throws(BurrowError) -> [LogScope] {
        try read { db in
            try Data.fetchAll(db, sql: "SELECT scope FROM moment_scopes WHERE moment = ? ORDER BY scope", arguments: [moment.bytes])
                .compactMap { try? Wire.decode(LogScope.self, from: $0, limit: 1024) }
        }
    }

    func takeMoment(_ logged: LoggedMessage) async {
        await learnList(from: logged)
        guard let id = Self.moment(of: logged) else { return }
        if logged.payload.kind != MomentKinds.post.name || Self.isSharedLater(logged) {
            hub.publish(.momentChanged(id))
            await tellComment(logged, on: id)
        } else if logged.arrival == .live, (try? isFirstPost(logged, of: id)) == true, let moment = try? moments(where: "m.id = ?", [id.bytes]).first {
            hub.publish(.momentPosted(moment))
        }
        await showMoment(id)
        await copyOwed(id)
    }

    private func learnList(from logged: LoggedMessage) async {
        guard let copy = ChatKinds.decoded(MomentCopy.self, logged.payload, MomentKinds.copy), let person = MomentProjection.verified(copy, copiedBy: logged.author)?.listing.person,
              (try? groups.people.book.current(of: person)?.digest) != copy.list.digest, let bytes = try? Wire.encode(copy.list)
        else { return }
        await membership.take(list: bytes)
    }

    private func tellComment(_ logged: LoggedMessage, on id: MomentID) async {
        guard logged.arrival == .live, let (person, change) = Self.change(in: logged), person != me.person, change.madeAt == nil,
              case .comment(let salt, _, _, _) = change.action, let known = MomentKinds.commentID(moment: id, author: person, salt: salt),
              let moment = try? moments(where: "m.id = ?", [id.bytes]).first, let comment = moment.comments.first(where: { $0.id == known }),
              moment.concerns(me.person, comment), toldComments.insert(known).inserted
        else { return }
        let muted = await MainActor.run { list.directory.isMuted(moment.chat(with: person)) }
        hub.publish(.commentReceived(comment, on: moment, isMuted: muted))
    }

    private static func change(in logged: LoggedMessage) -> (person: PersonID, change: MomentChange)? {
        if let change = ChatKinds.decoded(MomentChange.self, logged.payload, MomentKinds.change) { return (logged.author, change) }
        return ChatKinds.decoded(MomentCopy.self, logged.payload, MomentKinds.copy).flatMap { MomentProjection.verified($0, copiedBy: logged.author) }.map { ($0.listing.person, $0.change) }
    }

    private static func isSharedLater(_ logged: LoggedMessage) -> Bool {
        ChatKinds.decoded(MomentPost.self, logged.payload, MomentKinds.post)?.postedAt != nil
    }

    private func isFirstPost(_ logged: LoggedMessage, of id: MomentID) throws(BurrowError) -> Bool {
        let origin = try read { db in try Data.fetchOne(db, sql: "SELECT origin FROM moment_posts WHERE id = ?", arguments: [id.bytes]) }
        return origin == (try? Wire.encode(MessageMark(scope: logged.scope, dot: logged.dot)))
    }

    static func moment(of logged: LoggedMessage) -> MomentID? {
        switch logged.payload.kind {
        case MomentKinds.post.name:
            ChatKinds.decoded(MomentPost.self, logged.payload, MomentKinds.post).flatMap { MomentKinds.id(author: logged.author, salt: $0.salt) }
        case MomentKinds.change.name:
            ChatKinds.decoded(MomentChange.self, logged.payload, MomentKinds.change)?.moment
        case MomentKinds.copy.name:
            ChatKinds.decoded(MomentCopy.self, logged.payload, MomentKinds.copy).flatMap { MomentProjection.verified($0, copiedBy: logged.author)?.change.moment }
        case MomentKinds.authorNote.name:
            ChatKinds.decoded(MomentAuthorNote.self, logged.payload, MomentKinds.authorNote)?.moment
        default:
            nil
        }
    }

    func showMoment(_ id: MomentID) async {
        guard let feed else { return }
        guard let found = try? moments(where: "m.id = ?", [id.bytes]) else { return }
        await MainActor.run {
            if let moment = found.first { feed.apply(moment) } else { feed.forget(id) }
        }
    }

    func copyOwed(_ id: MomentID) async {
        guard let author = try? read({ db in try Data.fetchOne(db, sql: "SELECT author FROM moment_posts WHERE id = ?", arguments: [id.bytes]) }), author == me.person.bytes,
              let scopes = try? audience(of: id), scopes.count > 1
        else { return }
        let audience = scopes.filter { if case .pair = $0 { true } else { false } }
        for scope in audience where await canWrite(scope) {
            guard let owed = try? myChanges(to: id, missingIn: scope, madeOn: me.device), !owed.isEmpty else { continue }
            _ = try? await engine.commit(owed.map { Post($0, to: scope) })
        }
        guard let moment = try? moments(where: "m.id = ?", [id.bytes]).first else { return }
        let owed = (try? read { db -> [(target: LogScope, scope: LogScope, dot: Dot, person: PersonID)] in
            let rows = try Row.fetchAll(db, sql: "SELECT scope, device, sequence, person, change FROM moment_changes WHERE moment = ? AND copier IS NULL AND via = scope AND person != ? AND action != 'delete'", arguments: [id.bytes, me.person.bytes])
            return try rows.flatMap { row -> [(target: LogScope, scope: LogScope, dot: Dot, person: PersonID)] in
                guard let scope = try? Wire.decode(LogScope.self, from: row["scope"], limit: 1024), audience.contains(scope),
                      let device = try? DeviceID(bytes: row["device"]), let person = try? PersonID(bytes: row["person"]),
                      let change = try? Wire.decode(MomentChange.self, from: row["change"], limit: MomentKinds.change.maximumBytes), moment.stillHolds(change, by: person)
                else { return [] }
                let dot = Dot(device: device, sequence: UInt64(row["sequence"] as Int64))
                return try audience.filter { target in
                    try target != scope && Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM moment_changes WHERE moment = ? AND via = ? AND scope = ? AND device = ? AND sequence = ?)", arguments: [id.bytes, target.key, scope.key, device.bytes, Int64(dot.sequence)]) == false
                }.map { (target: $0, scope: scope, dot: dot, person: person) }
            }
        }) ?? []
        for item in owed {
            guard await canWrite(item.target),
                  let entry = try? await engine.entry(item.dot, in: item.scope),
                  let list = try? groups.people.book.current(of: item.person), list.listing?.device(item.dot.device) != nil,
                  let payload = try? ChatKinds.payload(MomentKinds.copy, MomentCopy(entry: entry, list: list))
            else { continue }
            _ = try? await engine.append(payload, to: item.target)
        }
    }

    func copyAllOwed() async {
        let mine = (try? read { db in try Data.fetchAll(db, sql: "SELECT id FROM moment_posts WHERE author = ?", arguments: [me.person.bytes]) }) ?? []
        for id in mine.compactMap({ try? MomentID(bytes: $0) }) { await copyOwed(id) }
    }

    func forgetExpiredMoments() throws(BurrowError) {
        let cutoff = momentCutoff
        try write { db in
            try db.execute(sql: "DELETE FROM moment_scopes WHERE moment IN (SELECT id FROM moment_posts WHERE time < ?)", arguments: [cutoff])
            try db.execute(sql: "DELETE FROM moment_posts WHERE time < ?", arguments: [cutoff])
            try db.execute(sql: "DELETE FROM moment_changes WHERE time < ?", arguments: [cutoff])
            try db.execute(sql: "DELETE FROM moment_copies WHERE time < ?", arguments: [cutoff])
            try db.execute(sql: "DELETE FROM moment_author_notes WHERE time < ?", arguments: [cutoff])
            try db.execute(sql: "DELETE FROM \(FileList.moments.rawValue) WHERE time < ?", arguments: [cutoff])
        }
    }

    var momentCutoff: Int64 {
        Int64(clamping: now()) - Int64(MomentKinds.retentionDays) * 86_400_000
    }

    func momentPage(before: Moment?, limit: Int) async throws(BurrowError) -> MomentPage {
        var condition = "1"
        var arguments: StatementArguments = []
        if let before {
            condition = "(m.time, m.id) < (?, ?)"
            arguments = [Int64(clamping: before.postedAt.milliseconds), before.id.bytes]
        }
        let rows = try moments(where: condition, arguments, limit: limit + 1)
        return MomentPage(moments: Array(rows.prefix(limit)), hasOlder: rows.count > limit)
    }

    func moments(where condition: String, _ arguments: StatementArguments, limit: Int = 1) throws(BurrowError) -> [Moment] {
        let cutoff = momentCutoff
        let me = me.person
        return try read { db in
            let posts = try Row.fetchAll(db, sql: "SELECT m.id, m.author, m.time, m.body, n.note FROM moment_posts m LEFT JOIN moment_author_notes n ON n.moment = m.id WHERE \(condition) AND m.time >= ? AND NOT \(MomentProjection.deleted) ORDER BY m.time DESC, m.id DESC LIMIT ?", arguments: arguments + [cutoff, limit])
            return try posts.compactMap { row -> Moment? in
                guard let id = try? MomentID(bytes: row["id"]), let author = try? PersonID(bytes: row["author"]),
                      let post = try? Wire.decode(MomentPost.self, from: row["body"], limit: MomentKinds.post.maximumBytes)
                else { return nil }
                var comments: [MomentComment] = []
                var likes: [PersonID: Bool] = [:]
                let changes = try Row.fetchAll(db, sql: "SELECT c.person, c.time, c.change FROM moment_changes c JOIN moment_posts m ON m.id = c.moment WHERE c.moment = ? AND c.action != 'delete' AND \(MomentProjection.admitted) ORDER BY c.time, c.counter, c.device, c.sequence", arguments: [id.bytes])
                for change in changes {
                    guard let person = try? PersonID(bytes: change["person"]),
                          let decoded = try? Wire.decode(MomentChange.self, from: change["change"], limit: MomentKinds.change.maximumBytes)
                    else { continue }
                    switch decoded.action {
                    case .comment(let salt, let text, let attachments, let replyTo):
                        guard let comment = MomentKinds.commentID(moment: id, author: person, salt: salt), !comments.contains(where: { $0.id == comment }) else { continue }
                        comments.append(MomentComment(id: comment, author: person, postedAt: Date(milliseconds: UInt64(change["time"] as Int64)), text: text, attachments: attachments ?? [], replyTo: replyTo))
                    case .like(let liked):
                        likes[person] = liked
                    case .delete, .deleteComment:
                        continue
                    }
                }
                let withdrawn = try Self.withdrawnComments(of: id, by: author, comments: comments, db)
                comments.removeAll { withdrawn.contains($0.id) }
                let scopes = try Data.fetchAll(db, sql: "SELECT scope FROM moment_scopes WHERE moment = ?", arguments: [id.bytes]).compactMap { try? Wire.decode(LogScope.self, from: $0, limit: 1024) }
                let note = author == me ? (row["note"] as Data?).flatMap { try? Wire.decode(MomentAuthorNote.self, from: $0, limit: MomentKinds.authorNote.maximumBytes) }?.note : nil
                return Moment(
                    id: id,
                    author: author,
                    postedAt: Date(milliseconds: UInt64(row["time"] as Int64)),
                    text: post.text,
                    attachments: post.attachments,
                    payload: post.payload,
                    authorNote: note,
                    awaitsAuthorNote: author == me && post.hasAuthorNote == true && note == nil,
                    audience: Self.audience(scopes, author: author, me: me),
                    comments: comments,
                    likes: Set(likes.filter(\.value).keys)
                )
            }
        }
    }

    static func withdrawnComments(of moment: MomentID, by author: PersonID, comments: [MomentComment], _ db: Database) throws -> Set<CommentID> {
        let rows = try Row.fetchAll(db, sql: "SELECT c.person, c.change FROM moment_changes c JOIN moment_posts m ON m.id = c.moment WHERE c.moment = ? AND c.action = 'delete-comment' AND \(MomentProjection.admitted)", arguments: [moment.bytes])
        var withdrawn: Set<CommentID> = []
        for row in rows {
            guard let person = try? PersonID(bytes: row["person"]),
                  let change = try? Wire.decode(MomentChange.self, from: row["change"], limit: MomentKinds.change.maximumBytes),
                  case .deleteComment(let target) = change.action,
                  let comment = comments.first(where: { $0.id == target }), person == comment.author || person == author
            else { continue }
            withdrawn.insert(target)
        }
        return withdrawn
    }

    static func audience(_ scopes: [LogScope], author: PersonID, me: PersonID) -> MomentAudience? {
        for scope in scopes { if case .group(let group) = scope { return .group(group) } }
        guard author == me else { return nil }
        return .friends(Set(scopes.compactMap { if case .pair(let person) = $0.scope(for: me) { person } else { nil } }))
    }
}
