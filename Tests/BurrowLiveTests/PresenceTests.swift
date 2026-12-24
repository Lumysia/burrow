import BurrowCore
@testable import BurrowLive
import BurrowTestWorld
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct PresenceTests {
    let world = World.live()
    let playing = KindDescriptor(name: "test.playing", category: .status(.ownAndFriends, expiry: .seconds(30)), maximumBytes: 256, retention: .forever)
    let mine = KindDescriptor(name: "test.mine", category: .status(.own, expiry: .seconds(30)), maximumBytes: 256, retention: .forever)

    @Test func aFriendSeesWhatIAmDoingAndWhenISignedOff() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let events = ben.events
        try await world.befriend(ana, ben)
        #expect(try await eventually { await ben.presence(of: ana.peer.person) == .online(nil) })

        try await ana.live.setActivity(Data("racing".utf8))
        #expect(try await eventually { await ben.presence(of: ana.peer.person) == .online(Activity(payload: Data("racing".utf8))) })
        var heard = false
        for await event in events {
            if case .presenceChanged(let person, .online(let activity)) = event, person == ana.peer.person, activity?.payload == Data("racing".utf8) {
                heard = true
                break
            }
        }
        #expect(heard)

        await ana.setOnline(false)
        #expect(try await eventually {
            guard case .offline(let seen) = await ben.presence(of: ana.peer.person) else { return false }
            return seen == Date(timeIntervalSince1970: TimeInterval(world.now) / 1000)
        })
    }

    @Test func whenAFriendWasLastSeenReachesMyOtherDevices() async throws {
        let phone = try await world.person(named: "Ana")
        let tablet = try await world.device(of: phone)
        let ben = try await world.person(named: "Ben")
        try await world.befriend(phone, ben)
        await tablet.engine.catchUp()
        #expect(try await eventually { await tablet.relation(of: ben.peer.person) == .friend })
        #expect(try await eventually { await phone.presence(of: ben.peer.person)?.isOnline == true })
        let signedOff = Date(timeIntervalSince1970: TimeInterval(world.now) / 1000)

        await ben.setOnline(false)
        await phone.live.close()
        await phone.engine.catchUp()
        #expect(try await eventually { await tablet.presence(of: ben.peer.person) == .offline(lastSeen: signedOff) })
    }

    @Test func myOtherDevicesShowWhatTheyAreDoingAndWhenTheyWereLastSeen() async throws {
        let phone = try await world.person(named: "Ana")
        let tablet = try await world.device(of: phone)
        _ = try await tablet.network.link(to: phone.peer)
        #expect(try await eventually { await tablet.presence(ofDevice: phone.peer) == .online(nil) })
        #expect(await tablet.presence(ofDevice: tablet.peer) == .online(nil))

        try await phone.live.setHiddenFromFriends(true)
        try await phone.live.setActivity(Data("racing".utf8))
        #expect(try await eventually { await tablet.presence(ofDevice: phone.peer) == .online(Activity(payload: Data("racing".utf8))) })
        #expect(try await eventually { await phone.presence(ofDevice: phone.peer) == .online(Activity(payload: Data("racing".utf8))) })

        let signedOff = Date(timeIntervalSince1970: TimeInterval(world.now) / 1000)
        await phone.setOnline(false)
        #expect(try await eventually { await tablet.presence(ofDevice: phone.peer) == .offline(lastSeen: signedOff) })
    }

    @Test func aDeviceTellsMyOtherDevicesWhenItWasLastUsedWhileTheyWereAway() async throws {
        let phone = try await world.person(named: "Ana")
        let tablet = try await world.device(of: phone)
        _ = try await tablet.network.link(to: phone.peer)
        #expect(try await eventually { await tablet.presence(ofDevice: phone.peer) == .online(nil) })
        await tablet.setOnline(false)
        #expect(try await eventually { await tablet.presence(ofDevice: phone.peer)?.isOnline == false })

        world.advance(seconds: 600)
        let lastUsed = Date(timeIntervalSince1970: TimeInterval(world.now) / 1000)
        await phone.live.close()
        await tablet.setOnline(true)
        await phone.engine.catchUp()
        await tablet.engine.catchUp()
        #expect(try await eventually { await tablet.presence(ofDevice: phone.peer) == .offline(lastSeen: lastUsed) })
    }

    @Test func theMostActiveDeviceSpeaksForThePerson() async throws {
        let phone = try await world.person(named: "Ana")
        let tablet = try await world.device(of: phone)
        let ben = try await world.person(named: "Ben")
        try await world.befriend(phone, ben)
        await tablet.engine.catchUp()
        _ = try await ben.network.link(to: tablet.peer)
        try await tablet.live.setActivity(Data("building".utf8))
        #expect(try await eventually { await ben.presence(of: phone.peer.person) == .online(Activity(payload: Data("building".utf8))) })

        await tablet.setOnline(false)
        #expect(try await eventually { await ben.presence(of: phone.peer.person) == .online(nil) })
    }

    @Test func hidingOnOneDeviceHidesEveryDeviceFromFriendsButNotFromEachOther() async throws {
        let phone = try await world.person(named: "Ana")
        let tablet = try await world.device(of: phone)
        let ben = try await world.person(named: "Ben")
        for node in [phone, tablet, ben] { try await node.engine.register([playing]) }
        try await world.befriend(phone, ben)
        try await phone.live.publish(Data("level 3".utf8), key: "", as: playing.name)
        #expect(try await eventually { await ben.statuses(playing).count == 1 })

        try await tablet.live.setHiddenFromFriends(true)
        await tablet.engine.catchUp()
        #expect(try await eventually { await ben.presence(of: phone.peer.person)?.isOnline == false })
        #expect(await ben.statuses(playing).isEmpty)
        _ = try await tablet.network.link(to: phone.peer)
        #expect(try await eventually { await tablet.statuses(playing).map(\.peer) == [phone.peer] })

        try await phone.live.setHiddenFromFriends(false)
        #expect(try await eventually { await ben.statuses(playing).count == 1 })
    }

    @Test func ownStatusesStayWithOwnDevicesAndStrangersGetNothing() async throws {
        let phone = try await world.person(named: "Ana")
        let tablet = try await world.device(of: phone)
        let ben = try await world.person(named: "Ben")
        let cleo = try await world.person(named: "Cleo")
        for node in [phone, tablet, ben, cleo] { try await node.engine.register([playing, mine]) }
        try await world.befriend(phone, ben)
        _ = try await cleo.network.link(to: phone.peer)
        _ = try await tablet.network.link(to: phone.peer)
        try await phone.live.publish(Data("draft".utf8), key: "a", as: mine.name)
        try await phone.live.publish(Data("level 3".utf8), key: "", as: playing.name)

        #expect(try await eventually { await tablet.statuses(mine).count == 1 })
        #expect(try await eventually { await tablet.statuses(playing).count == 1 })
        #expect(try await eventually { await ben.statuses(playing).count == 1 })
        #expect(await ben.statuses(mine).isEmpty)
        #expect(await cleo.statuses(playing).isEmpty)
        #expect(await cleo.presence(of: phone.peer.person) == nil)
    }

    @Test func aRemovedFriendStopsSeeingMeWhileTheLinkStays() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        for node in [ana, ben] { try await node.engine.register([playing]) }
        try await world.befriend(ana, ben)
        try await ana.live.publish(Data("level 3".utf8), key: "", as: playing.name)
        try await ben.live.publish(Data("level 9".utf8), key: "", as: playing.name)
        #expect(try await eventually { await ben.statuses(playing).count == 2 })
        #expect(try await eventually { await ana.statuses(playing).count == 2 })

        try await ana.area.remove(ben.peer.person)
        #expect(try await eventually { await ana.statuses(playing).count == 1 })
        #expect(try await eventually { await ben.statuses(playing).count == 1 })
        _ = try await ana.network.link(to: ben.peer)
        try await ana.live.publish(Data("level 4".utf8), key: "", as: playing.name)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await ben.statuses(playing).map(\.peer) == [ben.peer])
    }

    @Test func aStatusGoesAwayWhenItExpiresOrIsCleared() async throws {
        let brief = KindDescriptor(name: "test.brief", category: .status(.ownAndFriends, expiry: .milliseconds(300)), maximumBytes: 256, retention: .forever)
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        for node in [ana, ben] { try await node.engine.register([brief, playing]) }
        try await world.befriend(ana, ben)
        try await ana.live.publish(Data("ping".utf8), key: "", as: brief.name)
        try await ana.live.publish(Data("level 3".utf8), key: "", as: playing.name)
        #expect(try await eventually { await ben.statuses(playing).count == 1 })
        #expect(try await eventually { await ben.statuses(brief).isEmpty })
        #expect(await ana.statuses(brief).isEmpty)

        try await ana.live.publish(nil, key: "", as: playing.name)
        #expect(try await eventually { await ben.statuses(playing).isEmpty })
        await #expect(throws: BurrowError.tooLarge(limit: 256)) { try await ana.live.publish(Data(count: 257), key: "", as: playing.name) }
        await #expect(throws: BurrowError.unregisteredKind("test.unknown")) { try await ana.live.publish(Data(), key: "", as: "test.unknown") }
    }
}
