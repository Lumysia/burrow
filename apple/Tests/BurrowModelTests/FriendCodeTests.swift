import XCTest
@testable import BurrowModel

final class FriendCodeTests: XCTestCase {
    func testATypedCodeIsReadTheWayItIsMeant() {
        XCTAssertEqual(Friends.friendCode("abcd-efgh-jkmn-pqrs"), "ABCD-EFGH-JKMN-PQRS")
        XCTAssertEqual(Friends.friendCode(" abcd efgh jkmn pqrs "), "ABCD-EFGH-JKMN-PQRS")
        XCTAssertEqual(Friends.friendCode("OIL0-0000-0000-0000"), "0110-0000-0000-0000", "O reads as 0, I and L as 1")
        XCTAssertEqual(Friends.friendCode("ａｂｃｄ－ｅｆｇｈ　ＪＫＭＮ－ＰＱＲＳ"), "ABCD-EFGH-JKMN-PQRS", "typed with a full-width keyboard")
        XCTAssertNil(Friends.friendCode("ABCD-EFGH-JKMN"), "too short")
        XCTAssertNil(Friends.friendCode("ABCD-EFGH-JKMN-PQRU"), "U is not in the alphabet")
        XCTAssertNil(Friends.friendCode("4821-0937-5512"), "an old twelve-digit code")
    }
}
