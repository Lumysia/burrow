import BurrowCore
import Foundation

package final class MomentsArea: Moments {
    package let feed: MomentFeed
    let chats: Chats

    package init(chats: Chats, feed: MomentFeed) {
        self.chats = chats
        self.feed = feed
    }

    package func post(_ text: String, attachments: [AttachmentDraft], to audience: MomentAudience) async throws(BurrowError) -> MomentID { try await chats.post(text, attachments: attachments, to: audience) }
    package func delete(_ moment: MomentID) async throws(BurrowError) { try await chats.deleteMoment(moment) }
    package func comment(_ text: String, on moment: MomentID) async throws(BurrowError) { try await chats.comment(text, on: moment) }
    package func setLiked(_ liked: Bool, _ moment: MomentID) async throws(BurrowError) { try await chats.setLiked(liked, moment) }
}
