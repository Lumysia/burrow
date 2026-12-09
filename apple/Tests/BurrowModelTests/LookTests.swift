import XCTest
@testable import BurrowModel

final class LookTests: XCTestCase {
    func testTheColourFieldTakesOnlyAColour() {
        XCTAssertEqual(Look.background("#a1b2c3"), "#A1B2C3")
        XCTAssertNil(Look.background("coral"))
        XCTAssertNil(Look.background("#12345"))
        XCTAssertNil(Look.background(nil))
    }

    func testAKeyAlwaysGetsTheSameColourAndPreset() {
        XCTAssertEqual(Look.color(forKey: "ana"), Look.color(forKey: "ana"))
        XCTAssertNotNil(Look.background(Look.color(forKey: "ana")))
        XCTAssertEqual(Look.animal(forKey: "ana"), Look.animal(forKey: "ana"))
        XCTAssertTrue(Look.defaultAnimals.map(\.name).contains(Look.animal(forKey: "bo")))
        XCTAssertEqual(Look.animal(forKey: "aaa2ixalonjnhvg57f7jofz673icy7jcapteyneumah3ia5xzbnwlwa"),
                       Look.defaultAnimals[Int(Look.seed("aaa2ixalonjnhvg57f7jofz673icy7jcapteyneumah3ia5xzbnwlwa") % 12)].name,
                       "the default animal comes from one list every app shares, not from the app's own picker")
    }

    func testAnyKnownPresetHasItsEmojiWhateverTheCase() {
        XCTAssertEqual(Look.test.emoji("moth"), "🦋")
        XCTAssertEqual(Look.test.emoji("Otter"), "🦦", "one every app knows though this one does not offer it")
        XCTAssertNil(Look.test.emoji("Dragon"))
    }

    func testANewDeviceGetsARingNoOtherWears() {
        let rings = Look.test.rings
        XCTAssertEqual(Look.test.ring(avoiding: []), rings[0])
        XCTAssertEqual(Look.test.ring(avoiding: [rings[0], nil]), rings[1])
        XCTAssertEqual(Look.test.ring(avoiding: rings + [rings[0]]), rings[1], "every one worn: the least worn")
    }

    func testDevicesWithoutARingAllGetDifferentOnes() {
        let rings = Look.test.rings
        let devices: [(device: String, added: UInt64, color: String?)] = [("ipad", 30, nil), ("mac", 10, rings[0]), ("iphone", 20, nil)]
        let plan = Look.test.rings(filling: devices)
        XCTAssertEqual(plan, ["iphone": rings[1], "ipad": rings[2]])
        XCTAssertEqual(Look.test.rings(filling: devices.reversed()), plan, "every device works out the same plan")
        XCTAssertEqual(Look.test.rings(filling: [("mac", 10, "#123456")]), [:])
    }
}
