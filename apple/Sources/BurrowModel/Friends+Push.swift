import Foundation
import BurrowKit

public struct PushChoice: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case ntfy, unifiedPush, gotify, webhook }

    public var kind: Kind
    public var url: String
    public var token: String?

    public init(kind: Kind, url: String, token: String? = nil) {
        self.kind = kind
        self.url = url
        self.token = token
    }

    public static func ntfy(server: String = "https://ntfy.sh") -> PushChoice {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        let topic = String((0..<26).map { _ in alphabet.randomElement()! })
        return PushChoice(kind: .ntfy, url: server.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/burrow-" + topic)
    }

    var burrow: PushTarget {
        switch kind {
        case .ntfy: .ntfy(url: url)
        case .unifiedPush: .unifiedPush(url: url)
        case .gotify: .gotify(url: url, token: token ?? "")
        case .webhook: .webhook(url: url)
        }
    }
}

extension Friends {
    var pushKey: String { "burrow.push." + folder.lastPathComponent }

    func loadPush() {
        push = defaults.data(forKey: pushKey).flatMap { try? JSONDecoder().decode([PushChoice].self, from: $0) } ?? []
    }

    @discardableResult
    public func setPush(_ choices: [PushChoice]) async -> Bool {
        guard let burrow = opened("setPush") else { return false }
        var done = false
        await work {
            try await burrow.setPush(targets: choices.map(\.burrow))
            self.defaults.set(try JSONEncoder().encode(choices), forKey: self.pushKey)
            self.push = choices
            done = true
        }
        return done
    }
}
