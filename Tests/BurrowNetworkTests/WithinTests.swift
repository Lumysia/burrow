import BurrowNetwork
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct WithinTests {
    @Test func aBodyThatNeverReturnsGivesWayAtTheLimit() async throws {
        let started = ContinuousClock.now
        let value = try await within(.milliseconds(300)) { () async throws -> Int in
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            return 1
        }
        #expect(value == nil)
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func aBodyThatReturnsInTimeGivesItsValue() async throws {
        #expect(try await within(.seconds(5)) { 7 } == 7)
    }

    @Test func aBodyThatThrowsRethrows() async {
        struct Failure: Error {}
        await #expect(throws: Failure.self) { try await within(.seconds(5)) { () async throws -> Int in throw Failure() } }
    }
}
