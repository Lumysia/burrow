import XCTest
@testable import BurrowKit

final class BurrowKitTests: XCTestCase {
    func testAPersonKeepsTheirIdentityAndCode() throws {
        let person = BurrowIdentity.generate()
        let again = try BurrowIdentity.fromRoot(root: person.root())
        XCTAssertEqual(again.id(), person.id())
        XCTAssertEqual(try BurrowIdentity.fromRecoveryPhrase(phrase: person.recoveryPhrase()).id(), person.id())
        XCTAssertEqual(try personFriendCode(id: person.id()), person.friendCode())
    }

    func testAnInviteNamesThePersonAndTheirDevice() throws {
        let person = BurrowIdentity.generate()
        let device = BurrowDevice.generate()
        XCTAssertEqual(try BurrowDevice.fromSecret(secret: device.secret()).endpoint(), device.endpoint())
        let invite = readInvite(link: person.invite(scheme: "burrow-test", device: device))
        XCTAssertEqual(invite?.person, person.id())
        XCTAssertEqual(invite?.device, device.endpoint())
    }
}
