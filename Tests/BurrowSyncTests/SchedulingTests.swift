import BurrowCore
import Foundation
import Testing
@testable import BurrowSync

@Suite struct SchedulingTests {
    @Test func closingALongGapLetsOtherCallsInBetweenChunks() async throws {
        let world = World()
        let person = world.person()
        let phone = try await world.device(of: person)
        let laptop = try await world.device(of: person)
        let note = MessageKind<String>("note", version: 1, maximumBytes: 256)
        for device in [phone, laptop] { try await device.data.register([note]) }
        let scope = LogScope.own(person)
        for number in 0..<400 { _ = try await phone.engine.append(note.payload("\(number)"), to: scope) }
        let entries = try await phone.held(in: scope)
        try await laptop.deliver(Array(entries.dropFirst()))
        let clock = ContinuousClock()
        let started = clock.now
        let closing = Task { try await laptop.deliver([entries[0]]); return clock.now - started }
        try await Task.sleep(for: .milliseconds(20))
        let asked = clock.now
        _ = try await laptop.engine.database { db in try db.log(scope, phone.peer.device) }
        let waited = clock.now - asked
        let total = try await closing.value
        #expect(try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 400)
        #expect(waited < total / 2, "waited \(waited) of \(total)")
    }
}
