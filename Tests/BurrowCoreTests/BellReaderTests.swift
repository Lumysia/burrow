@testable import BurrowCore
import Foundation
import Testing

struct BellReaderTests {
    let secret = Randomness.bytes(32), friend = PersonID.random(), device = DeviceID.random()

    @Test(arguments: [0, 1, 700, 2700, 2850, 16_000])
    func everyBellHasOneSizeAndTheTextIsCutAtACharacter(_ count: Int) throws {
        let text = String(repeating: "👩‍👩‍👧", count: count / 18) + String(repeating: "a", count: count % 18)
        let bell = try #require(BellKey(of: secret, for: friend).seal(letter(.text(text), attachments: Array(repeating: "image/heic", count: 3))))
        #expect(bell.count == 2880)
        let notice = try #require(BellReader(secrets: [secret], friends: [.random(), friend]).open(bell))
        guard case .text(let read) = notice.content else { Issue.record("no text"); return }
        #expect(text.hasPrefix(read))
        #expect(notice.isCut == (read != text))
        #expect(notice.isCut == (count > 2700))
        #expect(!notice.isCut || read.utf8.count > 2500)
        #expect(notice.attachments == ["image/heic", "image/heic", "image/heic"])
        #expect(notice.author == friend)
        #expect(notice.message == MessageID(scope: .pair(friend), author: device, sequence: 7))
    }

    @Test func anAppMessageTooLargeForABellComesWithoutItsContent() throws {
        for (count, isWhole) in [(1000, true), (4000, false)] {
            let content = MessageContent.app(AppPayload(kind: "test.card", version: 1, bytes: Randomness.bytes(count)))
            let bell = try #require(BellKey(of: secret, for: friend).seal(letter(content, attachments: Array(repeating: String(repeating: "x", count: 5000), count: 40))))
            let notice = try #require(BellReader(secrets: [secret], friends: [friend]).open(bell))
            #expect(notice.content == (isWhole ? content : nil))
            #expect(notice.isCut == !isWhole)
        }
    }

    @Test func onlyAListedFriendsBellUnderAHeldSecretOpens() throws {
        let bell = try #require(BellKey(of: secret, for: friend).seal(letter(.text("hello"), attachments: [])))
        #expect(BellReader(secrets: [Randomness.bytes(32), secret], friends: [friend]).open(bell) != nil)
        #expect(BellReader(secrets: [secret], friends: [.random()]).open(bell) == nil)
        #expect(BellReader(secrets: [Randomness.bytes(32)], friends: [friend]).open(bell) == nil)
        #expect(BellReader(secrets: [secret], friends: [friend]).open(bell.dropLast()) == nil)
    }

    private func letter(_ content: MessageContent, attachments: [String]) -> BellLetter {
        BellLetter(group: nil, author: device, sequence: 7, time: 1_800_000_000_000, content: content, attachments: attachments)
    }
}
