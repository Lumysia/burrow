import BurrowCore
import Foundation
import GRDB
import Testing
@testable import BurrowPeople

struct DeviceListTests {
    let root = RootKey.generate()
    let book = DeviceBook(store: try! Store.inMemory(schemas: [DeviceBook.schema]))

    func device() -> ListedDevice {
        ListedDevice(of: root.person, verifyingKey: SigningKey.generate().verifyingKey)
    }

    @Test func aListVerifiesOnlyUnderItsOwnRoot() throws {
        let phone = device()
        let list = try root.startChain(with: phone, at: 1_000)
        #expect(list.verified()?.devices == [phone])
        #expect(list.verified()?.person == root.person)
        #expect(RootKey(root.phrase).person == root.person)
        #expect(root.phrase.person == root.person)

        let stranger = RootKey.generate()
        let forged = SignedDeviceList(body: list.body, root: stranger.verifyingKey, signature: stranger.signer.sign(list.body, for: .deviceList))
        #expect(forged.verified() == nil)
        let tampered = SignedDeviceList(body: list.body + Data([0]), root: list.root, signature: list.signature)
        #expect(tampered.verified() == nil)
        let decoded = try #require(SignedDeviceList.decode(Wire.encode(list)))
        #expect(decoded.verified() != nil)
    }

    @Test func malformedListsCannotBeSigned() throws {
        let phone = device()
        let tooMany = (0...Limits.devices).map { _ in device() }
        let someoneElses = ListedDevice(of: .random(), verifyingKey: phone.verifyingKey)
        let shapes = [
            DeviceListing(person: root.person, chain: 1, version: 1, previous: nil, issued: 1, keeper: phone.id, devices: []),
            DeviceListing(person: root.person, chain: 1, version: 1, previous: nil, issued: 1, keeper: tooMany[0].id, devices: tooMany),
            DeviceListing(person: root.person, chain: 1, version: 1, previous: nil, issued: 1, keeper: phone.id, devices: [phone, phone]),
            DeviceListing(person: root.person, chain: 1, version: 1, previous: nil, issued: 1, keeper: DeviceID.random(), devices: [phone]),
            DeviceListing(person: root.person, chain: 1, version: 2, previous: nil, issued: 1, keeper: phone.id, devices: [phone]),
            DeviceListing(person: root.person, chain: 5, version: 1, previous: nil, issued: 4, keeper: phone.id, devices: [phone]),
            DeviceListing(person: PersonID.random(), chain: 1, version: 1, previous: nil, issued: 1, keeper: phone.id, devices: [phone]),
            DeviceListing(person: root.person, chain: 1, version: 1, previous: nil, issued: 1, keeper: someoneElses.id, devices: [someoneElses]),
        ]
        for shape in shapes {
            #expect(throws: BurrowError.invalid) { try SignedDeviceList(shape, signedBy: root) }
        }
    }

