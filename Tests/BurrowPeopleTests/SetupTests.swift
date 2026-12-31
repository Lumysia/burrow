import BurrowCore
@testable import BurrowSync
import Foundation
import Testing
@testable import BurrowPeople

struct SetupTests {
    let world = PeopleWorld()

    func newcomer(named name: String) -> NewDeviceLink {
        let signer = SigningKey.generate()
        let waiting = PeerDevice(person: .random(), device: .random())
        return NewDeviceLink(named: name, signer: signer, network: world.network.node(for: waiting), at: waiting)
    }

    func words(_ steps: AsyncThrowingStream<LinkingStep, any Error>) async throws -> [String] {
        for try await step in steps {
            if case .compare(let words) = step { return words }
        }
        throw BurrowError.closed
    }

    func finish(_ steps: AsyncThrowingStream<LinkingStep, any Error>) async throws -> [LinkingStep] {
        var seen: [LinkingStep] = []
        for try await step in steps { seen.append(step) }
        return seen
    }

    func joined(_ link: NewDeviceLink, named name: String) async throws -> PeopleWorld.Node {
        let joined = try #require(link.joined)
        let node = try await world.node(joined.person, list: joined.list)
        try await node.people.rename(node.peer.device, to: name, color: nil)
        return node
    }

    @Test func aSavedPersonLoadsBackWithItsRootOnlyOnTheKeeper() throws {
        let store = try Store.inMemory(schemas: PeopleWorld.schemas)
        let secrets = MemorySecrets()
        let created = try LocalPerson.create(at: world.now)
        try created.person.save(created.list, in: store, secrets: secrets)
        let loaded = try #require(try LocalPerson.load(from: store, secrets: secrets))
        #expect(loaded.peer == created.person.peer)
        #expect(loaded.root?.person == created.person.peer.person)
        #expect(try LocalPerson.load(from: Store.inMemory(schemas: PeopleWorld.schemas), secrets: secrets) == nil)
    }

    @Test func theKeeperLinksANewDeviceAfterBothSidesSeeTheSameWords() async throws {
        let mac = try await world.founder(named: "Mac")
        let link = newcomer(named: "Phone")
        var newSteps = link.steps.makeAsyncIterator()
        guard case .showCode(let code) = try await newSteps.next() else { Issue.record("no code"); return }

        let scanning = ExistingDeviceLink(people: mac.people, code: code, network: world.network.node(for: mac.peer))
        let seenByMac = try await words(scanning.steps)
        guard case .compare(let seenByPhone) = try await newSteps.next() else { Issue.record("no words"); return }
        #expect(seenByMac == seenByPhone)
        #expect(seenByMac.count == 4)

        await scanning.confirm(wordsMatch: true)
        await link.confirm(wordsMatch: true)
        guard case .linked(let device) = try await newSteps.next() else { Issue.record("not linked"); return }
        #expect(device.isThisDevice)
        #expect(try await mac.list().listing?.device(device.id) != nil)

        let phone = try await joined(link, named: "Phone")
        try await world.meet([mac, phone])
        #expect(try await eventually { try await mac.labels()[phone.peer.device] == "Phone" })
    }

    @Test(.timeLimit(.minutes(1))) func aDeviceThatConnectsAndSaysNothingDoesNotHoldUpLinking() async throws {
        let mac = try await world.founder(named: "Mac")
        let link = newcomer(named: "Phone")
        var newSteps = link.steps.makeAsyncIterator()
        guard case .showCode(let code) = try await newSteps.next() else { Issue.record("no code"); return }
        let silent = world.network.node(for: PeerDevice(person: .random(), device: .random()))
        let held = try await silent.link(to: link.offer.peer).open(LinkOffer.channel)
        let scanning = ExistingDeviceLink(people: mac.people, code: code, network: world.network.node(for: mac.peer))
        let shown = try await words(scanning.steps)
        guard case .compare(let seen) = try await newSteps.next() else { Issue.record("no words"); return }
        #expect(seen == shown)
        await held.close()
        await scanning.cancel()
    }

