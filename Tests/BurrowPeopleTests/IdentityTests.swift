import BurrowCore
import Foundation
import Testing
@testable import BurrowPeople
@testable import BurrowSync

struct IdentityTests {
    let world = PeopleWorld()

    func area(_ node: PeopleWorld.Node) -> PeopleArea {
        PeopleArea(people: node.people, network: node.network)
    }

    @Test func bothPeopleSeeTheSameSafetyCode() async throws {
        let mine = try await world.founder(named: "Mac")
        let theirs = try await world.founder(named: "Friend's phone")
        let seenByMe = try await area(mine).safetyCode(with: theirs.peer.person)
        let seenByThem = try await area(theirs).safetyCode(with: mine.peer.person)
        #expect(seenByMe == seenByThem)
        #expect(seenByMe.words.count == 8)
        await #expect(throws: BurrowError.invalid) { try await area(mine).safetyCode(with: mine.peer.person) }
    }

    @Test func confirmingInPersonKeepsTheListTheirDeviceShowed() async throws {
        let mine = try await world.founder(named: "Mac")
        let root = RootKey.generate()
        let laptop = ListedDevice(of: root.person, verifyingKey: SigningKey.generate().verifyingKey)
        let phoneKey = SigningKey.generate()
        let phone = ListedDevice(of: root.person, verifyingKey: phoneKey.verifyingKey)
        let first = try root.startChain(with: laptop, at: world.now)
        let keptByLaptop = try root.list(after: first, keeper: laptop.id, devices: [laptop], at: world.now + 1)
        let signedOnPhone = try root.list(after: first, keeper: laptop.id, devices: [laptop, phone], at: world.now + 2)
        try await mine.people.learn(first)
        try await mine.people.learn(keptByLaptop)
        try await mine.people.learn(signedOnPhone)
        #expect(try await mine.people.identity(of: root.person) == .conflicting)

        let shown = try Wire.encode(signedOnPhone)
        _ = await mine.people.admits(PeerDevice(person: root.person, device: phone.id), signer: phoneKey.verifyingKey, credential: shown)
        try await area(mine).confirmIdentity(of: root.person)
        #expect(try await mine.people.identity(of: root.person) == .trusted)
        #expect(try mine.people.book.listing(of: root.person)?.device(phone.id) != nil)
    }

    @Test func aDeviceThatSignsTwoEntriesUnderOneNumberIsReported() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        try await world.meet([mac, phone])
        let scope = LogScope.own(mac.peer.person)
        #expect(try await eventually { try await mac.engine.positions(of: phone.peer.device)[scope] ?? 0 >= 2 })
        let twin = EntryBody(scope: scope, author: phone.peer.device, sequence: 1, previous: nil, basis: nil, time: HybridTime(milliseconds: world.now, counter: 0, device: phone.peer.device), content: .message(AppPayload(kind: "twin", version: 1, bytes: Data())))
        _ = await mac.engine.receive([try SignedEntry(twin, signedBy: phone.people.signer)])

