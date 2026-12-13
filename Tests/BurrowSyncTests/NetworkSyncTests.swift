import BurrowCore
import BurrowNetwork
import BurrowTestNetwork
import Foundation
import Testing
@testable import BurrowSync

@Suite(.serialized, .timeLimit(.minutes(2)))
struct NetworkSyncTests {
    let note = MessageKind<String>("note", version: 1, maximumBytes: 1024)
    let settings = LatestRecords<String, String>("settings", readers: .own, maximumBytes: 256)

    func join(_ device: TestDevice, _ world: World, store: Store? = nil) async throws -> Device {
        let joined = try await world.join(device.peer, key: device.local.signer, network: device.network, store: store)
        try await joined.data.register([note, settings])
        return joined
    }

    func position(_ device: Device, of author: Device) async throws -> UInt64 {
        try await device.engine.database { db in try db.log(.own(author.peer.person), author.peer.device).contiguous }
    }

    @Test func recordsAndMessagesMeetOverRealLinks() async throws {
        let net = try await TestNetwork.start()
        let world = World()
        let person = world.person()
        let phone = try await join(net.device(of: person), world)
        let laptop = try await join(net.device(of: person), world)
        try await phone.data.set("dark", for: "theme", in: settings)
        _ = try await phone.engine.append(note.payload("hello"), to: .own(person))
        await laptop.engine.catchUp()
        #expect(try await eventually(.seconds(30)) { try await laptop.data.values(in: settings) == ["theme": "dark"] })
        #expect(try await eventually(.seconds(30)) { try await position(laptop, of: phone) == 2 })
        await net.stop()
    }

    @Test func aDeviceBackFromARestartCatchesUpOnWhatItMissed() async throws {
        let net = try await TestNetwork.start()
        let world = World()
        let person = world.person()
        let phone = try await join(net.device(of: person), world)
        let laptopDevice = try await net.device(of: person)
        let laptop = try await join(laptopDevice, world)
        _ = try await phone.engine.append(note.payload("before"), to: .own(person))
        await laptop.engine.catchUp()
        #expect(try await eventually(.seconds(30)) { try await position(laptop, of: phone) == 1 })
        await laptop.engine.close()
        await laptopDevice.network.close()
        _ = try await phone.engine.append(note.payload("while away"), to: .own(person))
        let back = try await join(net.restart(laptopDevice), world, store: laptop.store)
        await back.engine.catchUp()
        #expect(try await eventually(.seconds(30)) { try await position(back, of: phone) == 2 })
        await net.stop()
    }

    @Test func aForgottenDeviceGetsNothingNewAndIsNotBelieved() async throws {
        let net = try await TestNetwork.start()
        let world = World()
        let person = world.person()
        let phone = try await join(net.device(of: person), world)
        let laptop = try await join(net.device(of: person), world)
        _ = try await phone.engine.append(note.payload("before"), to: .own(person))
        await laptop.engine.catchUp()
        #expect(try await eventually(.seconds(30)) { try await position(laptop, of: phone) == 1 })
        await net.forget(phone.peer)
        world.remove(phone, pinned: try await laptop.engine.positions(of: phone.peer.device))
        await laptop.engine.membershipChanged()
        _ = try await phone.engine.append(note.payload("after removal"), to: .own(person))
        _ = try await laptop.engine.append(note.payload("from laptop"), to: .own(person))
        await phone.engine.catchUp()
        await laptop.engine.catchUp()
        try await Task.sleep(for: .seconds(2))
        #expect(try await position(laptop, of: phone) == 1)
        #expect(try await position(phone, of: laptop) == 0)
        await net.stop()
    }
}