    @Test(.timeLimit(.minutes(1))) func theWordsAreNotDecidedBeforeTheNewDeviceAnswers() async throws {
        let mac = try await world.founder(named: "Mac")
        let list = try await mac.list()
        let node = world.network.node(for: mac.peer)
        for honest in [true, false] {
            let link = newcomer(named: "Phone")
            let offer = link.offer
            let channel = try await node.link(to: offer.peer).open(LinkOffer.channel)
            var messages = channel.messages.makeAsyncIterator()
            let scanning = Randomness.bytes(LinkOffer.numberBytes)
            try await channel.send(LinkFrame.hello(proof: offer.proof(for: list), commitment: offer.commitment(to: scanning), list: list, address: nil).encoded())
            guard case .answer(let answer) = try await LinkFrame.next(from: &messages) else { Issue.record("no answer"); return }
            try await channel.send(LinkFrame.reveal(honest ? scanning : Randomness.bytes(LinkOffer.numberBytes)).encoded())
            if honest {
                #expect(try await words(link.steps) == offer.words(for: list, scanning: scanning, shown: answer))
                #expect(offer.words(for: list, scanning: scanning, shown: answer) != offer.words(for: list, scanning: scanning, shown: Randomness.bytes(LinkOffer.numberBytes)))
            } else {
                await #expect(throws: BurrowError.closed) { _ = try await LinkFrame.next(from: &messages) }
            }
            await link.cancel()
        }
    }

    @Test func aCodeNamingOneOfThePersonsOwnDevicesIsRefused() async throws {
        let mac = try await world.founder(named: "Mac")
        let tablet = try await world.joining(mac, named: "Tablet")
        try await world.meet([mac, tablet])
        for named in [mac.peer, tablet.peer, PeerDevice(person: mac.peer.person, device: .random())] {
            let offer = LinkOffer(peer: named, key: SigningKey.generate().verifyingKey.digest, secret: Randomness.bytes(LinkOffer.secretBytes))
            let scanning = ExistingDeviceLink(people: mac.people, code: offer.code, network: world.network.node(for: mac.peer))
            var failure: BurrowError?
            do { for try await _ in scanning.steps {} } catch { failure = error as? BurrowError }
            #expect(failure == .invalid)
        }
    }

    @Test func aRequestEndsWhenTheDeviceIsAddedAnotherWayOrTurnedDownElsewhere() async throws {
        let mac = try await world.founder(named: "Mac")
        let tablet = try await world.joining(mac, named: "Tablet")
        try await world.meet([mac, tablet])
        let person = mac.peer.person
        let phone = SigningKey.generate().verifyingKey, unknown = SigningKey.generate().verifyingKey
        let denied = Data(repeating: 2, count: 16)
        try await tablet.people.ask(Data(repeating: 1, count: 16), for: phone, named: "Phone")
        try await tablet.people.ask(denied, for: unknown, named: "Unknown")
        #expect(try await eventually { await MainActor.run { Set(mac.devices.requests.map(\.name)) } == ["Phone", "Unknown"] })

        try await mac.people.add(ListedDevice(of: person, verifyingKey: phone))
        #expect(try await eventually { await MainActor.run { mac.devices.requests.map(\.name) } == ["Unknown"] })
        try await tablet.people.post(PeopleKinds.deviceRequest, DeviceRequestNote.denied(id: denied), in: .own(person))
        #expect(try await eventually { await MainActor.run { mac.devices.requests.isEmpty } })

        var events = mac.events.makeAsyncIterator()
        try await tablet.people.ask(Data(repeating: 3, count: 16), for: phone, named: "Phone")
        try await tablet.people.ask(Data(repeating: 4, count: 16), for: SigningKey.generate().verifyingKey, named: "Camera")
        var asked: [String] = []
        while !asked.contains("Camera"), let event = await events.next() {
            if case .deviceRequested(let request) = event { asked.append(request.name) }
        }
        #expect(asked == ["Phone", "Unknown", "Camera"])
    }

