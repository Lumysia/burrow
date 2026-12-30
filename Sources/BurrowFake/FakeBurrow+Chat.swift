import BurrowCore
import Foundation

extension FakeBurrow: Conversations {
    public func open(_ scope: Scope) async -> ConversationView {
        if let view = views[scope] { return view }
        let view = ConversationView(scope: scope, list: list, history: historyStatus) { [weak self] before, limit throws(BurrowError) in
            guard let self else { throw .closed }
            return await self.pageOfMessages(in: scope, before: before, limit: limit)
        }
        views[scope] = view
        return view
    }

    public func messages(of kinds: Set<KindName>, in scope: Scope, newest limit: Int?) async throws(BurrowError) -> [Message] {
        Array(messages[scope, default: []].filter { message in
            guard case .app(let payload) = message.content else { return false }
            return kinds.contains(payload.kind)
        }.suffix(limit ?? .max))
    }

    public func unsent() async throws(BurrowError) -> [MessageID] {
        messages.values.joined().filter { $0.id.scope != .own && $0.sender == me && $0.delivery == .local }.sorted { $0.sentAt < $1.sentAt }.map(\.id)
    }

    public func send(_ draft: Draft, to scope: Scope) async throws(BurrowError) -> MessageID {
        try check(draft)
        if case .pair(let person) = scope, try self.person(person).relation == .blocked { throw .notAllowed }
        if case .group(let id) = scope, (try group(id).myRole ?? .reader) < .member { throw .notAllowed }
        let id = makeMessageID(in: scope)
        var attachments: [Attachment] = []
        for draft in draft.attachments {
            attachments.append(try await attached(draft))
        }
        let message = Message(id: id, sender: me, sentAt: Date(), content: draft.content, attachments: attachments, replyTo: draft.replyTo, delivery: scope == .own ? .received : .local, isRead: true)
        store(message)
        if scope != .own { deliver(id) }
        return id
    }

    public func edit(_ message: MessageID, to content: MessageContent) async throws(BurrowError) {
        try check(Draft(content))
        guard self.message(message)?.sender == me else { throw .notAllowed }
        try change(message) { message in
            guard message.content != .retracted else { return }
            message.content = content
            message.isEdited = true
        }
    }

    public func retract(_ message: MessageID) async throws(BurrowError) {
        guard self.message(message)?.sender == me else { throw .notAllowed }
        if message.scope == .own { return try await deleteForMe(message) }
        try change(message) { message in
            message.content = .retracted
            message.attachments = []
        }
    }

    public func deleteForMe(_ message: MessageID) async throws(BurrowError) {
        guard self.message(message) != nil else { throw .notFound }
        messages[message.scope]?.removeAll { $0.id == message }
        views[message.scope]?.forget(message)
        refresh(message.scope)
    }

    public func clear(_ scope: Scope) async throws(BurrowError) {
        for message in shownMessages(in: scope) { views[scope]?.forget(message.id) }
        messages[scope]?.removeAll { !isReadByApp($0) }
        refresh(scope)
    }

    public func hide(_ scope: Scope) async throws(BurrowError) {
        hiddenAt[scope] = Date()
        refresh(scope)
    }

    public func markRead(in scope: Scope) async throws(BurrowError) {
        for message in shownMessages(in: scope) where !message.isRead && message.sender != me {
            try change(message.id) { $0.isRead = true }
        }
    }

    public func search(_ text: String, in scope: Scope?) async throws(BurrowError) -> [Message] {
        let scopes = scope.map { [$0] } ?? Array(messages.keys)
        return scopes.flatMap { messages[$0, default: []] }.filter { message in
            guard case .text(let body) = message.content else { return false }
            return body.localizedStandardContains(text)
        }
    }

    public func setReadReceipts(_ enabled: Bool) async throws(BurrowError) {
        readReceipts = enabled
    }

    private func check(_ draft: Draft) throws(BurrowError) {
        if case .text(let text) = draft.content, text.utf8.count > Limits.textBytes { throw .tooLarge(limit: Limits.textBytes) }
        guard draft.attachments.count <= Limits.attachments else { throw .tooLarge(limit: Limits.attachments) }
    }
}

extension FakeBurrow: Moments {
    public func post(_ text: String, attachments: [AttachmentDraft], payload: AppPayload?, authorNote: AppPayload?, to audience: MomentAudience) async throws(BurrowError) -> MomentID {
        try check(Draft(.text(text), attachments: attachments))
        for payload in [payload, authorNote].compactMap(\.self) where payload.bytes.count > Limits.momentPayloadBytes { throw .tooLarge(limit: Limits.momentPayloadBytes) }
        switch audience {
        case .friends(let people):
            for person in people where !isFriend(person) { throw .notAllowed }
        case .group(let id):
            guard (try group(id).myRole ?? .reader) >= .member else { throw .notAllowed }
        }
        var stored: [Attachment] = []
        for draft in attachments {
            stored.append(try await attached(draft))
        }
        let moment = Moment(id: .random(), author: me, postedAt: Date(), text: text, attachments: stored, payload: payload, authorNote: authorNote, audience: audience)
        moments[moment.id] = moment
        feed.apply(moment)
        hub.publish(.momentPosted(moment))
        return moment.id
    }

    public func posts(by person: PersonID) async throws(BurrowError) -> [Moment] {
        moments.values.filter { $0.author == person }.sorted(by: MomentFeed.newestFirst)
    }

