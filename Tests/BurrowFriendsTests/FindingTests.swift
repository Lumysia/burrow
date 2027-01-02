import BurrowCore
import BurrowNetwork
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1)))
struct FindingTests {
    let world = World()

    @Test func theAddressIsThereToPublishAgainFromTheStart() async throws {
        let ana = try await world.person(named: "Ana")
        let addresses = await world.resolver(for: ana)
        let address = DeviceAddress(endpoint: ana.peer.device.bytes, relays: ["https://relay.example.org/"], direct: [])
        func started(_ addresses: isolated FriendAddresses) -> DeviceAddress? {
            addresses.publish(from: FixedAddress(address: address))
            return addresses.thisAddress
        }
        #expect(await started(addresses) == address)
        await addresses.close()
    }

    @Test func friendsFindEachOthersDevicesOnTheBoardsAndStrangersDont() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ben.addresses.address(of: ana.peer)?.endpoint == ana.peer.device.bytes })
        #expect(await cleo.addresses.address(of: ana.peer) == nil)
    }

    @Test func removingAFriendMovesTheFindingSecretOutOfTheirReach() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let before = try #require(ana.circle.state.finding)
        #expect(try await eventually { await ben.circle.finding(of: ana.peer.person) == before })
        try await ana.area.remove(ben.peer.person)
        let after = try #require(ana.circle.state.finding)
        #expect(after != before)
        #expect(try await eventually { await ben.circle.finding(of: ana.peer.person) == nil })
        let pair = LogScope(.pair(ana.peer.person), me: ben.peer.person)
        #expect(try await ben.engine.records(of: FriendKinds.finding.name, rule: .latestPerKey, in: pair, of: ana.peer.person) != .latest([Data(): after]))
    }

    @Test func aLinkPassesOnAddressesWhenTheBoardsAreEmpty() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await !ana.addresses.pointers().isEmpty })
        world.boards.setReachable(false)
        await ana.setOnline(false)
        await ana.setOnline(true)
        #expect(try await eventually { await ben.addresses.address(of: ana.peer)?.endpoint == ana.peer.device.bytes })
    }

    @Test func addressesPassedOnBeforeTheirFindingSecretAreReadOnceItArrives() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let before = try #require(ana.circle.state.finding)
        try await until { await ben.circle.finding(of: ana.peer.person) == before }
        try await until {
            await ben.circle.settleAll()
            return await ben.circle.reach(ana.peer.person).addresses.isEmpty
        }
        world.boards.setReachable(false)
        await ben.setOnline(false)
        try await ana.circle.rotateFinding()
        let rotated = await world.resolver(for: ana)
        await rotated.publish(from: FixedAddress(address: DeviceAddress(endpoint: ana.peer.device.bytes, relays: ["https://relay.example.org/"], direct: [])))
        try await until { await !rotated.pointers().isEmpty }
        let fresh = await world.resolver(for: ben)
        await fresh.take(await rotated.pointers(), from: ana.peer.person)
        #expect(await fresh.address(of: ana.peer) == nil)
        await ben.setOnline(true)
        #expect(try await eventually { await fresh.address(of: ana.peer)?.endpoint == ana.peer.device.bytes })
    }

    @Test func aFriendCodeFindsThePersonUntilItIsReset() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let code = try await ana.area.friendCode()
        #expect(try await eventually { (try? await ben.area.lookUp(code: code))?.profile.name == "Ana" })
        _ = try await ana.area.resetFriendCode()
        await #expect(throws: BurrowError.notFound) { try await ben.area.lookUp(code: code) }
        #expect(try await eventually { (try? await ben.area.lookUp(code: try await ana.area.friendCode())) != nil })
    }

    @Test func aCodeFindsTheDeviceThatIsAwakeWhenAnotherPublishedLastAndFellAsleep() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let phone = try await world.device(of: ana)
        let code = try await ana.area.friendCode()
        #expect(try await phone.area.friendCode() == code)
        await ana.addresses.publishAgain()
        world.advance(seconds: 1)
        await phone.addresses.publishAgain()
        await phone.setOnline(false)
        #expect(try await eventually { (try? await ben.area.lookUp(code: code))?.person == ana.peer.person })
    }

    @Test func anInviteWorksWhileTheDeviceThatMadeItIsOff() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let invite = try await ana.area.makeInvite(uses: nil, validFor: .seconds(3600))
        let ticket = try #require(InviteLink(invite.link)).ticket
        let door = FindingSlot.doors(ticket, day: FindingSlot.day(at: world.now))
        #expect(try await eventually { await ben.addresses.cards(at: door).first?.device == ana.peer })
        let tablet = try await world.device(of: ana)
        await ana.engine.catchUp()
        #expect(try await eventually { !(await tablet.area.invites()).isEmpty })
        world.advance(seconds: 1)
        await tablet.addresses.publishAgain()
        #expect(try await eventually { Set(await ben.addresses.cards(at: door).map(\.device)) == [ana.peer, tablet.peer] })
        await ana.setOnline(false)
        #expect(try await eventually { (try? await ben.area.lookUp(invite: invite.link))?.person == ana.peer.person })
        let introduction = try await ben.area.lookUp(invite: invite.link)
        try await ben.area.sendRequest(to: introduction)
        #expect(try await eventually { await tablet.relation(of: ben.peer.person) == .requestReceived })
    }

    @Test func aCodeNobodyHasIsToldApartFromServersThatDoNotAnswer() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let code = try await ana.area.friendCode(), unknown = FriendCode(person: .random(), salt: Randomness.bytes(16))
        #expect(try await eventually { (try? await ben.area.lookUp(code: code)) != nil })
        await #expect(throws: BurrowError.notFound) { try await ben.area.lookUp(code: unknown) }
        world.boards.setReachable(false)
        await #expect(throws: BurrowError.finderUnreachable(MemoryBoards.silence.reason)) { try await ben.area.lookUp(code: code) }
    }

    @Test func friendsOnOneNetworkFindEachOtherWithoutBoardsOrLinks() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ben.circle.finding(of: ana.peer.person) != nil })
        await ana.addresses.publishAgain()
        world.boards.setReachable(false)
        let fresh = FriendAddresses(me: ben.peer, boards: world.boards, lan: MemoryLan.Node(world.lan)) { [world] in world.now }
        await fresh.attach(ben.circle)
        #expect(try await eventually { await fresh.address(of: ana.peer)?.endpoint == ana.peer.device.bytes })
    }

    @Test func friendsWithNoNetworkAtAllFindEachOtherDeviceToDevice() async throws {
        let (ana, _, fresh) = try await nearby()
        let bare = DeviceAddress(endpoint: ana.peer.device.bytes, relays: [], direct: [])
        world.boards.holdPuts(true)
        world.boards.delayMisses(.seconds(30))
        let known = await fresh.cachedAddress(of: ana.peer)
        await ana.addresses.publish(from: FixedAddress(address: bare, localPort: 20_000))
        var learned = fresh.learned.makeAsyncIterator()
        #expect(await learned.next() == ana.peer)
        #expect(await fresh.addresses(of: ana.peer).first { _ in true } == DeviceAddress(endpoint: bare.endpoint, relays: [], direct: ["127.0.0.1:20000"]))
        #expect(await fresh.cachedAddress(of: ana.peer) == known)
        world.boards.releaseHeldPuts()
    }

    @Test func aFriendBackInReachIsDialedAgainThoughNothingAboutThemChanged() async throws {
        let (ana, lan, fresh) = try await nearby()
        let source = FixedAddress(address: DeviceAddress(endpoint: ana.peer.device.bytes, relays: [], direct: []), localPort: 20_000)
        var learned = fresh.learned.makeAsyncIterator()
        for _ in 0..<2 {
            await ana.addresses.publish(from: source)
            #expect(await learned.next() == ana.peer)
            await lan.stop()
            try await until { await fresh.nearbyAddress(of: ana.peer) == nil }
        }
    }

    private func nearby() async throws -> (World.Node, MemoryLan.Node, FriendAddresses) {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ben.circle.finding(of: ana.peer.person) != nil })
        let node = try #require(await ana.addresses.lan as? MemoryLan.Node)
        await node.stop()
        let fresh = FriendAddresses(me: ben.peer, boards: world.boards, lan: MemoryLan.Node(world.lan)) { [world] in world.now }
        await fresh.attach(ben.circle)
        return (ana, node, fresh)
    }

    @Test func aLookupReadsAllItsSlotsAtOnce() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ben.circle.finding(of: ana.peer.person) != nil })
        await ana.addresses.publishAgain()
        let fresh = FriendAddresses(me: ben.peer, boards: world.boards) { [world] in world.now }
        await fresh.attach(ben.circle)
        world.boards.delayReads(.seconds(3))
        let start = ContinuousClock.now
        #expect(await fresh.address(of: ana.peer)?.endpoint == ana.peer.device.bytes)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func aLookupTellsAnAddressWithoutWaitingForSlotsThatHoldNothing() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ben.circle.finding(of: ana.peer.person) != nil })
        await ana.addresses.publishAgain()
        let fresh = FriendAddresses(me: ben.peer, boards: world.boards) { [world] in world.now }
        await fresh.attach(ben.circle)
        world.boards.delayMisses(.seconds(30))
        let start = ContinuousClock.now
        #expect(await fresh.addresses(of: ana.peer).first { _ in true }?.endpoint == ana.peer.device.bytes)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func aLookupTellsTheLastKnownAddressFirstAndThenTheNewOne() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ben.circle.finding(of: ana.peer.person) != nil })
        let fresh = FriendAddresses(me: ben.peer, boards: world.boards, trusted: .zero) { [world] in world.now }
        await fresh.attach(ben.circle)
        let old = DeviceAddress(endpoint: ana.peer.device.bytes, relays: ["https://old.example.org/"], direct: [])
        let new = DeviceAddress(endpoint: ana.peer.device.bytes, relays: ["https://new.example.org/"], direct: [])
        await fresh.learn(old, for: ana.peer, sequence: 0)
        world.advance(seconds: 1)
        await ana.addresses.publish(from: FixedAddress(address: new))
        try await until { await ana.addresses.thisAddress == new }
        await ana.addresses.publishAgain()
        #expect(await fresh.addresses(of: ana.peer).reduce(into: []) { $0.append($1) } == [old, new])
    }

    @Test func aLookupTellsTheRealAddressBesideAnInventedNewerOne() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ben.circle.finding(of: ana.peer.person) != nil })
        await ana.addresses.publishAgain()
        let real = try #require(await ana.addresses.thisAddress)
        let invented = DeviceAddress(endpoint: Data(repeating: 9, count: 32), relays: ["https://elsewhere.example.org/"], direct: [])
        let fresh = FriendAddresses(me: ben.peer, boards: world.boards, headStart: .zero) { [world] in world.now }
        await fresh.attach(ben.circle)
        await fresh.learn(invented, for: ana.peer, sequence: Int64(world.now) + 60_000)
        #expect(await fresh.addresses(of: ana.peer).reduce(into: []) { $0.append($1) } == [invented, real])
    }

    @Test func aCardFromTheFarFutureOrOfSomeoneElseIsNotLearned() async throws {
        let ben = try await world.person(named: "Ben")
        let mal = try await world.person(named: "Mal")
        let ana = PeerDevice(person: .random(), device: .random())
        let slot = FindingSlot.code(try await mal.area.friendCode(), day: FindingSlot.day(at: world.now) + 9, place: 0)
        let address = DeviceAddress(endpoint: Data(repeating: 9, count: 32), relays: ["https://elsewhere.example.org/"], direct: [])
        let card = try #require(slot.seal(AddressCard(device: ana, address: address)))
        try await world.boards.put(card, sequence: Int64(world.now), at: slot.board)
        #expect(await ben.addresses.cards(at: [slot]) { $0.device.person == mal.peer.person }.isEmpty)
        #expect(await ben.addresses.cachedAddress(of: ana) == nil)
        try await world.boards.put(card, sequence: .max, at: slot.board)
        #expect(await ben.addresses.cards(at: [slot]).isEmpty)
        #expect(await ben.addresses.cachedAddress(of: ana) == nil)
    }

    @Test func anInventedDeviceAtAnInvitesDoorDoesNotHideTheRealOne() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let invite = try await ana.area.makeInvite(uses: nil, validFor: .seconds(3600))
        let ticket = try #require(InviteLink(invite.link)).ticket
        let day = FindingSlot.day(at: world.now)
        let tablet = try await world.device(of: ana)
        await ana.engine.catchUp()
        #expect(try await eventually { !(await tablet.area.invites()).isEmpty })
        world.advance(seconds: 1)
        await tablet.addresses.publishAgain()
        await ana.setOnline(false)
        let older = FindingSlot.door(ticket, day: day - 1, place: 0)
        let real = AddressCard(device: tablet.peer, address: try #require(await tablet.addresses.thisAddress))
        try await world.boards.put(try #require(older.seal(real)), sequence: Int64(world.now), at: older.board)
        let today = FindingSlot.door(ticket, day: day, place: 0)
        let invented = AddressCard(device: PeerDevice(person: ana.peer.person, device: .random()), address: DeviceAddress(endpoint: Data(repeating: 9, count: 32), relays: [], direct: ["192.0.2.9:4433"]))
        try await world.boards.put(try #require(today.seal(invented)), sequence: Int64(world.now) + 60_000, at: today.board)
        #expect(try await ben.area.lookUp(invite: invite.link).person == ana.peer.person)
    }

    @Test func everyLookupOfOneDeviceAtOnceTellsItsAddress() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ben.circle.finding(of: ana.peer.person) != nil })
        await ana.addresses.publishAgain()
        let fresh = FriendAddresses(me: ben.peer, boards: world.boards) { [world] in world.now }
        await fresh.attach(ben.circle)
        world.boards.delayReads(.milliseconds(300))
        async let first = fresh.address(of: ana.peer)
        async let second = fresh.address(of: ana.peer)
        #expect(await [first, second].map { $0?.endpoint } == [ana.peer.device.bytes, ana.peer.device.bytes])
    }

    @Test func theLastAddressOfADeviceSurvivesARestart() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ana = PeerDevice(person: .random(), device: .random())
        let me = PeerDevice(person: .random(), device: .random())
        let address = DeviceAddress(endpoint: ana.device.bytes, relays: ["https://relay.example.org/"], direct: [])
        for learning in [true, false] {
            let store = try Store(folder: folder, schemas: [KeptAddresses.schema])
            let addresses = FriendAddresses(me: me, boards: world.boards, keeping: KeptAddresses(store: store) { [world] in world.now }) { [world] in world.now }
            if learning { await addresses.learn(address, for: ana, sequence: 7) }
            #expect(await addresses.address(of: ana) == address)
            store.close()
        }
    }

    @Test func theBoardsGetTheNewestAddressThatCanBeDialedWithoutWaitingForOlderPuts() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let code = try await ana.area.friendCode()
        let slots = FindingSlot.codes(code, day: FindingSlot.day(at: world.now))
        let bare = DeviceAddress(endpoint: ana.peer.device.bytes, relays: [], direct: ["192.0.2.7:4433"])
        let relayed = DeviceAddress(endpoint: ana.peer.device.bytes, relays: ["https://relay.example.org/"], direct: ["192.0.2.7:4433"])
        let source = MovingAddress(bare)
        world.boards.holdPuts(true)
        await ana.addresses.publish(from: source)
        try await until { world.boards.heldPuts > 0 }
        world.boards.holdPuts(false)
        world.advance(seconds: 1)
        source.move(to: relayed)
        #expect(try await eventually { await ben.addresses.cards(at: slots).first?.address == relayed })
        world.boards.releaseHeldPuts()
        world.advance(seconds: 1)
        source.move(to: DeviceAddress(endpoint: ana.peer.device.bytes, relays: [], direct: []))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await ben.addresses.cards(at: slots).first?.address == relayed)
    }

    @Test func ofTwoAddressesInOneMillisecondTheBoardsKeepTheNewer() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let slots = FindingSlot.codes(try await ana.area.friendCode(), day: FindingSlot.day(at: world.now))
        let first = DeviceAddress(endpoint: ana.peer.device.bytes, relays: ["https://first.example.org/"], direct: [])
        let second = DeviceAddress(endpoint: ana.peer.device.bytes, relays: ["https://second.example.org/"], direct: [])
        let source = MovingAddress(first)
        world.advance(seconds: 1)
        await ana.addresses.publish(from: source)
        try #require(try await eventually { await ben.addresses.cards(at: slots).first?.address == first })
        source.move(to: second)
        #expect(try await eventually { await ben.addresses.cards(at: slots).first?.address == second })
    }

    @Test func anAddressTheBoardsDidNotTakeIsPutAgainUntilTheyDo() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let slots = FindingSlot.codes(try await ana.area.friendCode(), day: FindingSlot.day(at: world.now))
        let address = DeviceAddress(endpoint: ana.peer.device.bytes, relays: ["https://moved.example.org/"], direct: [])
        try await until { await !ben.addresses.cards(at: slots).isEmpty }
        world.boards.setReachable(false)
        world.advance(seconds: 1)
        await ana.addresses.publish(from: FixedAddress(address: address))
        try await until { await ana.addresses.thisAddress == address }
        try await Task.sleep(for: .milliseconds(200))
        world.boards.setReachable(true)
        #expect(await ben.addresses.cards(at: slots).first?.address != address)
        #expect(try await eventually { await ben.addresses.cards(at: slots).first?.address == address })
    }
}

final class MovingAddress: AddressSource {
    private let state: Mutex<(address: DeviceAddress, waiting: [CheckedContinuation<DeviceAddress, Never>])>

    init(_ address: DeviceAddress) {
        state = Mutex((address, []))
    }

    var address: DeviceAddress { state.withLock { $0.address } }
    var localPort: UInt16? { nil }

    func move(to address: DeviceAddress) {
        let waiting = state.withLock { state in
            state.address = address
            defer { state.waiting = [] }
            return state.waiting
        }
        for waiter in waiting { waiter.resume(returning: address) }
    }

    func addressChanged(from known: DeviceAddress, within limit: Duration) async -> DeviceAddress {
        await withCheckedContinuation { waiter in
            let moved = state.withLock { state -> DeviceAddress? in
                guard state.address == known else { return state.address }
                state.waiting.append(waiter)
                return nil
            }
            if let moved { waiter.resume(returning: moved) }
        }
    }
}
