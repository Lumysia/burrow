import BurrowCore
@testable import BurrowSync
import Foundation
import GRDB
import Synchronization
import Testing

final class Recorder: LogProjection {
    static let schema = Schema(owner: "test recorder", statements: ["CREATE TABLE test_recorder (sequence INTEGER NOT NULL)"], derived: true)
    let owner = Recorder.schema.owner
    let messages = Mutex<[LoggedMessage]>([])

    func apply(_ message: LoggedMessage, _ db: Database) throws { messages.withLock { $0.append(message) } }
    func holdingsChanged(in scope: LogScope) async {}
}

@Suite(.timeLimit(.minutes(1)))
struct ReplayTests {
    let note = MessageKind<String>("note", version: 1, maximumBytes: 1024)

    func isPending(_ device: Device) async throws -> Bool {
        try await device.engine.database { db in try db.pendingRebuilds().contains(Recorder.schema.owner) }
    }

    func recorded(_ world: World, _ person: PersonID) async throws -> (Device, Recorder) {
        let (peer, key) = (PeerDevice(person: person, device: .random()), SigningKey.generate())
        let device = try await world.join(peer, key: key, network: world.network.node(for: peer), store: Store.inMemory(schemas: [SyncTables.schema, StrayEntries.schema, Recorder.schema]))
        let recorder = Recorder()
        await device.engine.project(into: recorder)
        try await device.data.register([note])
        return (device, recorder)
    }

    @Test func aRebuildReplaysALongLogInOrder() async throws {
        let world = World()
        let (device, recorder) = try await recorded(world, world.person())
        let count = SyncEngine.replayPage * 2 + 5
        for index in 1...count { _ = try await device.engine.append(note.payload("\(index)"), to: .own(device.peer.person)) }
        recorder.messages.withLock { $0 = [] }
        try await device.engine.rebuild()
        #expect(recorder.messages.withLock { $0.map(\.dot.sequence) } == Array(1...UInt64(count)))
        #expect(try await !isPending(device))
    }

    @Test func aRebuildThatMissesAnAuthorStaysOpen() async throws {
        let world = World()
        let (ana, ben) = (world.person(), world.person())
        world.befriend(ana, ben)
        let (phone, recorder) = try await recorded(world, ana)
        let friend = try await world.device(of: ben)
        try await friend.data.register([note])
        _ = try await friend.engine.append(note.payload("hello"), to: LogScope(.pair(ben), me: ana))
        await friend.engine.catchUp()
        #expect(try await eventually { recorder.messages.withLock { $0.count } == 1 })
        let known = world.state.withLock { $0.members.removeValue(forKey: friend.peer.device) }
        try await phone.engine.rebuild()
        #expect(try await isPending(phone))
        world.state.withLock { $0.members[friend.peer.device] = known }
        recorder.messages.withLock { $0 = [] }
        try await phone.engine.rebuild()
        #expect(recorder.messages.withLock { $0.count } == 1)
        #expect(try await !isPending(phone))
    }

    @Test func aMessageFromTomorrowIsShownWhenItArrivesAndMovesNoClock() async throws {
        let world = World()
        let (ana, ben) = (world.person(), world.person())
        world.befriend(ana, ben)
        let (phone, recorder) = try await recorded(world, ana)
        let friend = try await world.device(of: ben)
        world.setSkew(friend, days: 0.9)
        try await friend.data.register([note])
        let scope = LogScope(.pair(ben), me: ana)
        _ = try await friend.engine.append(note.payload("hello"), to: scope)
        await friend.engine.catchUp()
        #expect(try await eventually { recorder.messages.withLock { $0.count } == 1 })
        let now = world.state.withLock { $0.now }
        #expect(recorder.messages.withLock { $0.first?.shownTime.milliseconds } == now)
        _ = try await phone.engine.append(note.payload("hi"), to: scope)
        #expect(recorder.messages.withLock { $0.last?.time.milliseconds } == now)
    }
}
