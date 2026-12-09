import Foundation
import BurrowKit

public struct ChatAttachment: Equatable, Hashable, Sendable, Identifiable {
    public var id: String { hash.map { String(format: "%02x", $0) }.joined() }
    public var hash: [UInt8]
    var key: [UInt8]
    public var size: UInt64
    public var name: String
    public var mime: String

    public var isImage: Bool { mime.hasPrefix("image/") }
    public var isVideo: Bool { mime.hasPrefix("video/") }
    public var isAudio: Bool { mime.hasPrefix("audio/") }
    public var isPDF: Bool { mime == "application/pdf" }

    init(_ attachment: Attachment) {
        hash = Array(attachment.hash)
        key = Array(attachment.key)
        size = attachment.size
        name = attachment.name
        mime = attachment.mime
    }

    public init(hash: [UInt8], size: UInt64, name: String, mime: String) {
        self.hash = hash
        key = []
        self.size = size
        self.name = name
        self.mime = mime
    }

    var burrow: Attachment { Attachment(hash: Data(hash), key: Data(key), size: size, name: name, mime: mime) }
}

public struct ChatMessage: Equatable, Sendable, Identifiable {
    public var id: String
    public var seq: UInt64
    public var author: String
    public var mine: Bool
    public var sent: Date
    public var text: String
    public var attachments: [ChatAttachment]
    public var delivered: Bool
    public var held: Bool
    public var edited: Date?
    public var retracted: Bool
    public var replyTo: String?

    public enum Delivery: Equatable, Sendable {
        case waiting, held, delivered
        public var symbol: String {
            switch self {
            case .waiting: "clock"
            case .held: "paperplane"
            case .delivered: "checkmark"
            }
        }
    }
    public var delivery: Delivery { delivered ? .delivered : held ? .held : .waiting }

    public init(id: String, seq: UInt64, author: String, mine: Bool, sent: Date, text: String,
                attachments: [ChatAttachment] = [], delivered: Bool = true, held: Bool = false, edited: Date? = nil, retracted: Bool = false,
                replyTo: String? = nil) {
        self.id = id
        self.seq = seq
        self.author = author
        self.mine = mine
        self.sent = sent
        self.text = text
        self.attachments = attachments
        self.delivered = delivered
        self.held = held
        self.edited = edited
        self.retracted = retracted
        self.replyTo = replyTo
    }

    init(_ entry: InboxEntry) {
        self.init(id: Self.hex(entry.id), seq: entry.seq, author: entry.author, mine: entry.mine,
                  sent: Date(stamp: entry.sent),
                  text: entry.retracted ? "" : entry.text, attachments: entry.retracted ? [] : entry.attachments.map(ChatAttachment.init),
                  delivered: entry.delivered, held: entry.held, edited: entry.edited.map { Date(stamp: $0) }, retracted: entry.retracted,
                  replyTo: entry.replyTo.map(Self.hex))
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    public var canChange: Bool { mine && !retracted }

    public static func inOrder(_ a: ChatMessage, _ b: ChatMessage) -> Bool { a.sent != b.sent ? a.sent < b.sent : a.seq < b.seq }
}

public struct ChatTransfer: Equatable, Sendable {
    public enum State: Equatable, Sendable { case running, paused, failed(String) }
    public var done: UInt64
    public var total: UInt64
    public var state: State

    public var fraction: Double { total == 0 ? 0 : min(1, Double(done) / Double(total)) }
}

public struct ChatConversation: Equatable, Sendable, Identifiable {
    public var id: String { person }
    public var person: String
    public var unread: Int
    public var last: ChatMessage?
    public var muted: Bool
    public var readBy: [String: UInt64]

    public init(person: String, unread: Int, last: ChatMessage?, muted: Bool, readBy: [String: UInt64] = [:]) {
        self.person = person
        self.unread = unread
        self.last = last
        self.muted = muted
        self.readBy = readBy
    }

    public func readers(of message: ChatMessage) -> [String] {
        readBy.filter { $0.value >= message.seq }.map(\.key).sorted()
    }
}

extension Friends {
    static let chatPage: UInt32 = 50
    public static let chatPictureLimit: UInt64 = 25 * 1024 * 1024

    public var unreadMessages: Int { chatList.filter { !$0.muted }.reduce(0) { $0 + $1.unread } }

    public var savedMessages: String? { me?.id }

    public func isSavedMessages(_ conversation: String) -> Bool { conversation == me?.id }

    public func unread(from person: String) -> Int { chatList.first { $0.person == person }?.unread ?? 0 }

    public func messages(with person: String) -> [ChatMessage] { chats[person] ?? [] }

