import BurrowCore
import Foundation
import Testing
@testable import BurrowSync

@Suite struct PairCopyTests {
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
}
