@testable import BurrowAssembly
import BurrowCore
import BurrowFriends
import BurrowShim
import BurrowTestNetwork
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(3)))
struct OpeningTests {
    struct Place {
        let net: TestNetwork
        let boards: TestBoards
        let root = FileManager.default.temporaryDirectory.appending(path: "burrow-open-\(UUID().uuidString)")

        static func start() async throws -> Place {
            Place(net: try await TestNetwork.start(), boards: try await TestBoards.start())
        }

        var defaults: ServerDefaults {
            ServerDefaults(servers: [.relays: [net.relayURL], .nostrRelays: [boards.nostrRelay], .pkarrRelays: [boards.pkarrRelay]], dhtBootstrap: boards.dhtBootstrap)
        }

        func files(of name: String) -> URL {
            root.appending(path: "\(name)-files")
        }

        func configuration(_ name: String, identity: String = "player", proxy: Proxy = .none) -> BurrowConfiguration {
            BurrowConfiguration(
                folder: root.appending(path: name),
                secrets: .files,
                identityName: identity,
                network: NetworkOptions(proxy: proxy, localDiscovery: false, mail: false),
                fileRoots: ["app": files(of: name)]
            )
        }

        func open(_ name: String, identity: String = "player", proxy: Proxy = .none) async throws -> Opened {
            try await Burrow.open(configuration(name, identity: identity, proxy: proxy), defaults: defaults)
        }

        func create(_ name: String, identity: String = "player", proxy: Proxy = .none) async throws -> Burrow {
            guard case .needsSetup(let setup) = try await open(name, identity: identity, proxy: proxy) else { throw BurrowError.invalid }
            return try await setup.create(Profile(name: name), deviceName: "\(name)'s Mac").burrow
        }

        func befriend(_ ana: Burrow, _ ben: Burrow) async throws {
            let invite = try await ana.friends.makeInvite(uses: 1, validFor: .seconds(3600))
            try await ben.friends.sendRequest(to: try await ben.friends.lookUp(invite: invite.link))
            try await until { await MainActor.run { ana.friends.directory.person(ben.identity.me)?.relation } == .requestReceived }
            try await ana.friends.accept(ben.identity.me)
            try await until { await MainActor.run { ben.friends.directory.person(ana.identity.me)?.relation } == .friend }
        }

        func link(_ name: String, to existing: Burrow, approvedBy keeper: Burrow? = nil) async throws -> Burrow {
            guard case .needsSetup(let setup) = try await open(name) else { throw BurrowError.invalid }
            let joining = setup.link(deviceName: "\(name)'s Phone")
            var steps = joining.steps.makeAsyncIterator()
            guard case .showCode(let code) = try await steps.next() else { throw BurrowError.invalid }
            let scanning = existing.identity.addDevice(scanned: code)
            var scanningSteps = scanning.steps.makeAsyncIterator()
            guard case .compare = try await scanningSteps.next(), case .compare = try await steps.next() else { throw BurrowError.invalid }
            let approving = keeper.map { keeper in
                Task {
                    for await event in keeper.events() {
                        if case .deviceRequested(let request) = event { try await keeper.identity.approve(request); return }
                    }
                }
            }
            await scanning.confirm(wordsMatch: true)
            await joining.confirm(wordsMatch: true)
            var phone: Burrow?
            while let step = try await steps.next() {
                if case .ready(let burrow) = step { phone = burrow }
            }
            _ = try await approving?.value
            guard let phone else { throw BurrowError.invalid }
            return phone
        }

        func stop() async {
            await net.stop()
            await boards.stop()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test func anOpenedIdentityComesBackReadyWithItsNameAndDevice() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        let person = ana.identity.me
        await ana.close()

        guard case .ready(let again) = try await place.open("Ana") else { Issue.record("not ready after create"); return }
        #expect(again.identity.me == person)
        #expect(await MainActor.run { again.identity.devices.all.map(\.name) } == ["Ana's Mac"])
        await again.close()
        await #expect(throws: BurrowError.self) { try await again.conversations.messages(of: ["test.kind"], in: .own) }
        await place.stop()
    }

