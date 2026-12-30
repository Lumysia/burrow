import BurrowCore
import Foundation

package final class MomentsArea: Moments {
    package let feed: MomentFeed
    let chats: Chats

    package init(chats: Chats, feed: MomentFeed) {
        self.chats = chats
        self.feed = feed
    }

    package func post(_ text: String, attachments: [AttachmentDraft], payload: AppPayload?, authorNote: AppPayload?, to audience: MomentAudience) async throws(BurrowError) -> MomentID { try await chats.post(text, attachments: attachments, payload: payload, authorNote: authorNote, to: audience) }
    package func posts(by person: PersonID) async throws(BurrowError) -> [Moment] { try await chats.posts(by: person) }
    package func share(_ moment: MomentID, with people: Set<PersonID>) async throws(BurrowError) { try await chats.share(moment, with: people) }
    package func delete(_ moment: MomentID) async throws(BurrowError) { try await chats.deleteMoment(moment) }
    package func comment(_ text: String, attachments: [AttachmentDraft], replyTo: CommentID?, on moment: MomentID) async throws(BurrowError) { try await chats.comment(text, attachments: attachments, replyTo: replyTo, on: moment) }
    package func deleteComment(_ comment: CommentID, on moment: MomentID) async throws(BurrowError) { try await chats.deleteComment(comment, on: moment) }
    package func setLiked(_ liked: Bool, _ moment: MomentID) async throws(BurrowError) { try await chats.setLiked(liked, moment) }
}
