import BurrowCore
import Foundation
import Synchronization
import Testing
@testable import BurrowSync

struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

final class Crowd: Sendable {
    let size: Int
    private let state = Mutex((inside: 0, gathered: false))

    init(size: Int) {
        self.size = size
    }

    var gathered: Bool { state.withLock { $0.gathered } }

    func stay(until deadline: ContinuousClock.Instant) {
        state.withLock { state in
            state.inside += 1
            if state.inside == size { state.gathered = true }
        }
        while !gathered, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.001) }
        state.withLock { $0.inside -= 1 }
    }
}

@Suite(.serialized) struct ConvergenceTests {
    let settings = LatestRecords<String, String>("settings", readers: .own, maximumBytes: 256)
    let blocked = RecordSet<String>("blocked", readers: .own, maximumBytes: 256)
    let seen = GrowingSet<String>("seen", readers: .own, maximumBytes: 256)
    let marks = MaximumRecords<String>("marks", readers: .own, maximumBytes: 256)

    @Test func busyEnginesLeaveTheSharedPoolFree() async throws {
        let world = World()
        let count = ProcessInfo.processInfo.activeProcessorCount + 1
        var devices: [Device] = []
        for _ in 0..<count { devices.append(try await world.device(of: world.person())) }
        let crowd = Crowd(size: count)
        let deadline = ContinuousClock.now + .seconds(30)
        await withTaskGroup(of: Void.self) { group in
            for device in devices {
                group.addTask { _ = try? await device.engine.database { _ in crowd.stay(until: deadline) } }
            }
        }
        #expect(crowd.gathered)
    }

    @Test func aBacklogLargerThanOneSendArrivesPagedByAcknowledgements() async throws {
        let world = World()
        let person = world.person()
        let phone = try await world.device(of: person)
        let laptop = try await world.device(of: person)
        let scope = LogScope.own(person)
        let big = MessageKind<Data>("big", version: 1, maximumBytes: 100_000)
        for device in [phone, laptop] { try await device.data.register([big]) }
        for number in 0..<24 {
            _ = try await phone.engine.append(big.payload(Data(repeating: UInt8(number), count: 96_000)), to: scope)
        }
        await laptop.engine.catchUp()
        #expect(try await eventually(.seconds(30)) { try await laptop.engine.database { db in try db.log(scope, phone.peer.device).contiguous } == 24 })
    }

    @Test(arguments: 0..<24 as Range<UInt64>)
    func anyDeliveryOrderEndsInTheSameState(seed: UInt64) async throws {
        var random = SplitMix(state: seed)
        let world = World()
        let person = world.person()
        var devices: [Device] = []
        for _ in 0..<3 {
            let device = try await world.device(of: person)
            try await device.data.register([settings, blocked, seen, marks])
            devices.append(device)
        }
        let scope = LogScope.own(person)
        for _ in 0..<8 {
            for device in devices {
                for _ in 0..<Int.random(in: 1...3, using: &random) {
                    try await randomChange(on: device, using: &random)
                }
                if Bool.random(using: &random) { world.advance(days: Double.random(in: -0.5...1, using: &random)) }
            }
            for _ in 0..<2 {
                let pair = devices.shuffled(using: &random).prefix(2)
                let offered = try await held(by: pair.first!, in: scope).filter { _ in Bool.random(using: &random) }.shuffled(using: &random)
                _ = await pair.last!.engine.receive(offered)
            }
        }
        var everything: [SignedEntry] = []
        for device in devices { everything += try await held(by: device, in: scope) }
        for device in devices {
            _ = await device.engine.receive(everything.shuffled(using: &random))
        }
        let first = try await snapshot(devices[0])
        for device in devices.dropFirst() {
            #expect(try await snapshot(device) == first)
        }
    }

    func randomChange(on device: Device, using random: inout SplitMix) async throws {
        let key = ["a", "b", "c"].randomElement(using: &random)!
        switch Int.random(in: 0..<6, using: &random) {
        case 0: try await device.data.set(nil, for: key, in: settings)
        case 1, 2: try await device.data.set("\(Int.random(in: 0..<100, using: &random))", for: key, in: settings)
        case 3: try await device.data.insert(key, into: blocked)
        case 4: try await device.data.remove(key, from: blocked)
        default:
            try await device.data.insert(key, into: seen)
            try await device.data.raise(key, to: UInt64.random(in: 0..<50, using: &random), in: marks)
        }
    }

    func held(by device: Device, in scope: LogScope) async throws -> [SignedEntry] {
        try await device.engine.database { db in
            try db.authors(in: scope).flatMap { author in try db.entries(scope, author, after: 0, through: try db.log(scope, author).contiguous) }
        }
    }

    func snapshot(_ device: Device) async throws -> [String] {
        [
            "\(try await device.data.values(in: settings).sorted { $0.key < $1.key })",
            "\(try await device.data.elements(in: blocked).sorted())",
            "\(try await device.data.elements(in: seen).sorted())",
            "\(try await device.data.values(in: marks).sorted { $0.key < $1.key })",
        ]
    }
}
