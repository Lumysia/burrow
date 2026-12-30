import BurrowCarriers
import BurrowChats
import BurrowCore
import BurrowFriends
import BurrowLive
import BurrowNetwork
import BurrowPeople
import BurrowSync
import Foundation

enum FuzzTarget {
    nonisolated(unsafe) private static let bench = ProjectionBench()

    static func run(_ data: Data) {
        roundTrip(Suite.self, data)
        roundTrip(PersonID.self, data)
        roundTrip(Signature.self, data)
        roundTrip(VerifyingKey.self, data)
        roundTrip(SealingKey.self, data)
        roundTrip(Sealed.self, data)
        roundTrip(Digest.self, data)
        roundTrip(Scope.self, data)
        roundTrip(MessageID.self, data)
        roundTrip(AppPayload.self, data)
        if case .list(let bytes) = roundTrip(SyncFrame.self, data) { _ = SignedDeviceList.decode(bytes)?.verified() }
        roundTrip(Parcel.self, data)
        roundTrip(ParcelItem.self, data)
        roundTrip(SignedParcel.self, data)
        roundTrip(SealedParcel.self, data)
        roundTrip(KeepFrame.self, data)
        roundTrip(MailAddress.self, data)
        roundTrip([PushTarget].self, data)
        roundTrip(NoteSheet.self, data)
        roundTrip(BellLetter.self, data)
        roundTrip(HeldMark.self, data)
        if let entry = roundTrip(SignedEntry.self, data) { _ = entry.decoded() }
        roundTrip(DeviceListing.self, data)
        if let list = roundTrip(SignedDeviceList.self, data) { _ = list.verified() }
        roundTrip(DeviceLabel.self, data)
        roundTrip(ReceivingKey.self, data)
        roundTrip(DeviceEnd.self, data)
        roundTrip(DeviceHeld.self, data)
        roundTrip(LinkOffer.self, data)
        if case .hello(_, _, let list, _) = roundTrip(LinkFrame.self, data) { _ = list.verified() }
        roundTrip(DeviceRequestNote.self, data)
        roundTrip(HandoverNote.self, data)
        if let change = roundTrip(SignedRootChange.self, data) { _ = change.verified() }
        roundTrip(Profile.self, data)
        roundTrip(Ask.self, data)
        roundTrip(FriendRoute.self, data)
        roundTrip(InviteTerms.self, data)
        roundTrip(InviteUse.self, data)
        roundTrip(Say.self, data)
        roundTrip(FriendFrame.self, data)
        roundTrip(InviteLink.self, data)
        roundTrip(AddressCard.self, data)
        roundTrip(ChatMessage.self, data)
        roundTrip(ChatChange.self, data)
        roundTrip([Dot].self, data)
        roundTrip(MessageMark.self, data)
        roundTrip(Receipt.self, data)
        roundTrip(ChatCutoff.self, data)
        roundTrip(LogKey.self, data)
        roundTrip(ChunkList.self, data)
        roundTrip(FileFrame.self, data)
        roundTrip(Attachment.self, data)
        roundTrip(GroupChange.self, data)
        roundTrip(GroupInvite.self, data)
        roundTrip(MomentPost.self, data)
        roundTrip(MomentChange.self, data)
        roundTrip(MomentAuthorNote.self, data)
        if let copy = roundTrip(MomentCopy.self, data) { _ = MomentProjection.verified(copy, copiedBy: copy.list.root.person) }
        roundTrip(StatusItem.self, data)
        roundTrip(PresenceStatus.self, data)
        roundTrip([SeenDevice].self, data)
        roundTrip(LiveFrame.self, data)
        roundTrip(RoomTicketContent.self, data)
        roundTrip(RoomFrame.self, data)
        roundTrip(RoomNotice.self, data)
        roundTrip(MediaFrame.self, data)
        roundTrip(KindDescriptor.self, data)
        roundTrip(PeerDevice.self, data)
        roundTrip(Hello.self, data)
        roundTrip(Transcript.self, data)
        roundTrip(Ready.self, data)
        roundTrip(ChannelHeader.self, data)
        roundTrip([String: [PersonID: Set<String>]].self, data)
        roundTrip([Int: [Double?]].self, data)
        roundTrip([Int64].self, data)
        if let time = roundTrip(HybridTime.self, data) { witness(time) }
        bench.run(data)
    }

    @discardableResult
    static func roundTrip<Value: Codable>(_ type: Value.Type, _ data: Data) -> Value? {
        let limit = 1 << 16
        guard let value = try? Wire.decode(type, from: data, limit: limit) else { return nil }
        guard let once = try? Wire.encode(value), let again = try? Wire.decode(type, from: once, limit: limit), let twice = try? Wire.encode(again), once == twice else {
            preconditionFailure("\(type) does not survive a second round trip")
        }
        return value
    }

    static func witness(_ remote: HybridTime) {
        let clock = HybridClock(device: try! DeviceID(bytes: Data(count: 32))) { 1_000_000 }
        guard (try? clock.witness(remote)) != nil else { return }
        let first = clock.now()
        precondition(first > remote && clock.now() > first, "the clock went backwards after witnessing \(remote)")
    }
}

#if FUZZING
@_cdecl("LLVMFuzzerTestOneInput")
public func fuzz(_ start: UnsafePointer<UInt8>, _ count: Int) -> CInt {
    FuzzTarget.run(Data(bytes: start, count: count))
    return 0
}
#else
@main
enum Replay {
    static func main() throws {
        for path in CommandLine.arguments.dropFirst() {
            FuzzTarget.run(try Data(contentsOf: URL(fileURLWithPath: path)))
        }
    }
}
#endif
