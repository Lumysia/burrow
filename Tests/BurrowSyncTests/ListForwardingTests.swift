import BurrowCore
import BurrowTestSupport
import Foundation
@testable import BurrowSync
import Testing

struct ListForwardingTests {
    func holding(_ bytes: Data, on device: Device) {
        device.world.state.withLock { $0.held[device.peer.device, default: []].append(HeldList(id: Suite.one.digest(.linkCode, bytes), bytes: bytes)) }
    }

    func taken(by device: Device) -> [Data] {
        device.world.state.withLock { $0.taken[device.peer.device] ?? [] }
    }

    @Test func aDeviceOfThePersonPassesOnTheListsItHolds() async throws {
        let world = World()
        let person = world.person()
        let phone = try await world.device(of: person)
        let tablet = try await world.device(of: person)
        let list = Data("a friend's list".utf8)
        holding(list, on: phone)
        await tablet.engine.catchUp()
        #expect(try await eventually { taken(by: tablet) == [list] })
        await phone.engine.close()
        await tablet.engine.close()
    }

    @Test func aListIsSentOncePerSession() async throws {
        let world = World()
        let person = world.person()
        let phone = try await world.device(of: person)
        let tablet = try await world.device(of: person)
        holding(Data("one".utf8), on: phone)
        await tablet.engine.catchUp()
        #expect(try await eventually { taken(by: tablet).count == 1 })
        await phone.engine.membershipChanged()
        try await Task.sleep(for: .milliseconds(300))
        #expect(taken(by: tablet).count == 1)
        holding(Data("two".utf8), on: phone)
        await phone.engine.membershipChanged()
        #expect(try await eventually { taken(by: tablet).count == 2 })
        await phone.engine.close()
        await tablet.engine.close()
    }

    @Test func aFriendsDeviceNeitherGetsNorIsTrustedForLists() async throws {
        let world = World()
        let ana = world.person()
        let ben = world.person()
        world.befriend(ana, ben)
        let anaPhone = try await world.device(of: ana)
        let benPhone = try await world.device(of: ben)
        holding(Data("ana's".utf8), on: anaPhone)
        holding(Data("ben's".utf8), on: benPhone)
        await anaPhone.engine.catchUp()
        await benPhone.engine.catchUp()
        try await Task.sleep(for: .seconds(1))
        #expect(taken(by: anaPhone).isEmpty)
        #expect(taken(by: benPhone).isEmpty)
        await anaPhone.engine.close()
        await benPhone.engine.close()
    }
}
