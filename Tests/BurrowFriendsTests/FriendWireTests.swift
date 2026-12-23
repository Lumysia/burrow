import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
import Foundation
import Testing

struct FriendWireTests {
    @Test func aMovedRootWithAFullListOfDevicesFitsInOneFrame() throws {
        let (old, new) = (RootKey.generate(), RootKey.generate())
        let devices = (0..<Limits.devices).map { _ in ListedDevice(of: new.person, verifyingKey: SigningKey.generate().verifyingKey) }
        let list = try new.startChain(with: devices[0], and: Array(devices.dropFirst()), at: 1_000)
        let moved = try SignedRootChange(from: old, to: new, list: list, at: 1_000)
        let request = FriendRequest(profile: Profile(name: String(repeating: "n", count: 256)), reply: Data(count: 32), way: nil)
        let frame = FriendFrame.say(nil, seen: nil, request: request, moved: moved, answer: false)
        let read = try Wire.decode(FriendFrame.self, from: Wire.encode(frame), limit: FriendFrame.maximumBytes)
        #expect(read == frame)
    }
}