    @Test func anotherDeviceAsksTheKeeperAndWaitsForItsAnswer() async throws {
        let mac = try await world.founder(named: "Mac")
        let tablet = try await world.joining(mac, named: "Tablet")
        try await world.meet([mac, tablet])
        #expect(try await eventually { await MainActor.run { tablet.devices.keeper?.name } == "Mac" })

        var events = mac.events.makeAsyncIterator()
        for approved in [true, false] {
            let link = newcomer(named: approved ? "Phone" : "Unknown")
            var newSteps = link.steps.makeAsyncIterator()
            guard case .showCode(let code) = try await newSteps.next() else { Issue.record("no code"); return }
            let scanning = ExistingDeviceLink(people: tablet.people, code: code, network: world.network.node(for: tablet.peer))
            _ = try await words(scanning.steps)
            await scanning.confirm(wordsMatch: true)
            await link.confirm(wordsMatch: true)
            _ = try await newSteps.next()
            guard case .waitingForKeeper(let keeper) = try await newSteps.next() else { Issue.record("not waiting"); return }
            #expect(keeper == "Mac")

            var request: DeviceRequest?
            while request == nil, let event = await events.next() {
                if case .deviceRequested(let asked) = event { request = asked }
            }
            let asked = try #require(request)
            #expect(asked.name == (approved ? "Phone" : "Unknown"))
            #expect(asked.via == tablet.peer.device)
            await MainActor.run { #expect(mac.devices.requests == [asked]) }
            #expect(await MainActor.run { tablet.devices.requests.isEmpty })
            if approved {
                try await mac.people.approve(asked)
                guard case .linked = try await newSteps.next() else { Issue.record("not linked"); return }
            } else {
                try await mac.people.deny(asked)
                await #expect(throws: (any Error).self) { _ = try await newSteps.next() }
                #expect(link.joined == nil)
            }
            #expect(await MainActor.run { mac.devices.requests.isEmpty })
        }
    }

    @Test func theRecoveryPhraseApprovesOnAnyDeviceWhileTheKeeperIsAway() async throws {
        let mac = try await world.founder(named: "Mac")
        let tablet = try await world.joining(mac, named: "Tablet")
        try await world.meet([mac, tablet])
        let phrase = try #require(await mac.people.root).phrase
        await mac.setOnline(false)

        let link = newcomer(named: "Phone")
        var newSteps = link.steps.makeAsyncIterator()
        guard case .showCode(let code) = try await newSteps.next() else { Issue.record("no code"); return }
        let scanning = ExistingDeviceLink(people: tablet.people, code: code, network: world.network.node(for: tablet.peer))
        _ = try await words(scanning.steps)
        await scanning.confirm(wordsMatch: true)
        await link.confirm(wordsMatch: true)
        _ = try await newSteps.next()
        _ = try await newSteps.next()
        await #expect(throws: BurrowError.notAllowed) { try await scanning.approve(with: RecoveryPhrase(root: Randomness.bytes(32))) }
        try await scanning.approve(with: phrase)
        guard case .linked = try await newSteps.next() else { Issue.record("not linked"); return }
        #expect(await tablet.people.root == nil)
        #expect(try await tablet.list().listing?.keeper == mac.peer.device)
    }

    @Test func differentWordsEndTheLinkOnBothSides() async throws {
        let mac = try await world.founder(named: "Mac")
        let link = newcomer(named: "Phone")
        var newSteps = link.steps.makeAsyncIterator()
        guard case .showCode(let code) = try await newSteps.next() else { Issue.record("no code"); return }
        let scanning = ExistingDeviceLink(people: mac.people, code: code, network: world.network.node(for: mac.peer))
        _ = try await words(scanning.steps)
        _ = try await newSteps.next()
        await scanning.confirm(wordsMatch: false)
        await link.confirm(wordsMatch: true)
        await #expect(throws: (any Error).self) { _ = try await newSteps.next() }
        #expect(try await mac.list().listing?.devices.count == 1)
    }

    @Test func aKeeperWhosePhraseIsNotSavedKeepsTheRoot() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        try await world.meet([mac, phone])
        #expect(try await eventually { await mac.membership.sealingKey(of: phone.peer) != nil })
        let phrase = try await mac.people.replaceRoot()
        #expect(try await mac.people.unsavedPhrase() == phrase)
        await #expect(throws: BurrowError.notAllowed) { try await mac.people.handOver(to: phone.peer.device) }
        try await mac.people.confirmPhraseSaved()
        #expect(try await mac.people.unsavedPhrase() == nil)
        #expect(try await mac.people.phrase() == phrase)
        await #expect(throws: BurrowError.notAllowed) { _ = try await phone.people.phrase() }
    }

