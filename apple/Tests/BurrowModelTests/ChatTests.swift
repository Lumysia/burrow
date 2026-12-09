import XCTest
import BurrowKit
@testable import BurrowModel

final class ChatTests: XCTestCase {
    func testADeletedMessageShowsNothingAndAnEditedOneSaysSo() {
        func entry(mine: Bool, edited: UInt64?, retracted: Bool) -> InboxEntry {
            InboxEntry(seq: 1, id: Data([1, 2]), kind: .direct, author: "a", mine: mine, sent: 1_700_000_000_000, received: 1_700_000_000_000,
                       text: "hi", replyTo: nil, attachments: [Attachment(hash: Data([9]), key: Data([8]), size: 3, name: "a.png", mime: "image/png")],
                       delivered: true, edited: edited, retracted: retracted, held: false)
        }
        let gone = ChatMessage(entry(mine: true, edited: nil, retracted: true))
        XCTAssertTrue(gone.retracted)
        XCTAssertEqual(gone.text, "")
        XCTAssertTrue(gone.attachments.isEmpty)
        XCTAssertFalse(gone.canChange)
        let changed = ChatMessage(entry(mine: true, edited: 1_700_000_060_000, retracted: false))
        XCTAssertEqual(changed.edited, Date(timeIntervalSince1970: 1_700_000_060))
        XCTAssertTrue(changed.canChange)
        XCTAssertFalse(ChatMessage(entry(mine: false, edited: nil, retracted: false)).canChange, "only the author changes a message")
    }

    func testAReplyNamesTheMessageItAnswers() {
        let entry = InboxEntry(seq: 2, id: Data([3]), kind: .direct, author: "a", mine: false, sent: 1_700_000_000_000, received: 1_700_000_000_000,
                               text: "yes", replyTo: Data([0x0a, 0xff]), attachments: [], delivered: true, edited: nil, retracted: false, held: false)
        XCTAssertEqual(ChatMessage(entry).replyTo, "0aff")
    }

    func testReadByCountsWhoReadAMessage() {
        let message = ChatMessage(id: "m", seq: 5, author: "me", mine: true, sent: Date(), text: "hi")
        let chat = ChatConversation(person: "group-1", unread: 0, last: nil, muted: false, readBy: ["ana": 7, "bo": 4, "cy": 5])
        XCTAssertEqual(chat.readers(of: message), ["ana", "cy"])
        XCTAssertEqual(ChatConversation(person: "ana", unread: 0, last: nil, muted: false).readers(of: message), [])
    }

    func testAMessageFilledInLaterSitsWhereItWasSent() {
        let new = ChatMessage(id: "new", seq: 1, author: "a", mine: false, sent: Date(timeIntervalSince1970: 200), text: "new")
        let old = ChatMessage(id: "old", seq: 2, author: "a", mine: true, sent: Date(timeIntervalSince1970: 100), text: "old")
        let same = ChatMessage(id: "same", seq: 3, author: "a", mine: true, sent: Date(timeIntervalSince1970: 200), text: "same")
        XCTAssertEqual([new, same, old].sorted(by: ChatMessage.inOrder).map(\.id), ["old", "new", "same"])
    }

    func testStampsReadInMillisecondsOrSeconds() {
        XCTAssertEqual(Date(stamp: 1_765_000_000_000), Date(timeIntervalSince1970: 1_765_000_000))
        XCTAssertEqual(Date(stamp: 1_765_000_000), Date(timeIntervalSince1970: 1_765_000_000))
    }

    func testAPictureKeepsItsKindAndExtension() {
        let shot = ChatAttachment(hash: [0xab, 0x01], size: 10, name: "2026-12-07 shot.PNG", mime: "image/png")
        XCTAssertTrue(shot.isImage)
        XCTAssertEqual(shot.id, "ab01")
        XCTAssertEqual(Friends.fileExtension(shot), "png")
        XCTAssertEqual(Friends.fileExtension(ChatAttachment(hash: [1], size: 1, name: "noext", mime: "image/jpeg")), "jpg")
        XCTAssertEqual(Friends.mime(of: URL(fileURLWithPath: "/a/b.JPG")), "image/jpeg")
    }

    func testANetworkFailureIsKnownByItsKindNotItsWords() {
        XCTAssertTrue(Friends.isNetwork(BurrowError.Network(message: "anything at all")))
        XCTAssertTrue(Friends.isNetwork(URLError(.timedOut)))
        XCTAssertFalse(Friends.isNetwork(BurrowError.Inner(message: "connection timed out, unreachable")), "words alone say nothing")
        XCTAssertFalse(Friends.isNetwork(BurrowError.Key(message: "bad key")))
        XCTAssertEqual(Notice.of(BurrowError.TheyNeedUpdate(message: "older")), .theyNeedUpdate)
        XCTAssertEqual(Notice.of(BurrowError.WeNeedUpdate(message: "newer")), .weNeedUpdate)
        XCTAssertEqual(Notice.of(BurrowError.Inner(message: "full")), .failed("full"))
    }
}