    @Test func aRecoveryPhraseCanBeShownAgainUntilItIsSaved() async throws {
        let place = try await Place.start()
        guard case .needsSetup(let setup) = try await place.open("Ana") else { Issue.record("a new folder should need setup"); return }
        let new = try await setup.create(Profile(name: "Ana"), deviceName: "Ana's Mac")
        await new.burrow.close()

        guard case .ready(let again) = try await place.open("Ana") else { Issue.record("not ready after create"); return }
        #expect(try await again.identity.unsavedRecoveryPhrase() == new.recoveryPhrase)
        try await again.identity.confirmRecoveryPhraseSaved()
        await again.close()

        guard case .ready(let later) = try await place.open("Ana") else { Issue.record("not ready after the phrase was saved"); return }
        #expect(try await later.identity.unsavedRecoveryPhrase() == nil)
        await later.close()
        await place.stop()
    }

    @Test func yourOwnProfileReadsBackAndSaysWhenItChanges() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        #expect(await ana.identity.myProfile().name == "Ana")
        var events = ana.events().makeAsyncIterator()
        try await ana.identity.updateProfile(Profile(name: "Ana B", appFields: ["app.picture": Data("hare".utf8)]))
        while let event = await events.next() {
            if case .profileChanged(let person) = event, person == ana.identity.me { break }
        }
        let profile = await ana.identity.myProfile()
        #expect(profile.name == "Ana B")
        #expect(profile.appFields["app.picture"] == Data("hare".utf8))
        await ana.close()
        await place.stop()
    }

