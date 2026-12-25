import BurrowCore
import Foundation
import GRDB
import Testing
@testable import BurrowSync

@Suite struct RecordTests {
    let settings = LatestRecords<String, String>("settings", readers: .own, maximumBytes: 1024)
    let blocked = RecordSet<String>("blocked", readers: .own, maximumBytes: 256)
    let achievements = GrowingSet<String>("achievements", readers: .ownAndFriends, maximumBytes: 256)
    let playTime = PerDeviceRecords<UInt64>("play time", readers: .own, maximumBytes: 64)
    let delivered = MaximumRecords<String>("delivered", readers: .own, maximumBytes: 64)

    var kinds: [any DataKind] { [settings, blocked, achievements, playTime, delivered] }

    func pair() async throws -> (World, Device, Device) {
        let world = World()
        let person = world.person()
        let phone = try await world.device(of: person)
        let laptop = try await world.device(of: person)
        try await phone.data.register(kinds)
        try await laptop.data.register(kinds)
        return (world, phone, laptop)
    }

    @Test func everyRuleReachesAnotherDeviceAndWakesWatchers() async throws {
        let (_, phone, laptop) = try await pair()
        let watched = Task { () -> [String: String] in
            for await values in laptop.data.changes(in: settings) where values["theme"] == "dark" { return values }
            return [:]
        }
        try await phone.data.set("dark", for: "theme", in: settings)
        try await phone.data.insert("someone", into: blocked)
        try await phone.data.insert("first win", into: achievements)
        try await phone.data.set(90, in: playTime)
        try await phone.data.raise("chat 1", to: 7, in: delivered)
        try await laptop.data.set(30, in: playTime)
        await laptop.engine.catchUp()
        #expect(await watched.value == ["theme": "dark"])
        #expect(try await eventually { try await laptop.data.values(in: delivered) == ["chat 1": 7] })
        #expect(try await laptop.data.elements(in: blocked) == ["someone"])
        #expect(try await laptop.data.elements(in: achievements) == ["first win"])
        #expect(try await eventually { try await phone.data.values(in: playTime).count == 2 })
        #expect(try await laptop.data.values(in: playTime) == phone.data.values(in: playTime))
    }

    @Test func aChangeMadeAfterSeeingAnotherWinsWhateverTheClocksSay() async throws {
        let (world, phone, laptop) = try await pair()
        world.setSkew(phone, days: 10)
        try await phone.data.set("from the future", for: "name", in: settings)
        await laptop.engine.catchUp()
        #expect(try await eventually { try await laptop.data.values(in: settings)["name"] == "from the future" })
        try await laptop.data.set("seen and replaced", for: "name", in: settings)
        #expect(try await eventually { try await phone.data.values(in: settings)["name"] == "seen and replaced" })
    }

    @Test func concurrentChangesSettleTheSameWayOnEveryDevice() async throws {
        let (world, phone, laptop) = try await pair()
        await phone.setOnline(false)
        try await phone.data.set("phone", for: "name", in: settings)
        world.advance(days: 0.001)
        try await laptop.data.set("laptop", for: "name", in: settings)
        await phone.setOnline(true)
        #expect(try await eventually {
            let first = try await phone.data.values(in: settings)
            let second = try await laptop.data.values(in: settings)
            return first == second && first["name"] == "laptop"
        })
    }

    @Test func aRemovedElementStaysRemovedAfterWeeksOfflineAndAConcurrentAddWins() async throws {
        let (world, phone, laptop) = try await pair()
        try await phone.data.insert("pest", into: blocked)
        try await phone.data.insert("friend", into: blocked)
        await laptop.engine.catchUp()
        #expect(try await eventually { try await laptop.data.elements(in: blocked) == ["pest", "friend"] })
        await laptop.setOnline(false)
        try await phone.data.remove("pest", from: blocked)
        try await phone.data.remove("friend", from: blocked)
        world.advance(days: 21)
        try await laptop.data.insert("friend", into: blocked)
        await laptop.setOnline(true)
        #expect(try await eventually {
            let first = try await phone.data.elements(in: blocked)
            let second = try await laptop.data.elements(in: blocked)
            return first == ["friend"] && second == ["friend"]
        })
    }

    @Test func anAppUpdateMayGrowLimitsAndReadersButNotNarrowThemOrChangeTheRule() async throws {
        let world = World()
        let phone = try await world.device(of: world.person())
        try await phone.data.register([settings])
        await #expect(throws: BurrowError.invalid) {
            try await phone.data.register([LatestRecords<String, String>("settings", readers: .own, maximumBytes: 2048)])
        }
        try await phone.data.set("dark", for: "theme", in: settings)
        let updated = try await phone.restarted()
        let grown = LatestRecords<String, String>("settings", readers: .own, maximumBytes: 4096)
        try await updated.data.register([grown])
        #expect(try await updated.data.values(in: grown) == ["theme": "dark"])
        let changed = try await updated.restarted()
        await #expect(throws: BurrowError.invalid) { try await changed.data.register([RecordSet<String>("settings", readers: .own, maximumBytes: 64)]) }
        let shared = LatestRecords<String, String>("settings", readers: .ownAndFriends, maximumBytes: 4096)
        try await changed.data.register([shared])
        #expect(try await changed.data.values(in: shared) == ["theme": "dark"])
        let narrowed = try await changed.restarted()
        await #expect(throws: BurrowError.invalid) { try await narrowed.data.register([grown]) }
        await #expect(throws: BurrowError.invalid) { try await changed.data.register([StatusKind<String>("mood", readers: .ownFriendsAndGroups, expiry: .seconds(60), maximumBytes: 64)]) }
        await #expect(throws: BurrowError.unregisteredKind("other")) {
            try await changed.data.set("x", for: "y", in: LatestRecords<String, String>("other", readers: .own, maximumBytes: 64))
        }
    }

    @Test func twoDevicesRemovingTheSameItemsLeaveNoMarkersBehind() async throws {
        let (_, phone, laptop) = try await pair()
        let items = (0..<10).map { "item \($0)" }
        for item in items { try await phone.data.insert(item, into: blocked) }
        try await laptop.deliver(phone.held(in: .own(phone.peer.person)))
        for item in items {
            try await phone.data.remove(item, from: blocked)
            try await laptop.data.remove(item, from: blocked)
        }
        try await laptop.deliver(phone.held(in: .own(phone.peer.person)))
        try await phone.deliver(laptop.held(in: .own(phone.peer.person)))
        for device in [phone, laptop] {
            #expect(try await device.data.elements(in: blocked).isEmpty)
            #expect(try await device.engine.database { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_superseded") } == 0)
        }
    }
}
