import BurrowCore
import Foundation
import Testing
@testable import BurrowSync

extension SyncEngine {
    fileprivate func pose(_ change: RecordChange, of kind: KindName, as origin: Origin, in scope: LogScope) throws {
        _ = try database { try write(.record(kind: kind, rule: .perDevice, change: change, origin: origin), to: scope, basis: nil, $0) }
    }
}

@Suite struct PairCopyTests {
    let place = PerDeviceRecords<String>("place", readers: .ownAndFriends, maximumBytes: 64)
    let shown = RecordSet<String>("shown", readers: .ownAndFriends, maximumBytes: 64)

    struct Cast {
        let world: World
        let a: Device
        let b: Device
        let c: Device
        var own: LogScope { .own(a.peer.person) }
        var pair: LogScope { LogScope(.pair(c.peer.person), me: a.peer.person) }
    }

    func cast() async throws -> Cast {
        let world = World()
        let person = world.person()
        let friend = world.person()
        world.befriend(person, friend)
        let cast = Cast(world: world, a: try await world.device(of: person), b: try await world.device(of: person), c: try await world.device(of: friend))
        for device in [cast.a, cast.b, cast.c] { try await device.data.register([shown]) }
        return cast
    }

    func pairState(on device: Device, _ cast: Cast) async throws -> RecordState {
        try await device.recordState("shown", .addRemoveSet, in: cast.pair, of: cast.a.peer.person)
    }

    @Test func aFriendReadsWhatAPersonSharesAndHearsWhoChanged() async throws {
        let cast = try await cast()
        let scores = LatestRecords<String, String>("scores", readers: .ownAndFriends, maximumBytes: 64)
        let diary = LatestRecords<String, String>("diary", readers: .own, maximumBytes: 64)
        for device in [cast.a, cast.b, cast.c] { try await device.data.register([scores, diary]) }
        var changed = cast.c.data.others(changing: scores).makeAsyncIterator()
        try await cast.a.data.set("1500", for: "rank", in: scores)
        try await cast.a.data.set("secret", for: "today", in: diary)
        try await cast.c.deliver(cast.a.held(in: cast.pair))
        let sharer = cast.a.peer.person
        #expect(await changed.next() == sharer)
        #expect(try await cast.c.data.of(sharer).values(in: scores) == ["rank": "1500"])
        #expect(try await cast.c.data.of(sharer).values(in: diary).isEmpty)
        #expect(try await cast.a.data.of(sharer).values(in: scores) == ["rank": "1500"])
        #expect(try await cast.a.data.of(cast.c.peer.person).values(in: scores).isEmpty)
        #expect(try await cast.c.data.values(in: scores).isEmpty)
    }

    @Test func aRemovalReachesTheFriendsCopyEvenWhenTheRemoverNeverSawThatCopy() async throws {
        let cast = try await cast()
        try await cast.a.data.insert("trophy", into: shown)
        try await cast.b.deliver(cast.a.held(in: cast.own))
        #expect(try await cast.b.data.elements(in: shown) == ["trophy"])
        cast.world.advance(days: 75)
        try await cast.b.data.remove("trophy", from: shown)
        try await cast.a.deliver(cast.b.held(in: cast.own))
        try await cast.a.deliver(cast.b.held(in: cast.pair))
        try await cast.b.deliver(cast.a.held(in: cast.pair))
        try await cast.c.deliver(cast.b.held(in: cast.pair, by: cast.b))
        try await cast.c.deliver(cast.a.held(in: cast.pair, by: cast.a))
        for device in [cast.a, cast.b, cast.c] {
            #expect(try await pairState(on: device, cast) == .set([]))
        }
    }

