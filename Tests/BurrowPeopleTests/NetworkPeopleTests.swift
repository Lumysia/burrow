import BurrowCore
import BurrowNetwork
import BurrowTestNetwork
import Foundation
import Testing
@testable import BurrowPeople
@testable import BurrowSync

@Suite(.serialized, .timeLimit(.minutes(2)))
struct NetworkPeopleTests {
    let world = PeopleWorld()

    func wiring(_ net: TestNetwork) -> PeopleWorld.Wiring {
        { local, directory in try await net.device(local, directory: directory).network }
    }

    @Test func aRemovedDeviceLearnsItIsOutOverRealLinks() async throws {
        let net = try await TestNetwork.start()
        let created = try LocalPerson.create(at: world.now)
        let mac = try await world.node(created.person, list: created.list, on: wiring(net))
        try await mac.people.rename(mac.peer.device, to: "Mac", color: nil)
        let joining = LocalPerson(person: mac.peer.person, signer: .generate(), root: nil)
        try await mac.people.add(joining.listed)
        let phone = try await world.node(joining, list: try await mac.list(), on: wiring(net))
        await phone.engine.catchUp()
        #expect(try await eventually(.seconds(30)) { try await phone.labels()[mac.peer.device] == "Mac" })

        let tablet = LocalPerson(person: mac.peer.person, signer: .generate(), root: nil)
        try await mac.people.add(tablet.listed)
        try await mac.people.remove(phone.peer.device)
        await phone.engine.catchUp()
        #expect(try await eventually(.seconds(30)) { await MainActor.run { phone.devices.thisDevice } == nil })
        #expect(try await phone.list().listing?.device(tablet.listed.id) != nil)
        await net.stop()
    }

    @Test func aNewDeviceLinksOverRealLinks() async throws {
        let net = try await TestNetwork.start()
        let created = try LocalPerson.create(at: world.now)
        let mac = try await world.node(created.person, list: created.list, on: wiring(net))

        let signer = SigningKey.generate()
        let waiting = LocalDevice(peer: PeerDevice(person: .random(), device: .random()), signer: signer)
        let temporary = try await net.device(waiting, directory: LinkDirectory())
        let link = NewDeviceLink(named: "Phone", signer: signer, network: temporary.network, at: waiting.peer)
        var steps = link.steps.makeAsyncIterator()
        guard case .showCode(let code) = try await steps.next() else { Issue.record("no code"); return }

        let scanning = ExistingDeviceLink(people: mac.people, code: code, network: mac.network)
        var macSteps = scanning.steps.makeAsyncIterator()
        guard case .compare(let seenByMac) = try await macSteps.next(), case .compare(let seenByPhone) = try await steps.next() else { Issue.record("no words"); return }
        #expect(seenByMac == seenByPhone)
        await scanning.confirm(wordsMatch: true)
        await link.confirm(wordsMatch: true)
        guard case .linked = try await steps.next() else { Issue.record("not linked"); return }
        await temporary.network.close()

        let joined = try #require(link.joined)
        let phone = try await world.node(joined.person, list: joined.list, on: wiring(net))
        await phone.engine.catchUp()
        #expect(try await eventually(.seconds(30)) { await mac.membership.sealingKey(of: phone.peer) != nil })
        await net.stop()
    }
}
