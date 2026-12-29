import BurrowCore
import Foundation
import Testing

@Suite(.serialized, .timeLimit(.minutes(3)))
struct HandOverTests {
    typealias Place = OpeningTests.Place

    @Test func aMessageSentRightBeforeLeavingReachesAFriendWhoWasAway() async throws {
        let place = try await Place.start()
        var (ana, ben) = (try await place.create("Ana"), try await place.create("Ben"))
        let toBen = Scope.pair(ben.identity.me)
        let toAna = Scope.pair(ana.identity.me)
        try await place.befriend(ana, ben)
        _ = try await ana.conversations.send(Draft(.text("see you")), to: toBen)
        _ = try await ben.conversations.send(Draft(.text("bye")), to: toAna)
        try await until { [ana, ben] in
            let (left, theirs) = (try await ana.conversations.unsent(), try await ben.conversations.unsent())
            return left.isEmpty && theirs.isEmpty
        }
        await ben.close()

        let sent = try await ana.conversations.send(Draft(.text("one more thing")), to: toBen)
        #expect(try await ana.conversations.unsent() == [sent])
        await ana.handOver(within: .seconds(2))
        await ana.close()

        guard case .ready(let again) = try await place.open("Ben") else { throw BurrowError.invalid }
        ben = again
        let view = await ben.conversations.open(toAna)
        try await until(.seconds(20)) { await MainActor.run { view.messages.contains { $0.content == .text("one more thing") } } }
        await ben.close()
        await place.stop()
    }
}
