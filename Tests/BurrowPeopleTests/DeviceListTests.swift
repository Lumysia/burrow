import BurrowCore
import Foundation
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

    @Test func aHandshakeAdmitsOnlyAListedDeviceWithItsListedKey() throws {
        let phoneKey = SigningKey.generate()
        let phone = ListedDevice(of: root.person, verifyingKey: phoneKey.verifyingKey)
        let list = try Wire.encode(try root.startChain(with: phone, at: 1_000))
        let peer = PeerDevice(person: root.person, device: phone.id)

        #expect(try book.admits(peer, signer: phoneKey.verifyingKey, credential: list))
        #expect(try !book.admits(peer, signer: SigningKey.generate().verifyingKey, credential: list))
        #expect(try !book.admits(PeerDevice(person: root.person, device: .random()), signer: phoneKey.verifyingKey, credential: list))
        #expect(try !book.admits(PeerDevice(person: .random(), device: phone.id), signer: phoneKey.verifyingKey, credential: list))
        #expect(try book.admits(peer, signer: phoneKey.verifyingKey, credential: Data([1, 2, 3])))
        let other = DeviceBook(store: try Store.inMemory(schemas: [DeviceBook.schema]))
        #expect(try !other.admits(peer, signer: phoneKey.verifyingKey, credential: Data([1, 2, 3])))
    }
}
