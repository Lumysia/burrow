import Foundation
import BurrowKit

extension Friends {
    public func findPerson(code: String) async -> FoundPerson? {
        guard let code = Self.friendCode(code) else { notice = .notACode; return nil }
        if code == me?.friendCode { notice = .ownInvite; return nil }
        await open()
        guard let burrow else { notice = .unreachable; return nil }
        do {
            let match = try await burrow.findByCode(code: code)
            if match.person == me?.id { notice = .ownInvite; return nil }
            if list.friends.contains(where: { $0.id == match.person }) { notice = .alreadyFriends; return nil }
            notice = nil
            return FoundPerson(person: match.person, name: match.name, preset: match.fields[look.fields.preset],
                               color: Look.background(match.fields[look.fields.color]) ?? Look.color(forKey: match.person), invite: match.invite)
        } catch {
            notice = Self.isNetwork(error) ? .unreachable : .codeNotFound
            return nil
        }
    }

    public nonisolated static func friendCode(_ typed: String) -> String? {
        let letters = typed.precomposedStringWithCompatibilityMapping.uppercased().compactMap { c -> Character? in
            switch c {
            case "I", "L": return "1"
            case "O": return "0"
            case "-", " ", "\u{2010}", "\u{2011}", "\u{2013}", "\u{2014}": return nil
            default: return c
            }
        }
        let alphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        guard letters.count == 16, letters.allSatisfy(alphabet.contains) else { return nil }
        let text = String(letters)
        return stride(from: 0, to: 16, by: 4).map { i in
            String(text[text.index(text.startIndex, offsetBy: i)..<text.index(text.startIndex, offsetBy: i + 4)])
        }.joined(separator: "-")
    }

    @discardableResult
    public func sendRequest(to found: FoundPerson) async -> Bool {
        await sendRequest(invite: found.invite)
    }
}
