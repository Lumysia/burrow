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

    func testTheKeeperChangesTheDeviceList() throws {
        let person = BurrowIdentity.generate()
        let phone = BurrowDevice.generate()
        let laptop = BurrowDevice.generate()
        let first = person.firstList(device: phone, label: "Phone")
        XCTAssertEqual(first.devices().map(\.label), ["Phone"])
        let renamed = try person.renameDevice(list: first, endpoint: phone.endpoint(), label: "Old phone")
        XCTAssertEqual(renamed.devices().map(\.label), ["Old phone"])
        XCTAssertGreaterThan(renamed.version(), first.version())
        XCTAssertThrowsError(try BurrowIdentity.generate().removeDevice(list: renamed, endpoint: laptop.endpoint()))
        XCTAssertEqual(try BurrowDeviceList.fromBytes(bytes: renamed.bytes()).person(), person.id())
    }

    func testRoomSecrets() async throws {
        XCTAssertEqual(newRoomSecret().count, 32)
        let secret = await roomSecret(topic: "kart", passphrase: "Blue Shell")
        let again = await roomSecret(topic: "kart", passphrase: "  blue   shell ")
        XCTAssertEqual(secret, again)
        XCTAssertNotEqual(secret, await roomSecret(topic: "golf", passphrase: "blue shell"))
    }
}
