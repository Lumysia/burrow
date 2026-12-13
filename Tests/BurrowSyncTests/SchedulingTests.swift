import BurrowCore
import Foundation
import Testing
@testable import BurrowSync

@Suite struct SchedulingTests {
    @Test func busyEnginesLeaveTheSharedPoolFree() async throws {
        let world = World()
        var devices: [Device] = []
        for _ in 0..<8 { devices.append(try await world.device(of: world.person())) }
        let ticker = Task { () -> Duration in
            let clock = ContinuousClock()
            let end = clock.now + .milliseconds(800)
            var last = clock.now
            var worst = Duration.zero
            while clock.now < end {
                try? await Task.sleep(for: .milliseconds(5))
                let now = clock.now
                worst = max(worst, now - last)
                last = now
            }
            return worst
        }
        try await Task.sleep(for: .milliseconds(50))
        await withTaskGroup(of: Void.self) { group in
            for device in devices {
                group.addTask { _ = try? await device.engine.database { _ in usleep(400_000) } }
            }
        }
        #expect(await ticker.value < .milliseconds(200))
    }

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
