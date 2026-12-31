import BurrowCore
import BurrowFake
import Foundation
import Testing

@MainActor
struct LiveTests {
    let fake = FakeBurrow(.sample)
    let topic = RoomTopic(bytes: Data("racer 1.2".utf8))

    func guest() -> PeerDevice { PeerDevice(person: .random(), device: .random()) }

    @Test func whatAFriendSharesIsReadUnderTheirName() async throws {
        let scores = LatestRecords<String, String>("scores", readers: .ownAndFriends, maximumBytes: 64)
        try await fake.burrow.data.register([scores])
        let friend = PersonID.random()
        var changed = fake.burrow.data.others(changing: scores).makeAsyncIterator()
        await Task.yield()
        try fake.share(["rank": "1500"], in: scores, from: friend)
        #expect(await changed.next() == friend)
        #expect(try await fake.burrow.data.of(friend).values(in: scores) == ["rank": "1500"])
        #expect(try await fake.burrow.data.values(in: scores).isEmpty)
        try await fake.burrow.data.set("900", for: "rank", in: scores)
        #expect(try await fake.burrow.data.of(fake.me).values(in: scores) == ["rank": "900"])
    }

    @Test func aFriendsSetAndStatusAreReadTyped() async throws {
        let played = GrowingSet<String>("played", readers: .ownAndFriends, maximumBytes: 64)
        let playing = StatusKind<String>("playing", readers: .ownAndFriends, expiry: .seconds(60), maximumBytes: 64)
        try await fake.burrow.data.register([played, playing])
        let friend = guest()
        try fake.share(["kart", "island"], in: played, from: friend.person)
        #expect(try await fake.burrow.data.of(friend.person).elements(in: played) == ["kart", "island"])
        var entries = fake.burrow.data.entries(of: playing).makeAsyncIterator()
        #expect(await entries.next()?.isEmpty == true)
        try fake.setStatus("kart", in: playing, from: friend)
        #expect(await entries.next()?.map(\.value) == ["kart"])
    }

    @Test func aFriendRoomLetsAValidTicketInWithoutTheHost() async throws {
        let room = try await fake.burrow.live.openRoom(access: .allFriends, guestLimit: 2)
        var members = room.members.makeAsyncIterator()
        #expect(await members.next()?.map(\.isHost) == [true])
        let first = guest()
        try await fake.knock(on: room.id, from: first)
        #expect(await members.next()?.last?.peer == first)
        try await room.setAccess(.inviteOnly)
        #expect(room.access == .inviteOnly)
        let leaked = room.ticket
        let renewed = try await room.renewTicket()
        #expect(renewed != leaked)
        await #expect(throws: BurrowError.notAllowed) { try await fake.burrow.live.join(leaked) }
        let joined = try await fake.burrow.live.join(renewed)
        var atHost = room.messages.makeAsyncIterator()
        var atGuest = joined.messages.makeAsyncIterator()
        try await joined.send(Data("hi".utf8), to: .member(joined.host))
        #expect(await atHost.next()?.bytes == Data("hi".utf8))
        try await room.send(Data("all".utf8), to: .everyone)
        #expect(await atGuest.next()?.bytes == Data("all".utf8))
        await #expect(throws: BurrowError.full) { try await fake.knock(on: room.id, from: guest()) }
        await room.remove(first)
        await #expect(throws: BurrowError.notAllowed) { try await fake.knock(on: room.id, from: first) }
    }

    @Test func voiceInARoomReachesTheOthersInItUntilTheHostTurnsItOff() async throws {
        let room = try await fake.burrow.live.openRoom(access: .allFriends, guestLimit: nil)
        let atGuest = try await fake.burrow.live.join(room.ticket)
        let (host, line) = (try await room.joinVoice(), try await atGuest.joinVoice())
        let frame = VoiceFrame(number: 1, loudness: 80, bytes: Data([1]))
        line.send(frame)
        var packets = host.packets.makeAsyncIterator()
        #expect(await packets.next()?.frame == frame)
        await room.setVoiceAllowed(false)
        #expect(await packets.next() == nil)
        await #expect(throws: BurrowError.notAllowed) { try await atGuest.joinVoice() }
    }

