@testable import BurrowFriends
import Foundation
import Testing

struct LifecycleModelTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func quietStarts(acts: Int) -> Set<LifecycleModel> {
        var starts: Set<LifecycleModel> = [LifecycleModel()]
        var frontier = starts
        for _ in 0..<acts {
            var next: Set<LifecycleModel> = []
            for world in frontier {
                for step in world.steps(acts: .max, flight: 0) {
                    guard case .act = step, let after = world.taking(step) else { continue }
                    next.insert(after.completed())
                }
            }
            frontier = next.subtracting(starts)
            starts.formUnion(next)
        }
        return starts
    }

    static func explore(from start: LifecycleModel, depth: Int, acts: Int, flight: Int, seen: inout Set<LifecycleModel>) throws -> Int {
        var stack: [(LifecycleModel, [LifecycleModel.Step])] = [(start, [])]
        var count = 0
        while let (world, trace) = stack.popLast() {
            count += 1
            if let problem = world.broken() ?? world.unsettled() {
                throw Failure(description: "\(problem) after: \(trace.map(\.description).joined(separator: ", ")) from \(start.devices.map { $0.bond.stage.map(String.init(describing:)) ?? "-" })")
            }
            guard trace.count < depth else { continue }
            for step in world.steps(acts: start.acts + acts, flight: flight) {
                guard let next = world.taking(step), seen.insert(next).inserted else { continue }
                stack.append((next, trace + [step]))
            }
        }
        return count
    }

    @Test func stageIsTheSameSeenFromEitherSide() {
        let words: [Say.Word] = [.ask, .accept, .no]
        var says: [Say?] = [nil]
        for seq in 1...3 {
            for word in words {
                for saw in 0...3 { says.append(Say(seq: UInt64(seq), word: word, saw: UInt64(saw))) }
            }
        }
        for mine in says {
            for theirs in says {
                #expect(Bond.stage(mine, theirs) == LifecycleModel.mirrored(Bond.stage(theirs, mine)), "\(String(describing: mine)) / \(String(describing: theirs))")
            }
        }
    }

    @Test func everyShortInterleavingKeepsThePromises() throws {
        let environment = ProcessInfo.processInfo.environment
        let depth = Int(environment["BURROW_MODEL_DEPTH"] ?? "") ?? 5
        let acts = Int(environment["BURROW_MODEL_ACTS"] ?? "") ?? 1
        var seen: Set<LifecycleModel> = []
        var states = 0
        let starts = Self.quietStarts(acts: 2)
        for start in starts {
            states += try Self.explore(from: start, depth: depth, acts: acts, flight: 2, seen: &seen)
        }
        print("model: \(starts.count) quiet starts, \(states) states to depth \(depth) with \(acts) acts")
        #expect(states > 10_000)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BURROW_MODEL_WALKS"] != nil))
    func seededLongWalksKeepThePromises() throws {
        let environment = ProcessInfo.processInfo.environment
        let walks = Int(environment["BURROW_MODEL_WALKS"] ?? "") ?? 1000
        var generator = SplitMix(seed: UInt64(environment["BURROW_MODEL_SEED"] ?? "") ?? 1)
        for walk in 0..<walks {
            var world = LifecycleModel()
            var trace: [LifecycleModel.Step] = []
            for _ in 0..<40 {
                let steps = world.steps(acts: 6, flight: 4)
                guard !steps.isEmpty, let step = steps.randomElement(using: &generator), let next = world.taking(step) else { continue }
                world = next
                trace.append(step)
                if let problem = world.broken() ?? world.unsettled() {
                    throw Failure(description: "walk \(walk): \(problem) after: \(trace.map(\.description).joined(separator: ", "))")
                }
            }
        }
    }
}

struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
