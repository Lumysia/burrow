import XCTest
@testable import BurrowKit

final class BurrowKitTests: XCTestCase {
    func testAPlayerKeepsTheirKeyAndCode() throws {
        let player = BurrowPlayer.generate()
        let again = try BurrowPlayer.fromSecret(secret: player.secret())
        XCTAssertEqual(again.id(), player.id())
        XCTAssertEqual(again.friendCode(), player.friendCode())
        XCTAssertEqual(invitePlayer(link: player.invite()), player.id())
        XCTAssertEqual(try playerFriendCode(id: player.id()), player.friendCode())
    }
}
