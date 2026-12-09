import Foundation
import BurrowKit

public struct Moment: Equatable, Sendable, Identifiable {
    public struct Comment: Equatable, Hashable, Sendable {
        public var by: String
        public var sent: Date
        public var text: String

        public init(by: String, sent: Date, text: String) {
            self.by = by
            self.sent = sent
            self.text = text
        }
    }

    public var id: String
    public var owner: String
    public var mine: Bool
    public var sent: Date
    public var text: String
    public var attachments: [ChatAttachment]
    public var group: String?
    public var comments: [Comment]
    public var likes: [String]

    public init(id: String, owner: String, mine: Bool, sent: Date, text: String, attachments: [ChatAttachment] = [], group: String? = nil,
                comments: [Comment] = [], likes: [String] = []) {
        self.id = id
        self.owner = owner
        self.mine = mine
        self.sent = sent
        self.text = text
        self.attachments = attachments
        self.group = group
        self.comments = comments
        self.likes = likes
    }

    init(_ info: MomentInfo) {
        self.init(id: ChatMessage.hex(info.moment), owner: info.owner, mine: info.mine, sent: Date(stamp: info.sent), text: info.text,
                  attachments: info.attachments.map(ChatAttachment.init), group: info.group,
                  comments: info.comments.map { Comment(by: $0.by, sent: Date(stamp: $0.sent), text: $0.text) }.sorted { $0.sent < $1.sent },
                  likes: info.likes)
        stamp = info.sent
    }

    var stamp: UInt64 = 0

    public func liked(by person: String?) -> Bool { person.map(likes.contains) ?? false }
}

public enum MomentAudience: Equatable, Sendable {
    case friends([String])
    case group(String)

    var burrow: BurrowKit.MomentAudience {
        switch self {
        case .friends(let people): .friends(people: people)
        case .group(let group): .group(group: group)
        }
    }
}

extension Friends {
    static let momentsPage: UInt32 = 30

    public func loadMoments() async {
        guard let burrow else { return }
        let page = await burrow.moments(before: nil, limit: Self.momentsPage)
        moments = page.map(Moment.init).sorted(by: Self.newestFirst)
        momentsHaveEarlier = page.count == Int(Self.momentsPage)
    }

    public func loadEarlierMoments() async {
        guard let burrow, let oldest = moments.map(\.stamp).min() else { return }
        let page = await burrow.moments(before: oldest, limit: Self.momentsPage)
        for moment in page.map(Moment.init) { keep(moment) }
        momentsHaveEarlier = page.count == Int(Self.momentsPage)
    }

    @discardableResult
    public func postMoment(_ text: String, files: [URL] = [], to audience: MomentAudience) async -> Moment? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let burrow = opened("postMoment"), !text.isEmpty || !files.isEmpty, files.count <= Self.chatFilesPerMessage else { return nil }
        var posted: Moment?
        await work {
            var attachments: [Attachment] = []
            for file in files {
                attachments.append(try await burrow.attachFile(path: file.path, name: file.lastPathComponent, mime: "", progress: nil))
            }
            let moment = Moment(try await burrow.postMoment(text: text, attachments: attachments, audience: audience.burrow))
            self.keep(moment)
            posted = moment
        }
        return posted
    }

    public func comment(on moment: Moment, _ text: String) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let burrow = opened("comment"), let id = Self.bytes(hex: moment.id) else { return }
        await work {
            try await burrow.commentMoment(moment: id, text: text)
            if let me = self.me?.id { self.change(moment.id) { $0.comments.append(Moment.Comment(by: me, sent: Date(), text: text)) } }
        }
    }

    public func like(_ moment: Moment, _ liked: Bool) async {
        guard let burrow = opened("like"), let id = Self.bytes(hex: moment.id) else { return }
        await work {
            try await burrow.likeMoment(moment: id, liked: liked)
            if let me = self.me?.id {
                self.change(moment.id) { moment in
                    moment.likes.removeAll { $0 == me }
                    if liked { moment.likes.append(me) }
                }
            }
        }
    }

    public func deleteMoment(_ moment: Moment) async {
        guard moment.mine, let burrow = opened("deleteMoment"), let id = Self.bytes(hex: moment.id) else { return }
        await work {
            try await burrow.deleteMoment(moment: id)
            self.moments.removeAll { $0.id == moment.id }
        }
    }

    func momentChanged(_ info: MomentInfo) { keep(Moment(info)) }

    func momentDeleted(_ id: Data) {
        let hex = ChatMessage.hex(id)
        moments.removeAll { $0.id == hex }
    }

    private func change(_ id: String, _ body: (inout Moment) -> Void) {
        guard let i = moments.firstIndex(where: { $0.id == id }) else { return }
        body(&moments[i])
    }

    private func keep(_ moment: Moment) {
        var list = moments.filter { $0.id != moment.id }
        list.append(moment)
        moments = list.sorted(by: Self.newestFirst)
    }

    static func newestFirst(_ a: Moment, _ b: Moment) -> Bool { a.sent != b.sent ? a.sent > b.sent : a.id > b.id }
}