    @Test func aClosedIdentityIsForgottenWithoutOpeningIt() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        await ana.close()
        let configuration = BurrowConfiguration(folder: place.root.appending(path: "Ana"), secrets: .files, identityName: "player")
        #expect(try Burrow.forget(configuration))
        #expect(!FileManager.default.fileExists(atPath: place.root.appending(path: "Ana/player").path))
        #expect(!FileManager.default.fileExists(atPath: place.root.appending(path: "Ana/player/secrets").path))
        guard case .needsSetup = try await place.open("Ana") else { Issue.record("a forgotten identity should need setup"); return }
        #expect(try Burrow.forget(configuration))
        await place.stop()
    }

    @Test func aKeeperWithOtherDevicesIsNotForgotten() async throws {
        let place = try await Place.start()
        let mac = try await place.create("Ana")
        guard case .needsSetup(let setup) = try await place.open("Ana-phone") else { Issue.record("a new folder should need setup"); return }
        let joining = setup.link(deviceName: "Ana's Phone")
        var steps = joining.steps.makeAsyncIterator()
        guard case .showCode(let code) = try await steps.next() else { Issue.record("no code"); return }
        let scanning = mac.identity.addDevice(scanned: code)
        var macSteps = scanning.steps.makeAsyncIterator()
        guard case .compare = try await macSteps.next(), case .compare = try await steps.next() else { Issue.record("no words"); return }
        await scanning.confirm(wordsMatch: true)
        await joining.confirm(wordsMatch: true)
        var phone: Burrow?
        while let step = try await steps.next() {
            if case .ready(let burrow) = step { phone = burrow }
        }
        try await until { await MainActor.run { mac.identity.devices.all.count } == 2 }
        await try #require(phone).close()
        await mac.close()

        let keeper = BurrowConfiguration(folder: place.root.appending(path: "Ana"), secrets: .files, identityName: "player")
        #expect(throws: BurrowError.notAllowed) { try Burrow.forget(keeper) }
        #expect(FileManager.default.fileExists(atPath: place.root.appending(path: "Ana/player").path))
        #expect(try !Burrow.forget(BurrowConfiguration(folder: place.root.appending(path: "Ana-phone"), secrets: .files, identityName: "player")))
        #expect(!FileManager.default.fileExists(atPath: place.root.appending(path: "Ana-phone/player").path))
        await place.stop()
    }

    @Test func anIdentityStartsWithEveryServerOutOfReach() async throws {
        let unreachable = try #require(URL(string: "http://127.0.0.1:9"))
        let folder = FileManager.default.temporaryDirectory.appending(path: "burrow-offline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let configuration = BurrowConfiguration(folder: folder, secrets: .files, network: NetworkOptions(mainlineDHT: false, proxy: .none, localDiscovery: false, mail: false))
        let defaults = ServerDefaults(servers: [.relays: [unreachable], .nostrRelays: [try #require(URL(string: "ws://127.0.0.1:9"))], .pkarrRelays: [unreachable]])
        guard case .needsSetup(let setup) = try await Burrow.open(configuration, defaults: defaults) else { Issue.record("a new folder should need setup"); return }
        let burrow = try await setup.create(Profile(name: "Ana"), deviceName: "Ana's Mac").burrow
        #expect(try await burrow.friends.makeInvite(uses: 1, validFor: .seconds(60)).link.absoluteString.isEmpty == false)
        await burrow.close()
    }

    @Test func anInviteMadeRightAfterOpeningCarriesARelayBehindASlowProxy() async throws {
        let place = try await Place.start()
        let proxy = try await TestProxy.start(.http, opening: .milliseconds(3500))
        let ana = try await place.create("Ana", proxy: .http(proxy.url))
        let invite = try await ana.friends.makeInvite(uses: 1, validFor: .seconds(3600))
        #expect(InviteLink(invite.link)?.address?.relays == [place.net.relayURL.absoluteString])
        await ana.close()
        await place.stop()
    }

    @Test func twoPeopleBecomeFriendsAndTalk() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        let ben = try await place.create("Ben")
        let heard = ana.events()

        try await place.befriend(ana, ben)

        _ = try await ben.conversations.send(Draft(.text("hello from the real assembly")), to: .pair(ana.identity.me))
        var received: String?
        for await event in heard {
            if case .messageReceived(let message, _, _) = event, case .text(let text) = message.content {
                received = text
                break
            }
        }
        #expect(received == "hello from the real assembly")

        let room = try await ana.live.openRoom(access: .allFriends, guestLimit: nil)
        let joined = try await ben.live.join(room.ticket)
        var arriving = room.messages.makeAsyncIterator()
        try await joined.send(Data("ready".utf8), to: .everyone)
        #expect(await arriving.next()?.bytes == Data("ready".utf8))
        await joined.leave()
        await room.close()
        await ana.close()
        await ben.close()
        await place.stop()
    }

    @Test func aProfilePictureIsFetchedByAFriendWithNoMessageAtAll() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        let ben = try await place.create("Ben")
        try await place.befriend(ana, ben)

        let picture = Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
        try FileManager.default.createDirectory(at: place.files(of: "Ana"), withIntermediateDirectories: true)
        try picture.write(to: place.files(of: "Ana").appending(path: "picture.jpg"))
        let location = FileLocation(root: "app", path: "picture.jpg")
        let reference = try await ana.files.add(.inPlace(location), readers: .messageReaders)
        #expect(reference == FileRef(of: picture))
        try await ana.identity.updateProfile(Profile(name: "Ana", avatar: reference))

        try await until { await MainActor.run { ben.friends.directory.person(ana.identity.me)?.profile.avatar } == reference }
        let fetch = ben.files.fetch(reference, to: FileLocation(root: "app", path: "ana.jpg"))
        var progress = fetch.progress.makeAsyncIterator()
        while let step = await progress.next(), step.state != .done {}
        #expect(try Data(contentsOf: place.files(of: "Ben").appending(path: "ana.jpg")) == picture)

        await ana.close()
        await ben.close()
        await place.stop()
    }

    @Test func twoIdentitiesOfOneFolderAreOpenAtOnce() async throws {
        let place = try await Place.start()
        let ana = try await place.create("shared", identity: "ana")
        let ben = try await place.create("shared", identity: "ben")
        #expect(ana.identity.me != ben.identity.me)
        try await place.befriend(ana, ben)

        let picture = Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
        let files = place.files(of: "shared")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try picture.write(to: files.appending(path: "picture.jpg"))
        let reference = try await ana.files.add(.inPlace(FileLocation(root: "app", path: "picture.jpg")), readers: .messageReaders)
        try await ana.identity.updateProfile(Profile(name: "Ana", avatar: reference))
        try await until { await MainActor.run { ben.friends.directory.person(ana.identity.me)?.profile.avatar } == reference }
        var progress = ben.files.fetch(reference, to: FileLocation(root: "app", path: "copy.jpg")).progress.makeAsyncIterator()
        while let step = await progress.next(), step.state != .done {}
        #expect(try Data(contentsOf: files.appending(path: "copy.jpg")) == picture)

        await ana.close()
        #expect(try Burrow.forget(place.configuration("shared", identity: "ana")))
        let mine = try await ben.conversations.send(Draft(.text("still here")), to: .own)
        await ben.close()
        guard case .ready(let again) = try await place.open("shared", identity: "ben") else { Issue.record("the other identity was lost"); return }
        #expect(again.identity.me == ben.identity.me)
        let view = await again.conversations.open(.own)
        try await view.loadOlder()
        #expect(await MainActor.run { view.messages.map(\.id) } == [mine])
        #expect(try Data(contentsOf: files.appending(path: "picture.jpg")) == picture)
        await again.close()
        await place.stop()
    }

    @Test func aSecondDeviceLinksByScanningItsCode() async throws {
        let place = try await Place.start()
        let mac = try await place.create("Ana")
        guard case .needsSetup(let setup) = try await place.open("Ana-phone") else { Issue.record("a new folder should need setup"); return }

        let joining = setup.link(deviceName: "Ana's Phone")
        var steps = joining.steps.makeAsyncIterator()
        guard case .showCode(let code) = try await steps.next() else { Issue.record("no code"); return }
        let scanning = mac.identity.addDevice(scanned: code)
        var macSteps = scanning.steps.makeAsyncIterator()
        guard case .compare(let seenByMac) = try await macSteps.next(), case .compare(let seenByPhone) = try await steps.next() else { Issue.record("no words"); return }
        #expect(seenByMac == seenByPhone)
        await scanning.confirm(wordsMatch: true)
        await joining.confirm(wordsMatch: true)

        var phone: Burrow?
        while let step = try await steps.next() {
            if case .ready(let burrow) = step { phone = burrow }
        }
        let joined = try #require(phone)
        #expect(joined.identity.me == mac.identity.me)
        try await until { await MainActor.run { mac.identity.devices.all.count } == 2 }
        await joined.close()
        await mac.close()
        await place.stop()
    }

    @Test func aSecondDeviceHasItsPersonsDataWhenItIsReady() async throws {
        let place = try await Place.start()
        let mac = try await place.create("Ana")
        let invite = try await mac.friends.makeInvite(uses: 1, validFor: .seconds(600))
        let phone = try await place.link("Ana-phone", to: mac)
        #expect(await phone.identity.myProfile().name == "Ana")
        #expect(await phone.friends.invites().map(\.id) == [invite.id])
        await phone.close()
        await mac.close()
        await place.stop()
    }

    @Test func aDeviceLinkedThroughANonKeeperHasItsPersonsDataWhenItIsReady() async throws {
        let place = try await Place.start()
        let mac = try await place.create("Ana")
        let invite = try await mac.friends.makeInvite(uses: 1, validFor: .seconds(600))
        let phone = try await place.link("Ana-phone", to: mac)
        let tablet = try await place.link("Ana-tablet", to: phone, approvedBy: mac)
        #expect(tablet.identity.me == mac.identity.me)
        #expect(await tablet.identity.myProfile().name == "Ana")
        #expect(await tablet.friends.invites().map(\.id) == [invite.id])
        await tablet.close()
        await phone.close()
        await mac.close()
        await place.stop()
    }

    @Test func aDeviceThatWasRemovedLinksAgainAndHasItsPersonsDataAgain() async throws {
        let place = try await Place.start()
        let mac = try await place.create("Ana")
        let phone = try await place.link("Ana-phone", to: mac)
        let before = phone.identity.thisDevice
        try await mac.identity.removeDevice(before)
        _ = try await phone.identity.forgetThisDevice()
        await phone.close()
        try await until { await MainActor.run { mac.identity.devices.all.count } == 1 }
        let invite = try await mac.friends.makeInvite(uses: 1, validFor: .seconds(600))

        let again = try await place.link("Ana-phone", to: mac)
        #expect(again.identity.me == mac.identity.me)
        #expect(again.identity.thisDevice != before)
        #expect(await again.identity.myProfile().name == "Ana")
        #expect(await again.friends.invites().map(\.id).contains(invite.id))
        try await until { await MainActor.run { mac.identity.devices.all.count } == 2 }
        await again.close()
        await mac.close()
        await place.stop()
    }

    @Test func aSecondDeviceKnowsTheFriendsAndHistoryOfItsPerson() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        let ben = try await place.create("Ben")
        try await place.befriend(ana, ben)
        _ = try await ben.conversations.send(Draft(.text("before the phone")), to: .pair(ana.identity.me))
        let anaView = await ana.conversations.open(.pair(ben.identity.me))
        try await until { await MainActor.run { anaView.messages.count } == 1 }

        let phone = try await place.link("Ana-phone", to: ana)
        #expect(await MainActor.run { phone.friends.directory.person(ben.identity.me)?.relation } == .friend)
        let phoneView = await phone.conversations.open(.pair(ben.identity.me))
        try await phoneView.loadOlder()
        try await until { await MainActor.run { phoneView.messages.count } == 1 }

        await phone.close()
        await ana.close()
        await ben.close()
        await place.stop()
    }

    @Test func aFriendAddedWhileASecondDeviceIsOnlineReachesItWithTheFriendsHistory() async throws {
        let place = try await Place.start()
        let ana = try await place.create("Ana")
        let ben = try await place.create("Ben")
        let phone = try await place.link("Ana-phone", to: ana)
        try await place.befriend(ana, ben)
        _ = try await ben.conversations.send(Draft(.text("after the phone")), to: .pair(ana.identity.me))
        let phoneView = await phone.conversations.open(.pair(ben.identity.me))
        try await until(.seconds(45)) {
            try await phoneView.loadOlder()
            return await MainActor.run { phoneView.messages.count } == 1
        }

        await phone.close()
        await ana.close()
        await ben.close()
        await place.stop()
    }

    @Test func devicesThatCloseAndOpenAgainInOneAppAreWhereTheyWereBefore() async throws {
        let place = try await Place.start()
        let mac = try await place.create("Ana")
        let phone = try await place.link("Bea", to: mac)
        let before = (try whereabouts(of: mac), try whereabouts(of: phone))
        #expect(!before.0.isEmpty && !before.1.isEmpty)
        await phone.close()
        await mac.close()
        guard case .ready(let macAgain) = try await place.open("Ana"), case .ready(let phoneAgain) = try await place.open("Bea") else { throw BurrowError.invalid }
        #expect(try whereabouts(of: macAgain) == before.0)
        #expect(try whereabouts(of: phoneAgain) == before.1)
        await phoneAgain.close()
        await macAgain.close()
        await place.stop()
    }

    private func whereabouts(of burrow: Burrow) throws -> Set<String> {
        Set(try #require(burrow.network as? NetworkArea).network.address.direct)
    }
}

func until(_ timeout: Duration = .seconds(30), _ condition: @Sendable () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    throw BurrowError.unreachable
}
