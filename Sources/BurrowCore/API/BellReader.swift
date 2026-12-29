import Foundation

public struct BellNotice: Hashable, Sendable {
    public let message: MessageID
    public let author: PersonID
    public let sentAt: Date
    public let content: MessageContent?
    public let isCut: Bool
    public let attachments: [String]
}

public struct BellReader: Hashable, Sendable, Codable {
    package let secrets: [Data]
    package let friends: [PersonID]

    package init(secrets: [Data], friends: [PersonID]) {
        self.secrets = secrets
        self.friends = friends
    }

    public func open(_ bell: Data) -> BellNotice? {
        for secret in secrets {
            for friend in friends {
                guard let letter = BellKey(of: secret, for: friend).open(bell) else { continue }
                return BellNotice(
                    message: MessageID(scope: letter.group.map(Scope.group) ?? .pair(friend), author: letter.author, sequence: letter.sequence),
                    author: friend, sentAt: Date(milliseconds: letter.time), content: letter.content, isCut: letter.isCut, attachments: letter.attachments
                )
            }
        }
        return nil
    }
}
