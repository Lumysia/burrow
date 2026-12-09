import XCTest
import BurrowKit
@testable import BurrowModel

@MainActor
final class HistorySyncTests: XCTestCase {
    func testANewDeviceSeesHowMuchHistoryIsLeft() {
        let friends = Friends(showing: Person(id: "me", username: "Me"))
        friends.handle(.syncing(device: "a", conversations: 0, messages: 0))
        XCTAssertNil(friends.historySync, "a device already in step brings nothing")
        friends.handle(.syncing(device: "a", conversations: 2, messages: 10))
        friends.handle(.syncing(device: "b", conversations: 2, messages: 8))
        XCTAssertEqual(friends.historySync, HistorySync(expected: 10, received: 0, conversations: 2), "two devices offering the same history count once")
        friends.handle(.history(person: "ana", added: 4))
        XCTAssertEqual(friends.historySync?.fraction ?? 0, 0.4, accuracy: 0.001)
        friends.handle(.history(person: "bo", added: 6))
        XCTAssertNil(friends.historySync, "all of it arrived")
    }
}