    public func loadConversations() async {
        guard let burrow else { return }
        guard let list = try? await burrow.conversations() else { return }
        chatList = list.map {
            ChatConversation(person: $0.person, unread: Int($0.unread), last: $0.last.map(ChatMessage.init), muted: $0.muted,
                             readBy: Dictionary($0.readBy.map { ($0.person, $0.upTo) }, uniquingKeysWith: max))
        }
            .sorted { ($0.last?.sent ?? .distantPast) > ($1.last?.sent ?? .distantPast) }
    }

    public func openChat(with person: String) async {
        openChat = person
        guard let burrow = opened("openChat") else { return }
        if let entries = try? await burrow.messages(person: person, before: nil, limit: Self.chatPage) {
            chats[person] = entries.map(ChatMessage.init).sorted(by: ChatMessage.inOrder)
            chatHasEarlier[person] = entries.count == Int(Self.chatPage)
        }
        await markRead(person)
    }

    public func closeChat(with person: String) {
        if openChat == person { openChat = nil }
    }

    public func hasEarlier(with person: String) -> Bool { chatHasEarlier[person] ?? false }

    public func loadEarlier(with person: String) async {
        guard let burrow = opened("loadEarlier"), let oldest = chats[person]?.map(\.seq).min() else { return }
        guard let entries = try? await burrow.messages(person: person, before: oldest, limit: Self.chatPage) else { return }
        chats[person] = (entries.map(ChatMessage.init) + (chats[person] ?? [])).sorted(by: ChatMessage.inOrder)
        chatHasEarlier[person] = entries.count == Int(Self.chatPage)
    }

    @discardableResult
    public func send(_ text: String, to person: String, replyTo: String? = nil) async -> ChatMessage? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, opened("send") != nil else { return nil }
        var sent: ChatMessage?
        await chatWork {
            let message = ChatMessage(try await self.deliver(text, attachments: [], to: person, replyTo: replyTo))
            self.append(message, to: person)
            sent = message
        }
        await loadConversations()
        return sent
    }

    @discardableResult
    public func send(picture file: URL, caption: String = "", to person: String, replyTo: String? = nil) async -> ChatMessage? {
        await send(files: [file], caption: caption, to: person, replyTo: replyTo)
    }

    @discardableResult
    public func send(files: [URL], caption: String = "", to person: String, replyTo: String? = nil) async -> ChatMessage? {
        guard let burrow = opened("send"), !files.isEmpty, files.count <= Self.chatFilesPerMessage else { return nil }
        var sent: ChatMessage?
        await chatWork {
            var attachments: [Attachment] = []
            for file in files {
                attachments.append(try await burrow.attachFile(path: file.path, name: file.lastPathComponent, mime: "", progress: nil))
            }
            let message = ChatMessage(try await self.deliver(caption.trimmingCharacters(in: .whitespacesAndNewlines), attachments: attachments,
                                                             to: person, replyTo: replyTo))
            self.append(message, to: person)
            sent = message
        }
        await loadConversations()
        return sent
    }

    public func localFile(for attachment: ChatAttachment) -> URL {
        chatFiles.appendingPathComponent(attachment.id).appendingPathExtension(Self.fileExtension(attachment))
    }

    public func file(for attachment: ChatAttachment, in person: String) async -> URL? {
        let url = localFile(for: attachment)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        download(attachment, from: person)
        return nil
    }

    public func download(_ attachment: ChatAttachment, from person: String) {
        guard let burrow = opened("download"), !attachment.key.isEmpty, chatDownloads[attachment.id] == nil else { return }
        let url = localFile(for: attachment)
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.createDirectory(at: chatFiles, withIntermediateDirectories: true)
        rememberDownload(attachment, from: person)
        let id = attachment.id
        chatTransfers[id] = ChatTransfer(done: chatTransfers[id]?.done ?? 0, total: attachment.size, state: .running)
        let progress = TransferProgress { [weak self] done, total in
            Task { @MainActor in
                guard let self, self.chatTransfers[id]?.state == .running else { return }
                self.chatTransfers[id] = ChatTransfer(done: done, total: max(total, attachment.size), state: .running)
            }
        }
        chatDownloads[id] = Task { [weak self] in
            do {
                try await burrow.fetch(person: person, attachment: attachment.burrow, path: url.path, progress: progress)
                guard let self else { return }
                self.chatDownloads[id] = nil
                self.chatTransfers[id] = nil
                self.forgetDownload(id)
            } catch {
                guard let self else { return }
                self.chatDownloads[id] = nil
                if Task.isCancelled { return }
                let away = self.list.friends.first { $0.id == person }?.status == .offline
                self.chatTransfers[id] = ChatTransfer(done: self.chatTransfers[id]?.done ?? 0, total: attachment.size,
                                                      state: away || Self.isNetwork(error) ? .paused : .failed(Self.reason(error)))
            }
        }
    }

