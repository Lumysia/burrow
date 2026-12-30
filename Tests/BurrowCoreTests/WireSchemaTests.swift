import Foundation
import Testing
import BurrowChats
@testable import BurrowCore
import BurrowFriends
import BurrowLive
import BurrowNetwork
import BurrowPeople
import BurrowSync

struct WireSchemaTests {
    static let types: [String: any Codable.Type] = [
        "suite": Suite.self,
        "identifier": PersonID.self,
        "signature": Signature.self,
        "verifying-key": VerifyingKey.self,
        "sealing-key": SealingKey.self,
        "sealed": Sealed.self,
        "digest": Digest.self,
        "scope": Scope.self,
        "message-id": MessageID.self,
        "hybrid-time": HybridTime.self,
        "app-payload": AppPayload.self,
        "log-scope": LogScope.self,
        "dot": Dot.self,
        "record-change": RecordChange.self,
        "entry-content": EntryContent.self,
        "entry-body": EntryBody.self,
        "signed-entry": SignedEntry.self,
        "holding": Holding.self,
        "sync-list": SyncFrame.self,
        "sync-frame": SyncFrame.self,
        "sealed-sender-key": SealedSenderKey.self,
        "envelope": Envelope.self,
        "parcel": Parcel.self,
        "parcel-item": ParcelItem.self,
        "signed-parcel": SignedParcel.self,
        "sealed-parcel": SealedParcel.self,
        "held-mark": HeldMark.self,
        "origin": Origin.self,
        "listed-device": ListedDevice.self,
        "device-listing": DeviceListing.self,
        "signed-device-list": SignedDeviceList.self,
        "device-label": DeviceLabel.self,
        "receiving-key": ReceivingKey.self,
        "device-end": DeviceEnd.self,
        "device-held": DeviceHeld.self,
        "link-offer": LinkOffer.self,
        "link-hello": LinkFrame.self,
        "link-frame": LinkFrame.self,
        "device-left": DeviceRequestNote.self,
        "device-request-note": DeviceRequestNote.self,
        "handover-note": HandoverNote.self,
        "root-change": RootChange.self,
        "signed-root-change": SignedRootChange.self,
        "file-ref": FileRef.self,
        "profile": Profile.self,
        "ticket": Ticket.self,
        "friend-ask": Ask.self,
        "friend-route": FriendRoute.self,
        "invite-terms": InviteTerms.self,
        "invite-use": InviteUse.self,
        "way": Way.self,
        "friend-request": FriendRequest.self,
        "say": Say.self,
        "friend-frame": FriendFrame.self,
        "device-address": DeviceAddress.self,
        "invite-link": InviteLink.self,
        "address-card": AddressCard.self,
        "board-pointer": BoardPointer.self,
        "attachment": Attachment.self,
        "attachment-original": AttachmentOriginal.self,
        "chat-content": ChatContent.self,
        "chat-message": ChatMessage.self,
        "chat-change": ChatChange.self,
        "receipt": Receipt.self,
        "chat-cutoff": ChatCutoff.self,
        "message-mark": MessageMark.self,
        "log-key": LogKey.self,
        "bell-letter": BellLetter.self,
        "status-item": StatusItem.self,
        "presence-status": PresenceStatus.self,
        "seen-device": SeenDevice.self,
        "live-purpose": LivePurpose.self,
        "live-frame": LiveFrame.self,
        "chunk-info": ChunkInfo.self,
        "chunk-list": ChunkList.self,
        "file-frame": FileFrame.self,
        "log-end": LogEnd.self,
        "log-point": LogPoint.self,
        "group-seat": GroupSeat.self,
        "group-operation": GroupOperation.self,
        "group-change": GroupChange.self,
        "group-invite": GroupInvite.self,
        "moment-post": MomentPost.self,
        "moment-action": MomentAction.self,
        "moment-change": MomentChange.self,
        "moment-copy": MomentCopy.self,
        "moment-author-note": MomentAuthorNote.self,
        "room-ticket": RoomTicketContent.self,
        "room-path": RoomPath.self,
        "room-seat": RoomSeat.self,
        "room-frame": RoomFrame.self,
        "room-notice": RoomNotice.self,
        "media-place": MediaPlace.self,
        "media-seat": MediaSeat.self,
        "share-note": ShareNote.self,
        "media-frame": MediaFrame.self,
    ]

    @Test func everyRuleHasAFixtureThatTheCodeReadsBackExactly() throws {
        let schema = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../docs/wire.cddl"), encoding: .utf8)
        let rules = schema.split(separator: "\n").compactMap { line -> String? in
            guard !line.hasPrefix(";"), let name = line.split(separator: " ").first, line.contains(" = ") else { return nil }
            return String(name)
        }
        #expect(Set(Self.types.keys).isSubset(of: rules))
        let folder = try Vectors.url("suite-1").deletingLastPathComponent().appending(path: "wire")
        for (rule, type) in Self.types {
            let bytes = try Data(contentsOf: folder.appending(path: "\(rule).cbor"))
            #expect(try Wire.encode(Wire.decode(type, from: bytes, limit: 1 << 16)) == bytes, "\(rule)")
        }
    }
}