        var events = mac.events.makeAsyncIterator()
        try await mac.people.upkeep()
        var forked: PeerDevice?
        while forked == nil, let event = await events.next() {
            if case .deviceForked(let peer) = event { forked = peer }
        }
        #expect(forked == phone.peer)
        #expect(await MainActor.run { mac.devices.forked } == [phone.peer.device])
    }

    @Test func aNewRootMovesMyDevicesAndAsksFriendsToCheck() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        try await world.meet([mac, phone])
        let friend = try await world.founder(named: "Friend's phone")
        let macList = try Wire.encode(try await mac.list())
        _ = await friend.people.admits(mac.peer, signer: mac.people.signer.verifyingKey, credential: macList)

        let oldRoot = try #require(await mac.people.root)
        let phrase = try await area(mac).replaceRootKey()
        let newPerson = RootKey(phrase).person
        #expect(newPerson != mac.peer.person)
        #expect(try await eventually { (try? LocalPerson.load(from: phone.people.book.store, secrets: phone.secrets))?.peer.person == newPerson })
        #expect(try LocalPerson.load(from: mac.people.book.store, secrets: mac.secrets)?.root?.person == newPerson)

        let held = try await mac.engine.database { db in try db.entries(.own(mac.peer.person), mac.peer.device, after: 0, through: try db.log(.own(mac.peer.person), mac.peer.device).contiguous) }
        let message = try #require(held.compactMap { entry -> LoggedMessage? in
            guard let body = entry.decoded(), case .message(let payload) = body.content, payload.kind == PeopleKinds.rootChange.name else { return nil }
            return LoggedMessage(scope: body.scope, dot: body.dot, author: mac.peer.person, time: body.time, basis: body.basis, payload: payload, arrival: .live)
        }.first)
        let change = try Wire.decode(SignedRootChange.self, from: message.payload.bytes, limit: 1 << 17)
        await friend.people.takeRootChange(change, message)
        #expect(try await friend.people.identity(of: mac.peer.person) == .changed(to: newPerson))
        try await area(friend).confirmIdentity(of: mac.peer.person)
        #expect(try await friend.people.identity(of: mac.peer.person) == .trusted)

        let thief = RootKey.generate()
        let thiefList = try thief.startChain(with: ListedDevice(of: thief.person, verifyingKey: SigningKey.generate().verifyingKey), at: world.now)
        await friend.people.takeRootChange(try SignedRootChange(from: oldRoot, to: thief, list: thiefList, at: world.now), message)
        #expect(try await friend.people.identity(of: mac.peer.person) == .conflicting)
    }

    @Test func onlyALoneKeeperOrAnOrdinaryDeviceForgetsItself() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        await #expect(throws: BurrowError.notAllowed) { _ = try await area(mac).forgetThisDevice() }
        _ = try await area(phone).forgetThisDevice()
        #expect(try phone.secrets.read(LocalPerson.deviceSecret) == nil)
        #expect(try mac.secrets.read(LocalPerson.rootSecret) != nil)
    }

    @Test func aDeviceThatLeavesIsRemovedFromTheListByTheKeeper() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        let tablet = try await world.joining(mac, named: "Tablet")
        let told = try await area(phone).forgetThisDevice()
        #expect(told)
        #expect(try await eventually { try await mac.list().listing?.device(phone.peer.device) == nil })
        #expect(try await mac.list().listing?.device(tablet.peer.device) != nil)
        #expect(try mac.secrets.read(LocalPerson.rootSecret) != nil)
    }

    @Test func aDeviceStillLeavesWhenTheKeeperCannotBeReached() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        await world.network.setOnline(false, mac.peer)
        await phone.people.waitForKeeperOnLeaving(for: .milliseconds(300))
        let told = try await area(phone).forgetThisDevice()
        #expect(!told)
        #expect(try phone.secrets.read(LocalPerson.deviceSecret) == nil)
        #expect(try await mac.list().listing?.device(phone.peer.device) != nil)
    }

    @Test func aLoneKeeperLeavesWithNobodyToTell() async throws {
        let mac = try await world.founder(named: "Mac")
        #expect(try await area(mac).forgetThisDevice())
    }

    @Test func aLeavingDeviceAndANewDeviceAddedAtOnceDoNotForkTheKeepersList() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        let newcomer = LocalPerson(person: mac.peer.person, signer: .generate(), root: nil)
        async let left = area(phone).forgetThisDevice()
        async let added: Void = mac.people.add(newcomer.listed)
        _ = try await (left, added)
        #expect(try await eventually { try await mac.list().listing?.device(phone.peer.device) == nil })
        #expect(try mac.people.book.isConflicting(mac.peer.person) == false)
        #expect(try await mac.list().listing?.device(newcomer.listed.id) != nil)
    }
}