    public func cancelDownload(_ attachment: ChatAttachment) {
        chatDownloads[attachment.id]?.cancel()
        chatDownloads[attachment.id] = nil
        chatTransfers[attachment.id] = nil
        forgetDownload(attachment.id)
    }

    func resumeDownloads(from person: String? = nil) {
        for pending in pendingDownloads() where person == nil || pending.person == person {
            if chatDownloads[pending.attachment.id] == nil { download(pending.attachment, from: pending.person) }
        }
    }

    static let chatFilesPerMessage = 16

    private struct PendingDownload: Codable {
        var person: String
        var hash: [UInt8], key: [UInt8], size: UInt64, name: String, mime: String
        var attachment: ChatAttachment {
            var a = ChatAttachment(hash: hash, size: size, name: name, mime: mime)
            a.key = key
            return a
        }
    }

    private var downloadsKey: String { "chat.downloads." + folder.lastPathComponent }

    private func pendingDownloads() -> [PendingDownload] {
        (defaults.data(forKey: downloadsKey).flatMap { try? JSONDecoder().decode([String: PendingDownload].self, from: $0) } ?? [:]).map(\.value)
    }

    private func rememberDownload(_ attachment: ChatAttachment, from person: String) {
        var all = defaults.data(forKey: downloadsKey).flatMap { try? JSONDecoder().decode([String: PendingDownload].self, from: $0) } ?? [:]
        all[attachment.id] = PendingDownload(person: person, hash: attachment.hash, key: attachment.key, size: attachment.size,
                                             name: attachment.name, mime: attachment.mime)
        defaults.set(try? JSONEncoder().encode(all), forKey: downloadsKey)
    }

    private func forgetDownload(_ id: String) {
        var all = defaults.data(forKey: downloadsKey).flatMap { try? JSONDecoder().decode([String: PendingDownload].self, from: $0) } ?? [:]
        all[id] = nil
        defaults.set(try? JSONEncoder().encode(all), forKey: downloadsKey)
    }

    func chatWork(_ body: @MainActor () async throws -> Void) async {
        do {
            try await body()
            chatError = nil
        } catch {
            chatError = Self.reason(error)
            log("chat", Self.reason(error))
        }
    }

    var chatFiles: URL { folder.appendingPathComponent("chat", isDirectory: true) }

    func chatMessage(from person: String, _ entry: InboxEntry) {
        append(ChatMessage(entry), to: person)
        Task {
            if openChat == person { await markRead(person) }
            await loadConversations()
        }
    }

    public func readers(of message: ChatMessage, in conversation: String) -> [String] {
        chatList.first { $0.person == conversation }?.readers(of: message) ?? []
    }

    public func readReceipts() async -> Bool { await burrow?.readReceipts() ?? true }

    public func setReadReceipts(_ on: Bool) async {
        guard let burrow else { return }
        await chatWork { try await burrow.setReadReceipts(on: on) }
        await loadConversations()
    }

    func chatRead(in person: String, reader: String, upTo: UInt64) {
        if let i = chatList.firstIndex(where: { $0.person == person }), reader != me?.id {
            chatList[i].readBy[reader] = max(chatList[i].readBy[reader] ?? 0, upTo)
        }
        Task { await loadConversations() }
    }

    @discardableResult
    public func edit(_ message: ChatMessage, to text: String, in conversation: String) async -> Bool {
        guard message.canChange else { return false }
        return await edit(id: message.id, to: text, in: conversation)
    }

