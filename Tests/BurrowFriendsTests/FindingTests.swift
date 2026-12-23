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

    @Test func anInviteWorksWhileTheDeviceThatMadeItIsOff() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let invite = try await ana.area.makeInvite(uses: nil, validFor: .seconds(3600))
        let ticket = try #require(InviteLink(invite.link)).ticket
        let door = [FindingSlot.door(ticket, day: FindingSlot.day(at: world.now))]
        #expect(try await eventually { await ben.addresses.card(at: door)?.device == ana.peer })
        let tablet = try await world.device(of: ana)
        await ana.engine.catchUp()
        #expect(try await eventually { !(await tablet.area.invites()).isEmpty })
        world.advance(seconds: 1)
        await tablet.addresses.publishAgain()
        #expect(await ben.addresses.card(at: door)?.device == tablet.peer)
        await ana.setOnline(false)
        #expect(try await eventually { (try? await ben.area.lookUp(invite: invite.link))?.person == ana.peer.person })
        let introduction = try await ben.area.lookUp(invite: invite.link)
        try await ben.area.sendRequest(to: introduction)
        #expect(try await eventually { await tablet.relation(of: ben.peer.person) == .requestReceived })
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
        let slots = [FindingSlot.code(code, day: FindingSlot.day(at: world.now))]
        let bare = DeviceAddress(endpoint: ana.peer.device.bytes, relays: [], direct: ["192.0.2.7:4433"])
        let relayed = DeviceAddress(endpoint: ana.peer.device.bytes, relays: ["https://relay.example.org/"], direct: ["192.0.2.7:4433"])
        let source = MovingAddress(bare)
        world.boards.holdPuts(true)
        await ana.addresses.publish(from: source)
        try await until { await ana.addresses.thisAddress == bare }
        world.boards.holdPuts(false)
        world.advance(seconds: 1)
        source.move(to: relayed)
        #expect(try await eventually { await ben.addresses.card(at: slots)?.address == relayed })
        world.boards.releaseHeldPuts()
        world.advance(seconds: 1)
        source.move(to: DeviceAddress(endpoint: ana.peer.device.bytes, relays: [], direct: []))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await ben.addresses.card(at: slots)?.address == relayed)
    }

    @Test func anAddressTheBoardsDidNotTakeIsPutAgainUntilTheyDo() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let slots = [FindingSlot.code(try await ana.area.friendCode(), day: FindingSlot.day(at: world.now))]
        let address = DeviceAddress(endpoint: ana.peer.device.bytes, relays: ["https://moved.example.org/"], direct: [])
        try await until { await ben.addresses.card(at: slots) != nil }
        world.boards.setReachable(false)
        world.advance(seconds: 1)
        await ana.addresses.publish(from: FixedAddress(address: address))
        try await until { await ana.addresses.thisAddress == address }
        try await Task.sleep(for: .milliseconds(200))
        world.boards.setReachable(true)
        #expect(await ben.addresses.card(at: slots)?.address != address)
        #expect(try await eventually { await ben.addresses.card(at: slots)?.address == address })
    }
}

final class MovingAddress: AddressSource {
    private let state: Mutex<(address: DeviceAddress, waiting: [CheckedContinuation<DeviceAddress, Never>])>

    init(_ address: DeviceAddress) {
        state = Mutex((address, []))
    }

    var address: DeviceAddress { state.withLock { $0.address } }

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