    @Test func onlyTheNewestStrangersAreRemembered() throws {
        func stranger() throws -> SignedDeviceList {
            let root = RootKey.generate()
            return try root.startChain(with: ListedDevice(of: root.person, verifyingKey: SigningKey.generate().verifyingKey), at: 1_000)
        }
        let lists = try (0..<DeviceBook.strangers + 3).map { _ in try stranger() }
        for list in lists { _ = try book.learn(list) }
        let people = try lists.map { try #require($0.verified()).person }
        let writer = try #require(lists[1].listing).keeper
        try book.forgetStrangers(except: [people[0]], authors: [writer])
        #expect(try people.prefix(4).map { try book.isKnown($0) } == [true, true, false, true])
        #expect(try book.isKnown(#require(people.last)))
        #expect(try book.owner(of: #require(lists[2].listing).keeper) == nil)
    }

    @Test func aPersonsPastListsAndDevicesAreBounded() throws {
        let phone = device()
        var list = try root.startChain(with: phone, at: 1_000)
        _ = try book.learn(list)
        var taken = 1
        var time: UInt64 = 1_000
        while taken < DeviceBook.devicesPerPerson {
            let others = (0..<min(Limits.devices - 1, DeviceBook.devicesPerPerson - taken)).map { _ in device() }
            time += 1
            list = try root.list(after: list, keeper: phone.id, devices: [phone] + others, at: time)
            #expect(try book.learn(list) == .updated(#require(list.verified())))
            taken += others.count
        }
        let over = try root.list(after: list, keeper: phone.id, devices: [phone, device()], at: time + 1)
        #expect(try book.learn(over) == .rejected)
        for _ in 0..<DeviceBook.listsPerPerson {
            time += 1
            list = try root.list(after: list, keeper: phone.id, devices: [phone], at: time)
            _ = try book.learn(list)
        }
        #expect(try book.store.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM people_seen") } == DeviceBook.listsPerPerson)
        #expect(try book.devices(of: root.person).count == DeviceBook.devicesPerPerson)
    }

    @Test func aNewerVersionIsTakenWithoutTheOnesBetween() throws {
        let phone = device(), laptop = device(), tablet = device()
        let first = try root.startChain(with: phone, at: 1_000)
        let second = try root.list(after: first, keeper: phone.id, devices: [phone, laptop], at: 2_000)
        let third = try root.list(after: second, keeper: laptop.id, devices: [laptop, tablet], at: 3_000)

        #expect(try book.learn(first) == .updated(try #require(first.verified())))
        #expect(try book.learn(third) == .updated(try #require(third.verified())))
        #expect(try book.learn(second) == .unchanged)
        #expect(try book.learn(third) == .unchanged)
        #expect(try book.listing(of: root.person)?.keeper == laptop.id)
        let known = try book.devices(of: root.person)
        #expect(Set(known.map(\.device)) == [phone, laptop, tablet])
        #expect(Set(known.filter(\.isListed).map(\.device.id)) == [laptop.id, tablet.id])
    }

    @Test func twoListsUnderOneNumberAreAConflictThatHoldsTheCurrentList() throws {
        let phone = device(), laptop = device(), tablet = device()
        let first = try root.startChain(with: phone, at: 1_000)
        let mine = try root.list(after: first, keeper: phone.id, devices: [phone, laptop], at: 2_000)
        let theirs = try root.list(after: first, keeper: phone.id, devices: [phone, tablet], at: 2_000)
        _ = try book.learn(first)
        _ = try book.learn(mine)
        #expect(try book.learn(theirs) == .conflicting(root.person))
        #expect(try book.isConflicting(root.person))
        #expect(try book.rival(of: root.person) == theirs)

        let later = try root.list(after: mine, keeper: phone.id, devices: [phone], at: 3_000)
        #expect(try book.learn(later) == .conflicting(root.person))
        #expect(try book.listing(of: root.person)?.version == 2)
    }

    @Test func aListThatSkipsAheadStillShowsAForkAgainstWhatWasSeen() throws {
        let phone = device(), laptop = device()
        let first = try root.startChain(with: phone, at: 1_000)
        let second = try root.list(after: first, keeper: phone.id, devices: [phone, laptop], at: 2_000)
        let otherSecond = try root.list(after: first, keeper: phone.id, devices: [phone], at: 2_500)
        let third = try root.list(after: otherSecond, keeper: phone.id, devices: [phone], at: 3_000)
        _ = try book.learn(first)
        _ = try book.learn(second)
        #expect(try book.learn(third) == .conflicting(root.person))
    }

    @Test func aFreshStartReplacesTheOldChainOnlyWhenItStartedAfterIt() throws {
        let phone = device(), laptop = device(), fresh = device()
        let first = try root.startChain(with: phone, at: 1_000)
        let second = try root.list(after: first, keeper: phone.id, devices: [phone, laptop], at: 2_000)
        _ = try book.learn(first)
        _ = try book.learn(second)

        let tooEarly = try root.startChain(with: fresh, at: 1_500)
        let otherBook = DeviceBook(store: try Store.inMemory(schemas: [DeviceBook.schema]))
        _ = try otherBook.learn(second)
        #expect(try otherBook.learn(tooEarly) == .conflicting(root.person))

        let restart = try root.startChain(with: fresh, at: 5_000)
        #expect(try book.learn(restart) == .updated(try #require(restart.verified())))
        #expect(try book.learn(first) == .unchanged)
        let known = try book.devices(of: root.person)
        #expect(Set(known.filter(\.isListed).map(\.device.id)) == [fresh.id])
        #expect(Set(known.filter { !$0.isListed }.map(\.device.id)) == [phone.id, laptop.id])

        let stolen = try root.list(after: second, keeper: phone.id, devices: [phone], at: 6_000)
        #expect(try book.learn(stolen) == .conflicting(root.person))
    }
}
