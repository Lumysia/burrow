import BurrowCore
import BurrowFake
import Foundation
import Testing

@MainActor
struct ReviewRegressionTests {
    let fake = FakeBurrow(.fresh("Ren"))
    let topic = RoomTopic(bytes: Data("racer 1.2".utf8))

    func guest() -> PeerDevice { PeerDevice(person: .random(), device: .random()) }


    @Test func equalRecordKeysMatchWhateverTheirSpelling() async throws {
        let names = RecordSet<String>("test.names", readers: .own, maximumBytes: 64)
        let notes = LatestRecords<String, Int>("test.notes", readers: .own, maximumBytes: 64)
        let zeros = RecordSet<Double>("test.zeros", readers: .own, maximumBytes: 64)
        let data = fake.burrow.data
        try await data.register([names, notes, zeros])
        try await data.insert("caf\u{e9}", into: names)
        try await data.remove("cafe\u{301}", from: names)
        #expect(try await data.elements(in: names).isEmpty)
        try await data.set(1, for: "caf\u{e9}", in: notes)
        try await data.set(2, for: "cafe\u{301}", in: notes)
        #expect(try await data.values(in: notes) == ["caf\u{e9}": 2])
        try await data.set(nil, for: "caf\u{e9}", in: notes)
        #expect(try await data.values(in: notes).isEmpty)
        try await data.insert(0.0, into: zeros)
        try await data.remove(-0.0, from: zeros)
        #expect(try await data.elements(in: zeros).isEmpty)
    }

    @Test func aKindBiggerThanOneEntryIsRefusedAsTheRealRegistryDoes() async throws {
        let big = RecordSet<String>("test.big", readers: .own, maximumBytes: Limits.kindBytes + 1)
        await #expect(throws: BurrowError.tooLarge(limit: Limits.kindBytes)) { try await fake.burrow.data.register([big]) }
        try await fake.burrow.data.register([RecordSet<String>("test.big", readers: .own, maximumBytes: Limits.kindBytes)])
    }

    @Test func backfillBeforeTheLoadedPageDoesNotSkipTheRest() async throws {
        let me = PeerDevice(person: fake.me, device: .random())
        await fake.backfill(.own, from: me, messages: 120, step: .zero)
        let view = await fake.burrow.conversations.open(.own)
        try await view.loadOlder()
        #expect(view.messages.count == 50)
        await fake.backfill(.own, from: me, messages: 1, step: .zero)
        while view.hasOlder { try await view.loadOlder() }
        #expect(view.messages.count == 121)
    }

    @Test func oneRoomHasOneIDEverywhere() async throws {
        var listings = fake.burrow.live.publicRooms(in: [topic]).makeAsyncIterator()
        _ = await listings.next()
        let open = try await fake.burrow.live.openPublicRoom(topics: [topic], details: Data(), guestLimit: 3)
        #expect(await listings.next()?.first?.id == open.id)
        let friendRoom = try await fake.burrow.live.openRoom(access: .allFriends, guestLimit: nil)
        #expect(try await fake.burrow.live.join(friendRoom.ticket).id == friendRoom.id)
    }

    @Test func aPublicListingFollowsItsGuestsAndLimit() async throws {
        let room = try await fake.burrow.live.openPublicRoom(topics: [topic], details: Data(), guestLimit: 3)
        var requests = room.requests.makeAsyncIterator()
        let stranger = guest()
        try await fake.knock(on: room.id, from: stranger)
        try await room.approve(try #require(await requests.next()))
        try await room.setGuestLimit(2)
        var before = fake.burrow.live.publicRooms(in: [topic]).makeAsyncIterator()
        let listed = try #require(await before.next()?.first)
        #expect(listed.guests == 1 && listed.guestLimit == 2)
        await room.remove(stranger)
        var after = fake.burrow.live.publicRooms(in: [topic]).makeAsyncIterator()
        #expect(try #require(await after.next()?.first).guests == 0)
    }

    @Test func leavingAFriendRoomFreesTheSeat() async throws {
        let room = try await fake.burrow.live.openRoom(access: .allFriends, guestLimit: 1)
        let joined = try await fake.burrow.live.join(room.ticket)
        await joined.leave()
        _ = try await fake.burrow.live.join(room.ticket)
    }

    @Test func eachServerListKeepsItsOwnEntries() async throws {
        let url = URL(string: "https://relay.home.example")!
        try await fake.burrow.network.add(url, to: .relays, token: "relay token")
        try await fake.burrow.network.add(url, to: .pkarrRelays, token: nil)
        let settings = await fake.burrow.network.settings()
        #expect(settings.servers[.relays]?.first { $0.url == url }?.hasToken == true)
        #expect(settings.servers[.pkarrRelays]?.first { $0.url == url }?.hasToken == false)
    }

    @Test func leavingEndsTheGuestsRoomAndRemovingSaysSo() async throws {
        let room = try await fake.burrow.live.openRoom(access: .allFriends, guestLimit: nil)
        let joined = try await fake.burrow.live.join(room.ticket)
        var members = room.members.makeAsyncIterator()
        let guest = try #require(await members.next()?.last)
        await room.remove(guest.peer)
        #expect(await joined.ended() == .removed)
    }
}
