import XCTest
import BurrowKit
@testable import BurrowModel

final class MomentTests: XCTestCase {
    func testAMomentReadsInWithCommentsInOrder() {
        let info = MomentInfo(moment: Data([0xab, 0x01]), owner: "ana", mine: false, sent: 1_765_000_000_000, text: "sunset",
                              attachments: [Attachment(hash: Data([9]), key: Data([8]), size: 3, name: "a.jpg", mime: "image/jpeg")],
                              group: nil,
                              comments: [MomentComment(by: "bo", sent: 1_765_000_120_000, text: "second"),
                                         MomentComment(by: "cy", sent: 1_765_000_060_000, text: "first")],
                              likes: ["bo"])
        let moment = Moment(info)
        XCTAssertEqual(moment.id, "ab01")
        XCTAssertEqual(moment.sent, Date(timeIntervalSince1970: 1_765_000_000))
        XCTAssertEqual(moment.comments.map(\.text), ["first", "second"])
        XCTAssertTrue(moment.liked(by: "bo"))
        XCTAssertFalse(moment.liked(by: nil))
        XCTAssertEqual(moment.attachments.first?.name, "a.jpg")
    }

    func testNewerMomentsComeFirst() {
        let old = Moment(id: "a", owner: "x", mine: false, sent: Date(timeIntervalSince1970: 1), text: "")
        let new = Moment(id: "b", owner: "x", mine: false, sent: Date(timeIntervalSince1970: 2), text: "")
        XCTAssertEqual([old, new].sorted(by: Friends.newestFirst).map(\.id), ["b", "a"])
    }

    func testANtfyTargetGetsItsOwnTopic() {
        let one = PushChoice.ntfy(server: "https://ntfy.example.org/"), two = PushChoice.ntfy(server: "https://ntfy.example.org")
        XCTAssertTrue(one.url.hasPrefix("https://ntfy.example.org/burrow-"))
        XCTAssertNotEqual(one.url, two.url)
        XCTAssertEqual(one.kind, .ntfy)
    }
}