    @discardableResult
    public func edit(id message: String, to text: String, in conversation: String) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let burrow = opened("edit"), let id = Self.bytes(hex: message) else { return false }
        var done = false
        await chatWork {
            let entry = try await burrow.editMessage(conversation: conversation, id: id, text: text)
            self.replace(ChatMessage(entry), in: conversation)
            done = true
        }
        await loadConversations()
        return done
    }

    public func deleteForEveryone(_ message: ChatMessage, in conversation: String) async {
        guard message.canChange, let burrow = opened("deleteForEveryone"), let id = Self.bytes(hex: message.id) else { return }
        await chatWork {
            try await burrow.deleteForEveryone(conversation: conversation, id: id)
            self.retract(id, in: conversation)
        }
        await loadConversations()
    }

    public func deleteForMe(_ messages: [ChatMessage], in conversation: String) async {
        let ids = messages.compactMap { Self.bytes(hex: $0.id) }
        guard let burrow = opened("deleteForMe"), !ids.isEmpty else { return }
        await chatWork {
            try await burrow.deleteForMe(conversation: conversation, ids: ids)
            let gone = Set(messages.map(\.id))
            self.chats[conversation]?.removeAll { gone.contains($0.id) }
        }
        await loadConversations()
    }

    public func clearConversation(_ conversation: String) async {
        guard let burrow = opened("clearConversation") else { return }
        await chatWork {
            try await burrow.clearConversation(conversation: conversation)
            self.chats[conversation] = []
            self.chatHasEarlier[conversation] = false
        }
        await loadConversations()
    }

    func chatEdited(in person: String, _ entry: InboxEntry) {
        replace(ChatMessage(entry), in: person)
        Task { await loadConversations() }
    }

    func chatRetracted(in person: String, id: Data) {
        retract(id, in: person)
        Task { await loadConversations() }
    }

    private func replace(_ message: ChatMessage, in conversation: String) {
        guard let i = chats[conversation]?.firstIndex(where: { $0.id == message.id }) else { return }
        chats[conversation]?[i] = message
    }

    private func retract(_ id: Data, in conversation: String) {
        let hex = ChatMessage.hex(id)
        guard let i = chats[conversation]?.firstIndex(where: { $0.id == hex }) else { return }
        chats[conversation]?[i].retracted = true
        chats[conversation]?[i].text = ""
        chats[conversation]?[i].attachments = []
    }

    func chatHistoryChanged(_ person: String) {
        Task {
            if chats[person] != nil || openChat == person {
                if let burrow, let entries = try? await burrow.messages(person: person, before: nil, limit: Self.chatPage) {
                    chats[person] = entries.map(ChatMessage.init).sorted(by: ChatMessage.inOrder)
                    chatHasEarlier[person] = entries.count == Int(Self.chatPage)
                }
            }
            await loadConversations()
        }
    }

    func chatDelivered(to person: String, ids: [Data]) { mark(ids, to: person) { $0.delivered = true } }

    func chatHeld(for person: String, ids: [Data]) { mark(ids, to: person) { $0.held = true } }

    private func mark(_ ids: [Data], to person: String, _ change: (inout ChatMessage) -> Void) {
        let marked = Set(ids.map(ChatMessage.hex))
        if var list = chats[person] {
            for i in list.indices where marked.contains(list[i].id) { change(&list[i]) }
            chats[person] = list
        }
        if let i = chatList.firstIndex(where: { $0.person == person }), var last = chatList[i].last, marked.contains(last.id) {
            change(&last)
            chatList[i].last = last
        }
    }

    public func showSample(chats: [String: [ChatMessage]], conversations: [ChatConversation], groups: [ChatGroup] = []) {
        self.chats = chats
        chatList = conversations
        self.groups = groups
    }

    func clearChats() {
        chats = [:]
        chatHasEarlier = [:]
        chatList = []
        groups = []
        openChat = nil
        chatError = nil
        for task in chatDownloads.values { task.cancel() }
        chatDownloads = [:]
        chatTransfers = [:]
    }

    private func append(_ message: ChatMessage, to person: String) {
        guard chats[person] != nil || openChat == person else { return }
        var list = chats[person] ?? []
        guard !list.contains(where: { $0.id == message.id }) else { return }
        list.append(message)
        chats[person] = list.sorted(by: ChatMessage.inOrder)
    }

    private func markRead(_ person: String) async {
        guard let burrow, let last = chats[person]?.last?.seq else { return }
        await burrow.markRead(person: person, upTo: last)
        if let i = chatList.firstIndex(where: { $0.person == person }) { chatList[i].unread = 0 }
    }

    nonisolated static func mime(of file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "heic": "image/heic"
        case "gif": "image/gif"
        case "webp": "image/webp"
        default: "application/octet-stream"
        }
    }

    nonisolated static func fileExtension(_ attachment: ChatAttachment) -> String {
        let ext = (attachment.name as NSString).pathExtension
        if !ext.isEmpty, ext.count <= 5 { return ext.lowercased() }
        switch attachment.mime {
        case "image/png": return "png"
        case "image/jpeg": return "jpg"
        case "image/heic": return "heic"
        default: return "bin"
        }
    }
}

final class TransferProgress: BurrowProgress, @unchecked Sendable {
    private let report: @Sendable (UInt64, UInt64) -> Void
    init(_ report: @escaping @Sendable (UInt64, UInt64) -> Void) { self.report = report }
    func progress(done: UInt64, total: UInt64) { report(done, total) }
}

extension Date {
    public init(stamp: UInt64) {
        self.init(timeIntervalSince1970: TimeInterval(stamp) / (stamp > 100_000_000_000 ? 1000 : 1))
    }
}