    @Test func aStaleDeviceSeedingAPairCannotBringARemovedItemBackButARealReAddStays() async throws {
        let cast = try await cast()
        try await cast.a.data.insert("trophy", into: shown)
        try await cast.b.deliver(cast.a.held(in: cast.own))
        try await cast.c.deliver(cast.a.held(in: cast.pair))
        try await cast.a.data.remove("trophy", from: shown)
        try await cast.c.deliver(cast.a.held(in: cast.pair))
        #expect(try await pairState(on: cast.c, cast) == .set([]))
        cast.world.advance(days: 75)
        try await cast.b.engine.seed(cast.pair, for: .ownAndFriends)
        try await cast.b.data.insert("medal", into: shown)
        try await cast.b.deliver(cast.a.held(in: cast.own))
        try await cast.b.deliver(cast.a.held(in: cast.pair))
        try await cast.a.deliver(cast.b.held(in: cast.own))
        try await cast.a.deliver(cast.b.held(in: cast.pair))
        try await cast.c.deliver(cast.b.held(in: cast.pair))
        let expected = RecordState.set([try Wire.identity("medal")])
        for device in [cast.a, cast.b, cast.c] {
            #expect(try await pairState(on: device, cast) == expected)
        }
        #expect(try await cast.a.data.elements(in: shown) == ["medal"])
    }

    @Test func aConcurrentReAddOnAnotherDeviceSurvivesTheRemovalInTheFriendsCopy() async throws {
        let cast = try await cast()
        try await cast.a.data.insert("trophy", into: shown)
        try await cast.b.deliver(cast.a.held(in: cast.own))
        try await cast.a.data.remove("trophy", from: shown)
        try await cast.b.data.insert("trophy", into: shown)
        for (from, to) in [(cast.a, cast.b), (cast.b, cast.a)] {
            try await to.deliver(from.held(in: cast.own))
            try await to.deliver(from.held(in: cast.pair))
        }
        try await cast.c.deliver(cast.a.held(in: cast.pair))
        let expected = RecordState.set([try Wire.identity("trophy")])
        for device in [cast.a, cast.b, cast.c] {
            #expect(try await pairState(on: device, cast) == expected)
        }
    }

    @Test func aDeviceCanPassOnWhatAnotherOneSaysAboutItselfButNotChangeIt() async throws {
        let cast = try await cast()
        for device in [cast.a, cast.b, cast.c] { try await device.data.register([place]) }
        try await cast.b.data.set("home", in: place)
        try await cast.a.deliver(cast.b.held(in: cast.own))
        try await cast.a.engine.seed(cast.pair, for: .ownAndFriends)
        try await cast.c.deliver(cast.a.held(in: cast.pair, by: cast.a))
        let sharer = cast.a.peer.person
        #expect(try await cast.c.data.of(sharer).values(in: place) == [cast.b.peer.device: "home"])
        let origin = Origin(dot: Dot(device: cast.b.peer.device, sequence: 900), time: HybridTime(milliseconds: cast.world.state.withLock { $0.now }, counter: 0, device: cast.b.peer.device))
        try await cast.a.engine.pose(.setOwn(try Wire.encode("nowhere")), of: place.descriptor.name, as: origin, in: cast.pair)
        try await cast.a.data.set("work", in: place)
        try await cast.c.deliver(cast.a.held(in: cast.pair, by: cast.a))
        #expect(try await cast.c.data.of(sharer).values(in: place) == [cast.b.peer.device: "home", cast.a.peer.device: "work"])
    }

    @Test func seedingAPairAgainBringsItUpToWhatChangedMeanwhile() async throws {
        let cast = try await cast()
        let scores = LatestRecords<String, String>("scores", readers: .ownAndFriends, maximumBytes: 64)
        for device in [cast.a, cast.c] { try await device.data.register([scores]) }
        try await cast.a.data.set("1500", for: "rank", in: scores)
        try await cast.a.data.insert("trophy", into: shown)
        try await cast.c.deliver(cast.a.held(in: cast.pair))
        cast.world.unfriend(cast.a.peer.person, cast.c.peer.person)
        try await cast.a.data.set("1600", for: "rank", in: scores)
        try await cast.a.data.insert("medal", into: shown)
        try await cast.a.data.remove("trophy", from: shown)
        cast.world.befriend(cast.a.peer.person, cast.c.peer.person)
        try await cast.a.engine.seed(cast.pair, for: .ownAndFriends)
        try await cast.c.deliver(cast.a.held(in: cast.pair))
        #expect(try await cast.c.data.of(cast.a.peer.person).values(in: scores) == ["rank": "1600"])
        #expect(try await pairState(on: cast.c, cast) == .set([try Wire.identity("medal")]))
        let count = try await cast.a.held(in: cast.pair).count
        try await cast.a.engine.seed(cast.pair, for: .ownAndFriends)
        #expect(try await cast.a.held(in: cast.pair).count == count)
    }
}
