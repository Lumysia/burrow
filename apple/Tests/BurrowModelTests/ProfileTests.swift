import BurrowKit
import XCTest
@testable import BurrowModel

@MainActor final class ProfileTests: XCTestCase {
    func testAFriendsLookComesFromTheirProfile() {
        XCTAssertEqual(Avatar(Profile(name: "Mio", picture: Data([0xab, 0x01]), fields: ["test.preset": "Crab"]), presetField: "test.preset"),
                       .picture("ab01"), "a picture wins over the preset")
        XCTAssertEqual(Avatar(Profile(name: "Mio", picture: nil, fields: ["test.preset": "Crab"]), presetField: "test.preset"), .preset("Crab"))
        XCTAssertNil(Avatar(Profile(name: "Mio", picture: nil, fields: [:]), presetField: "test.preset"), "no look: the app draws its own")
    }

    func testNotesGiveAFriendTheirNicknameAndFavourite() {
        let friends = Friends(showing: nil)
        var person = Person(id: "p1", username: "Mio")
        friends.apply(notes: ["test.nickname": "Mimi", "test.favorite": "1"], to: &person)
        XCTAssertEqual(person.displayName, "Mimi")
        XCTAssertTrue(person.favorite)
        friends.apply(notes: [:], to: &person)
        XCTAssertEqual(person.displayName, "Mio")
        XCTAssertFalse(person.favorite)
    }
}
