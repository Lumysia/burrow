import BurrowCore
import BurrowFake
import Testing

@MainActor
struct SetupTests {
    @Test func recoveringIsThePersonThePhraseSaysAndKeepsThatPhrase() async throws {
        let phrase = try #require(RecoveryPhrase(String(repeating: "abandon ", count: 23) + "art"))
        guard case .needsSetup(let setup) = FakeBurrow.open(needsSetup: true) else {
            Issue.record("expected a device without an identity")
            return
        }
        let burrow = try await setup.recover(phrase, deviceName: "Phone")
        #expect(burrow.identity.me == phrase.person)
        #expect(try await burrow.identity.recoveryPhrase() == phrase)
    }
}