    public func share(_ id: MomentID, with people: Set<PersonID>) async throws(BurrowError) {
        guard var moment = moments[id] else { throw .notFound }
        guard moment.author == me, case .friends(let readers)? = moment.audience else { throw .notAllowed }
        let added = people.subtracting(readers).subtracting([me])
        for person in added where !isFriend(person) { throw .notAllowed }
        guard !added.isEmpty else { return }
        moment.audience = .friends(readers.union(added))
        moments[id] = moment
        feed.apply(moment)
        hub.publish(.momentChanged(id))
    }

    public func delete(_ moment: MomentID) async throws(BurrowError) {
        guard moments[moment]?.author == me else { throw .notAllowed }
        moments[moment] = nil
        feed.forget(moment)
        hub.publish(.momentChanged(moment))
    }

    public func comment(_ text: String, attachments: [AttachmentDraft], replyTo: CommentID?, on moment: MomentID) async throws(BurrowError) {
        try check(Draft(.text(text)))
        guard !text.isEmpty || !attachments.isEmpty else { throw .invalid }
        guard attachments.count <= Limits.commentAttachments else { throw .tooLarge(limit: Limits.commentAttachments) }
        var stored: [Attachment] = []
        for draft in attachments {
            stored.append(try await attached(draft))
        }
        if let replyTo {
            guard let known = moments[moment] else { throw .notFound }
            guard known.comments.contains(where: { $0.id == replyTo }) else { throw .invalid }
        }
        try changeMoment(moment) { moment in
            moment.comments.append(MomentComment(id: .random(), author: me, postedAt: Date(), text: text, attachments: stored, replyTo: replyTo))
        }
    }

    public func deleteComment(_ comment: CommentID, on id: MomentID) async throws(BurrowError) {
        guard let moment = moments[id], let target = moment.comments.first(where: { $0.id == comment }) else { throw .notFound }
        guard target.author == me || moment.author == me else { throw .notAllowed }
        try changeMoment(id) { $0.comments.removeAll { $0.id == comment } }
    }

    public func setLiked(_ liked: Bool, _ moment: MomentID) async throws(BurrowError) {
        try changeMoment(moment) { moment in
            if liked { moment.likes.insert(me) } else { moment.likes.remove(me) }
        }
    }

    private func changeMoment(_ id: MomentID, _ update: (inout Moment) -> Void) throws(BurrowError) {
        guard var moment = moments[id] else { throw .notFound }
        if case .group(let group) = moment.audience, (try self.group(group).myRole ?? .reader) < .member { throw .notAllowed }
        update(&moment)
        moments[id] = moment
        feed.apply(moment)
        hub.publish(.momentChanged(id))
    }
}

extension FakeBurrow: Files {
    public func add(_ source: FileSource, readers: FileReaders) async throws(BurrowError) -> FileRef {
        let url: URL
        switch source {
        case .copy(let copied): url = copied
        case .inPlace(let location): url = try resolve(location)
        }
        guard let contents = try? Data(contentsOf: url) else { throw .notFound }
        let file = FileRef(of: contents)
        if case .copy = source {
            let kept = copiedFiles.appending(path: file.id.description)
            guard (try? FileManager.default.createDirectory(at: copiedFiles, withIntermediateDirectories: true)) != nil, (try? contents.write(to: kept)) != nil else { throw .storageFull }
            storedFiles[file.id] = kept
        } else {
            storedFiles[file.id] = url
            placedFiles[file.id] = url
        }
        return file
    }

    public nonisolated func fetch(_ file: FileRef, to destination: FileLocation, route: FetchRoute) -> any FileFetch {
        FakeFetch(file: file, relayOnly: route == .directOnly && relayOnlyFiles.withLock { $0 }) { [weak self] in
            await self?.heldAlready(of: file) ?? 0
        } copy: { [weak self] in
            guard let self, let source = await storedFiles[file.id], let target = try? await resolve(destination) else { return false }
            guard (try? FileManager.default.copyItem(at: source, to: target)) != nil else { return false }
            await placed(file, at: target)
            return true
        }
    }

    private func placed(_ file: FileRef, at url: URL) {
        placedFiles[file.id] = url
    }

    private func heldAlready(of file: FileRef) -> UInt64 {
        guard let source = storedFiles[file.id], let wanted = try? Chunker.chunks(of: source) else { return 0 }
        let held = placedFiles.values.reduce(into: Set<Data>()) { held, url in held.formUnion(((try? Chunker.chunks(of: url)) ?? []).map(\.hash)) }
        return wanted.filter { held.contains($0.hash) }.reduce(0) { $0 + UInt64($1.size) }
    }

    func resolve(_ location: FileLocation) throws(BurrowError) -> URL {
        guard let root = fileRoots[location.root], !location.path.split(separator: "/").contains("..") else { throw .notFound }
        return root.appending(path: location.path)
    }

    public func moved(_ file: FileRef, to location: FileLocation) async -> Bool {
        guard placedFiles[file.id] != nil, let url = try? resolve(location), FileManager.default.fileExists(atPath: url.path) else { return false }
        if storedFiles[file.id] == placedFiles[file.id] { storedFiles[file.id] = url }
        placedFiles[file.id] = url
        return true
    }

    public func stopOffering(_ file: FileRef) async {
        storedFiles[file.id] = nil
        placedFiles[file.id] = nil
    }

    public func setStorageLimit(_ bytes: UInt64?) async throws(BurrowError) {
        storageLimit = bytes
    }

    private func attached(_ draft: AttachmentDraft) async throws(BurrowError) -> Attachment {
        let file = try await add(draft.source, readers: .messageReaders)
        var original: FileRef?
        if let picked = draft.original { original = try await add(picked.source, readers: .messageReaders) }
        return draft.attachment(file: file, original: original)
    }

    public func keepAttachments(_ keeping: AttachmentKeeping?) async {
        attachmentKeeping = keeping
    }
}