    @Test func theKeeperHandsItsRootToAnotherDevice() async throws {
        let mac = try await world.founder(named: "Mac")
        let phrase = try await mac.people.phrase()
        let phone = try await world.joining(mac, named: "Phone")
        try await world.meet([mac, phone])
        #expect(try await eventually { await mac.membership.sealingKey(of: phone.peer) != nil })

        try await mac.people.handOver(to: phone.peer.device)
        #expect(try await eventually { await phone.people.isKeeper })
        #expect(try await eventually { await mac.people.root == nil })
        #expect(try mac.secrets.read(LocalPerson.rootSecret) == nil)
        #expect(try phone.secrets.read(LocalPerson.rootSecret) != nil)
        #expect(try await phone.people.phrase() == phrase)
        await #expect(throws: BurrowError.notAllowed) { _ = try await mac.people.phrase() }
        await #expect(throws: BurrowError.notAllowed) { try await mac.people.remove(phone.peer.device) }
        try await phone.people.remove(mac.peer.device)
        #expect(try await phone.list().listing?.devices.map(\.id) == [phone.peer.device])
    }

    @Test func aHandoverThatDoesNotArriveIsOfferedAgain() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        try await world.meet([mac, phone])
        #expect(try await eventually { await mac.membership.sealingKey(of: phone.peer) != nil })
        await phone.setOnline(false)

