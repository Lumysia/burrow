import BurrowCore
import BurrowSync
import Foundation
import Testing
@testable import BurrowPeople

struct DeviceTests {
    let world = PeopleWorld()

    @Test func aNewDeviceSyncsNamesAndReceivingKeysWithTheOthers() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        try await world.meet([mac, phone])

        #expect(try await eventually { try await mac.labels()[phone.peer.device] == "Phone" })
        #expect(try await eventually { try await phone.labels()[mac.peer.device] == "Mac" })
        #expect(try await eventually { await mac.membership.sealingKey(of: phone.peer) != nil })
        let rows = await MainActor.run { mac.devices.all.map(\.name) }
        #expect(rows == ["Mac", "Phone"])
        #expect(await MainActor.run { phone.devices.keeper?.id } == mac.peer.device)

        world.advance(days: 57)
        #expect(await mac.membership.sealingKey(of: phone.peer) == nil)
        try await phone.people.upkeep()
        #expect(try await eventually { await mac.membership.sealingKey(of: phone.peer) != nil })
    }

    @Test func aHandshakeLearnsTheListItBringsAndAdmitsOnlyListedKeys() async throws {
        let mac = try await world.founder(named: "Mac")
        let friend = try await world.founder(named: "Friend's phone")
        let credential = try Wire.encode(try await friend.list())
        let key = try #require(try await friend.list().listing?.devices.first?.verifyingKey)

        #expect(await mac.people.admits(friend.peer, signer: key, credential: credential))
        #expect(try mac.people.book.listing(of: friend.peer.person) != nil)
        #expect(await !mac.people.admits(friend.peer, signer: SigningKey.generate().verifyingKey, credential: credential))
        #expect(await !mac.people.admits(PeerDevice(person: friend.peer.person, device: .random()), signer: key, credential: credential))
        #expect(await !mac.people.admits(PeerDevice(person: .random(), device: friend.peer.device), signer: key, credential: credential))
        #expect(await mac.people.admits(friend.peer, signer: key, credential: Data([1, 2, 3])))
    }

    @Test func onlyTheKeeperChangesTheList() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        await #expect(throws: BurrowError.notAllowed) { try await phone.people.remove(mac.peer.device) }
        await #expect(throws: BurrowError.notAllowed) { try await mac.people.remove(mac.peer.device) }
        await #expect(throws: BurrowError.notFound) { try await mac.people.remove(.random()) }
    }

    @Test func aRemovedDeviceEndsWhereTheDeviceThatHeldMostOfItSays() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        let tablet = try await world.joining(mac, named: "Tablet")
        try await world.meet([mac, phone, tablet])
        #expect(try await eventually {
            let seenByMac = try await mac.labels().count, seenByTablet = try await tablet.labels().count
            return seenByMac == 3 && seenByTablet == 3
        })

        await mac.setOnline(false)
        try await phone.people.rename(phone.peer.device, to: "Phone, seen by the tablet", color: nil)
        #expect(try await eventually { try await tablet.labels()[phone.peer.device] == "Phone, seen by the tablet" })

        await phone.setOnline(false)
        await tablet.setOnline(false)
        await mac.setOnline(true)
        try await mac.people.remove(phone.peer.device)
        #expect(try await mac.labels()[phone.peer.device] == "Phone")

        try await phone.people.rename(phone.peer.device, to: "Written after the removal", color: nil)
        await tablet.setOnline(true)
        try await world.meet([mac, tablet])
        #expect(try await eventually { try await mac.labels()[phone.peer.device] == "Phone, seen by the tablet" })

        await phone.setOnline(true)
        await phone.engine.catchUp()
        let late = try await world.joining(mac, named: "Laptop")
        try await world.meet([mac, tablet, late])
        #expect(try await eventually { try await late.labels()[phone.peer.device] == "Phone, seen by the tablet" })
        try await Task.sleep(for: .milliseconds(300))
        for node in [mac, tablet, late] {
            #expect(try await node.labels()[phone.peer.device] == "Phone, seen by the tablet")
        }
        let rows = await MainActor.run { mac.devices.all.map(\.id) }
        #expect(!rows.contains(phone.peer.device))
    }
}
