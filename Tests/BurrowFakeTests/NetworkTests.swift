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
}