        try await mac.people.handOver(to: phone.peer.device)
        try await mac.people.handOver(to: phone.peer.device)
        world.advance(days: 31)
        try await mac.engine.applyRetention(now: Date(timeIntervalSince1970: Double(world.now) / 1000))
        try await mac.people.upkeep()
        await phone.setOnline(true)
        try await world.meet([mac, phone])
        #expect(try await eventually { await phone.people.isKeeper })
        #expect(try await eventually { await mac.people.root == nil })
    }

    @Test func theReceiptOfAnEarlierHandoverLeavesTheRootWithTheKeeper() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        let tablet = try await world.joining(mac, named: "Tablet")
        try await world.meet([mac, phone, tablet])
        for (one, other) in [(mac, phone), (phone, mac), (mac, tablet)] {
            #expect(try await eventually { await one.membership.sealingKey(of: other.peer) != nil })
        }
        await tablet.setOnline(false)
        for (from, to) in [(mac, phone), (phone, mac)] {
            try await from.people.handOver(to: to.peer.device)
            #expect(try await eventually { await to.people.isKeeper })
            #expect(try await eventually { await from.people.root == nil })
        }
        try await mac.people.handOver(to: tablet.peer.device)

        let own = LogScope.own(mac.peer.person)
        for author in [mac.peer.device, phone.peer.device] {
            let entries = try await mac.engine.database { db in try db.entries(own, author, after: 0, through: try db.log(own, author).contiguous) }
            _ = await tablet.engine.receive(entries)
            #expect(try await eventually { await tablet.people.isKeeper })
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(await tablet.people.isKeeper)
        #expect(try tablet.secrets.read(LocalPerson.rootSecret) != nil)
    }

    @Test func aKeeperThatTookOverIgnoresTheReceiptOfTheHandoverItGaveUpOn() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        try await world.meet([mac, phone])
        #expect(try await eventually { await mac.membership.sealingKey(of: phone.peer) != nil })
        let phrase = try #require(await mac.people.root).phrase
        await phone.setOnline(false)
        try await mac.people.handOver(to: phone.peer.device)
        let offered = try await mac.list().digest
        try await mac.people.takeOver(with: phrase)

        let receipt = LoggedMessage(
            scope: .own(mac.peer.person), dot: Dot(device: phone.peer.device, sequence: 1), author: mac.peer.person,
            time: HybridTime(milliseconds: world.now, counter: 0, device: phone.peer.device), basis: nil,
            payload: try await mac.people.payload(PeopleKinds.keeperHandover, HandoverNote.received(list: offered)), arrival: .live
        )
        await mac.people.takeHandover(.received(list: offered), receipt)
        #expect(await mac.people.isKeeper)
    }

    @Test func cancellingOnTheNewDeviceEndsTheWaitOnTheScanningOne() async throws {
        let mac = try await world.founder(named: "Mac")
        let tablet = try await world.joining(mac, named: "Tablet")
        try await world.meet([mac, tablet])
        await mac.setOnline(false)
        let link = newcomer(named: "Phone")
        var newSteps = link.steps.makeAsyncIterator()
        guard case .showCode(let code) = try await newSteps.next() else { Issue.record("no code"); return }
        let scanning = ExistingDeviceLink(people: tablet.people, code: code, network: world.network.node(for: tablet.peer))
        var tabletSteps = scanning.steps.makeAsyncIterator()
        _ = try await tabletSteps.next()
        await scanning.confirm(wordsMatch: true)
        await link.confirm(wordsMatch: true)
        _ = try await newSteps.next()
        guard case .waitingForKeeper = try await newSteps.next(), case .waitingForKeeper = try await tabletSteps.next() else { Issue.record("not waiting"); return }

        await link.cancel()
        await #expect(throws: (any Error).self) { _ = try await tabletSteps.next() }
        #expect(await tablet.people.pendingLinks.isEmpty)
    }

    @Test func aLostKeeperIsReplacedWithThePhrase() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        try await world.meet([mac, phone])
        let phrase = try #require(await mac.people.root).phrase
        #expect(try await eventually { try await phone.labels()[mac.peer.device] == "Mac" })
        await mac.setOnline(false)

        await #expect(throws: BurrowError.notAllowed) { try await phone.people.takeOver(with: RecoveryPhrase(root: Randomness.bytes(32))) }
        try await phone.people.takeOver(with: phrase)
        let listing = try #require(try await phone.list().listing)
        #expect(listing.keeper == phone.peer.device)
        #expect(listing.device(mac.peer.device) == nil)
        #expect(await phone.people.isKeeper)

        try await mac.people.rename(mac.peer.device, to: "Written by the lost Mac", color: nil)
        await mac.setOnline(true)
        try await world.meet([mac, phone])
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await phone.labels()[mac.peer.device] == "Mac")
    }

    @Test func aKeeperThatQuitsRightAfterARemovalKeepsItsOwnEndNote() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        try await world.meet([mac, phone])
        let own = LogScope.own(mac.peer.person)
        #expect(try await eventually { try await mac.engine.positions(of: phone.peer.device)[own] ?? 0 > 0 })
        await mac.people.close()
        try await mac.people.remove(phone.peer.device)
        let end = try mac.people.ends.end(phone.peer.device, in: own)
        #expect(try #require(end.freeze) > 0)
        #expect(end.note?.sequence == end.freeze && end.note?.end != nil)
    }

    @Test func aKeeperThatQuitWhileLearningARemovalEndsTheDeviceAtTheNextStart() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        let current = try await mac.list()
        let root = try #require(await mac.people.root), listing = try #require(current.listing)
        let without = try root.list(after: current, keeper: mac.peer.device, devices: listing.devices.filter { $0.id != phone.peer.device }, at: world.now)
        _ = try mac.people.book.learn(without)
        let own = LogScope.own(mac.peer.person)
        #expect(try mac.people.ends.end(phone.peer.device, in: own).freeze == nil)
        try await mac.people.upkeep()
        let end = try mac.people.ends.end(phone.peer.device, in: own)
        #expect(end.freeze != nil && end.note?.sequence == end.freeze)
    }

    @Test func aFreshStartKeepsThePersonAndEndsEveryOldDevice() async throws {
        let mac = try await world.founder(named: "Mac")
        let phone = try await world.joining(mac, named: "Phone")
        try await world.meet([mac, phone])
        let old = try await mac.list()
        let phrase = try #require(await mac.people.root).phrase

        world.advance(days: 1)
        let recovered = try LocalPerson.recover(RootKey(phrase), at: world.now)
        #expect(recovered.person.peer.person == mac.peer.person)
        let fresh = try await world.node(recovered.person, list: recovered.list)
        try await fresh.people.learn(old)
        for device in [mac.peer.device, phone.peer.device] {
            let end = try fresh.people.ends.end(device, in: .own(mac.peer.person))
            #expect(end.freeze == 0 && end.note?.sequence == 0)
        }
        #expect(await fresh.membership.devices(in: .own(mac.peer.person)).filter(\.isActive).map(\.peer) == [fresh.peer])

        let credential = try Wire.encode(recovered.list)
        let oldCredential = try Wire.encode(old)
        #expect(await !fresh.people.admits(phone.peer, signer: phone.people.signer.verifyingKey, credential: oldCredential))
        _ = await phone.people.admits(fresh.peer, signer: SigningKey.generate().verifyingKey, credential: credential)
        #expect(try await phone.list().listing?.chain == recovered.list.listing?.chain)
        #expect(try await eventually { await MainActor.run { phone.devices.thisDevice } == nil })
    }
}