    @Test func aPublicRoomIsListedByTopicAndAsksTheHost() async throws {
        var listings = fake.burrow.live.publicRooms(in: [topic]).makeAsyncIterator()
        #expect(await listings.next() == [])
        let room = try await fake.burrow.live.openPublicRoom(topics: [topic], details: Data("4 seats".utf8), guestLimit: nil)
        let listed = try #require(await listings.next())
        #expect(listed.count == 1 && listed[0].details == Data("4 seats".utf8))
        var requests = room.requests.makeAsyncIterator()
        var members = room.members.makeAsyncIterator()
        _ = await members.next()
        let stranger = guest()
        try await fake.knock(on: room.id, from: stranger)
        let request = try #require(await requests.next())
        #expect(request.guest == stranger)
        try await room.approve(request)
        let seated = try #require(await members.next()?.last)
        #expect(seated.peer == stranger)
        #expect(seated.path.map { if case .relay = $0.route { true } else { false } } == true)
        await #expect(throws: BurrowError.tooLarge(limit: Limits.roomDetailsBytes)) {
            try await room.update(details: Data(count: Limits.roomDetailsBytes + 1))
        }
        await room.close()
        var afterClose = fake.burrow.live.publicRooms(in: [topic]).makeAsyncIterator()
        #expect(await afterClose.next() == [])
    }

    @Test func aFriendsCallRingsUntilItIsDeclinedOrJoined() async throws {
        let calls = fake.burrow.calls
        let friend = try #require(fake.directory.friends.first { !$0.isMuted }).id
        let scope = Scope.pair(friend)
        var rings = calls.ringing.makeAsyncIterator()
        #expect(await rings.next() == [])
        let theirs = try fake.joinCall(as: friend)
        #expect(await rings.next()?.map(\.scope) == [scope])
        try await calls.decline(scope)
        #expect(await rings.next() == [])
        let mine = try await calls.join(scope)
        var packets = mine.packets.makeAsyncIterator()
        theirs.send(VoiceFrame(number: 3, loudness: 50, bytes: Data([1])))
        #expect(await packets.next()?.frame.number == 3)
        var shares = mine.shares.makeAsyncIterator()
        #expect(await shares.next() == [])
        let game = try theirs.share(Data([1]))
        let sharer = try #require(await shares.next()?.first?.from)
        let watched = mine.watch(sharer)
        game.setPad(PeerDevice(person: fake.me, device: fake.thisDevice), true)
        watched.sendInput(Data([2]))
        game.send(GamePicture(time: 1, isWhole: true, bytes: Data([3])))
        game.stop()
        var (inputs, pictures) = (game.inputs.makeAsyncIterator(), watched.pictures.makeAsyncIterator())
        #expect(await inputs.next()?.state == Data([2]))
        #expect(await pictures.next()?.bytes == Data([3]))
        #expect(await pictures.next() == nil)
        var people = calls.people(in: scope).makeAsyncIterator()
        #expect(await people.next()?.map(\.peer.person) == [friend, fake.me])
        await #expect(throws: BurrowError.invalid) { try await calls.join(.own) }
    }

    @Test func aFullCallTakesNobodyElseAndLeavesTheOneBefore() async throws {
        let calls = fake.burrow.calls
        let friend = try #require(fake.directory.friends.first { !$0.isMuted }).id
        let group = try #require(fake.directory.groups.values.first { $0.myRole != nil }).id
        for _ in 0..<8 { try fake.joinCall(as: .random(), in: .group(group)) }
        let line = try await calls.join(.pair(friend))
        await #expect(throws: BurrowError.full) { try await calls.join(.group(group)) }
        var people = line.people.makeAsyncIterator()
        #expect(await people.next()?.map(\.peer.person) == [fake.me])
    }

    @Test func serverListsKeepTheirDefaultsAndTheLastRelay() async throws {
        let network = fake.burrow.network
        let defaults = await network.settings().servers[.relays] ?? []
        #expect(defaults.count > 1 && defaults.allSatisfy(\.isDefault))
        let own = URL(string: "https://relay.home.example")!
        #expect(await network.probe(URL(string: "wss://relay.home.example")!, for: .relays) != .reachable(latency: .milliseconds(40)))
        await #expect(throws: BurrowError.invalid) { try await network.add(URL(string: "ftp://relay.home.example")!, to: .relays, token: nil) }
        try await network.add(own, to: .relays, token: "relay token")
        let added = try #require(await network.settings().servers[.relays]?.first { $0.url == own })
        #expect(added.hasToken && !added.isDefault)
        for server in defaults { try await network.remove(server.url, from: .relays) }
        await #expect(throws: BurrowError.notAllowed) { try await network.remove(own, from: .relays) }
        try await network.restoreDefaults(.relays)
        #expect(await network.settings().servers[.relays] == defaults)
        let address = try await network.replaceMailAccount()
        #expect(await network.settings().mailAddress == address)
    }
}
