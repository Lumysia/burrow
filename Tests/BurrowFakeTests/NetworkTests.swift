import BurrowCore
import BurrowFake
import Foundation
import Testing

@MainActor
struct NetworkTests {
    @Test func bellsNoFriendCouldRingAreRefusedLikeOnADevice() async throws {
        let burrow = await FakeBurrow(.fresh("Ren")).burrow
        let url = try #require(URL(string: "https://push.example/a")), plain = try #require(URL(string: "http://push.example/a"))
        let good = Bell.post(url)
        let empty = Bell.webPush(WebPushBell(url: url, key: Data(), secret: Data(), signer: Data(), waiting: Data(), call: Data()))
        try await burrow.network.update(NetworkOptions(bells: [good, good, good]))
        for bells in [[good, good, good, good], [.post(plain)], [empty]] {
            await #expect(throws: BurrowError.invalid) { try await burrow.network.update(NetworkOptions(bells: bells)) }
        }
        #expect(await burrow.network.settings().options.bells == [good, good, good])
    }

    @Test func aFriendsBellReadsAsTheirMessageWhileTheyAreAFriend() async throws {
        let fake = FakeBurrow()
        let friend = try #require(fake.directory.friends.first?.id)
        let message = fake.receive(.text("one more round?"), from: friend)
        let bell = try #require(fake.bell(for: message))
        let notice = try #require(try await fake.burrow.network.bellReader().open(bell))
        #expect(notice.message == message.id && notice.author == friend && notice.content == message.content)
        try await fake.burrow.friends.remove(friend)
        #expect(try await fake.burrow.network.bellReader().open(bell) == nil)
    }
}
