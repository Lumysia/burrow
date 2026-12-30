import BurrowCore
@testable import BurrowChats
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import GRDB
import Testing

@Suite(.timeLimit(.minutes(2)))
struct MomentTests {
    let world = chatsWorld()

    @Test
    func theAppsPayloadTravelsWithAMomentAndIsLimited() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ben, ana)

        let game = AppPayload(kind: "example.game", version: 2, bytes: Data("kart".utf8))
        let id = try await ana.moments.post("Three laps", attachments: [], payload: game, to: .friends([ben.peer.person]))
        try await until { try await ben.moment(id)?.payload == game }
        #expect(try await ana.moment(id)?.payload == game)

        let large = AppPayload(kind: "example.game", version: 1, bytes: Data(count: Limits.momentPayloadBytes + 1))
        await #expect(throws: BurrowError.tooLarge(limit: Limits.momentPayloadBytes)) {
            _ = try await ana.moments.post("", attachments: [], payload: large, to: .friends([ben.peer.person]))
        }
    }

    @Test
    func theAuthorsNoteStaysOnTheAuthorsDevicesAndIsLimited() async throws {
        let ana = try await world.person(named: "Ana")
        let tablet = try await world.device(of: ana)
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        for friend in [ben, cy] { try await world.befriend(friend, ana) }

        let note = AppPayload(kind: "example.audience", version: 1, bytes: Data("chosen".utf8))
        let id = try await ana.moments.post("Just Ben", attachments: [], payload: nil, authorNote: note, to: .friends([ben.peer.person]))
        #expect(try await ana.moment(id)?.authorNote == note)
        try await until { try await tablet.moment(id)?.authorNote == note }
        #expect(try await tablet.moment(id)?.awaitsAuthorNote == false)
        try await ana.moments.share(id, with: [cy.peer.person])
        for reader in [ben, cy] {
            try await until { try await reader.moment(id) != nil }
            let read = try #require(try await reader.moment(id))
            #expect(read.authorNote == nil && !read.awaitsAuthorNote && read.audience == nil)
            #expect(try await reader.payloads(of: MomentKinds.authorNote).isEmpty)
        }
        let plain = try await ana.moments.post("No note", attachments: [], to: .friends([ben.peer.person]))
        #expect(try await ana.moment(plain)?.awaitsAuthorNote == false)

        let large = AppPayload(kind: "example.audience", version: 1, bytes: Data(count: Limits.momentPayloadBytes + 1))
        await #expect(throws: BurrowError.tooLarge(limit: Limits.momentPayloadBytes)) {
            _ = try await ana.moments.post("", attachments: [], payload: nil, authorNote: large, to: .friends([ben.peer.person]))
        }
    }

    @Test
    func aDeviceThatHasThePostButNotTheNoteSaysSo() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ben, ana)
        let note = AppPayload(kind: "example.audience", version: 1, bytes: Data("chosen".utf8))
        let id = try await ana.moments.post("Just Ben", attachments: [], payload: nil, authorNote: note, to: .friends([ben.peer.person]))
        try await ana.engine.database { db in try db.execute(sql: "DELETE FROM moment_author_notes") }
        await ana.chats.showMoment(id)
        let moment = try #require(await MainActor.run { ana.moments.feed.moments.first { $0.id == id } })
        #expect(moment.awaitsAuthorNote && moment.authorNote == nil)
    }

    @Test
    func aMomentPostedBeforeAnyFriendIsKeptAndReachesTheOnesAddedLater() async throws {
        let ana = try await world.person(named: "Ana")
        let tablet = try await world.device(of: ana)
        let id = try await ana.moments.post("First day", attachments: [], to: .friends([]))
        #expect(try await ana.moment(id)?.audience == .friends([]))
        try await until { try await tablet.moment(id) != nil }

        let ben = try await world.person(named: "Ben")
        try await world.befriend(ben, ana)
        await tablet.setOnline(false)
        try await tablet.moments.comment("From the tablet", on: id)
        try await ana.moments.share(id, with: [ben.peer.person])
        try await until { try await ben.moment(id) != nil }
        #expect(try await ana.moment(id)?.audience == .friends([ben.peer.person]))
        await tablet.setOnline(true)
        try await until { try await ben.moment(id)?.comments.map(\.text) == ["From the tablet"] }
        try await ben.moments.setLiked(true, id)
        try await until { try await tablet.moment(id)?.likes == [ben.peer.person] }
    }

    @Test
    func aMomentReachesOnlyItsAudienceAndEveryReaderSeesEveryCommentAndLike() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        let dan = try await world.person(named: "Dan")
        for friend in [ben, cy, dan] { try await world.befriend(friend, ana) }

        let photo = Data((0..<90_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        try photo.write(to: ana.folder.appending(path: "ridge.jpg"))
        let draft = AttachmentDraft(source: .inPlace(FileLocation(root: "app", path: "ridge.jpg")), name: "ridge.jpg", mediaType: "image/jpeg", thumbnail: Data([1, 2, 3]))
        let id = try await ana.moments.post("Sunset from the ridge", attachments: [draft], to: .friends([ben.peer.person, cy.peer.person]))
        try await until { try await ben.moment(id)?.text == "Sunset from the ridge" }
        let attachment = try #require(try await ben.moment(id)?.attachments.first)
        #expect(attachment.thumbnail == Data([1, 2, 3]))
        let fetch = ben.files.fetch(attachment.file, to: FileLocation(root: "app", path: "ridge.jpg"))
        #expect(try await finished(fetch, within: .seconds(10))?.state == .done)
        #expect(try Data(contentsOf: ben.folder.appending(path: "ridge.jpg")) == photo)
        try await until { try await cy.moment(id) != nil }
        #expect(try await ana.moment(id)?.audience == .friends([ben.peer.person, cy.peer.person]))
        #expect(try await ben.moment(id)?.audience == nil)

        try await ben.moments.comment("Wow", on: id)
        try await cy.moments.setLiked(true, id)
        try await until { try await cy.moment(id)?.comments.map(\.text) == ["Wow"] }
        #expect(try await cy.moment(id)?.comments.first?.author == ben.peer.person)
        try await until { try await ben.moment(id)?.likes == [cy.peer.person] }
        try await cy.moments.setLiked(false, id)
        try await until { try await ben.moment(id)?.likes == [] }
        try await until { try await ana.moment(id)?.comments.count == 1 }

        if let draft = try await ana.engine.draft(for: dan.peer, route: CarrierRoute("test")) { try await dan.engine.receive(draft.sealed) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await dan.feed().isEmpty)
        #expect(try await dan.payloads(of: MomentKinds.post).isEmpty)
        #expect(try await dan.payloads(of: MomentKinds.copy).isEmpty)

        await #expect(throws: BurrowError.notAllowed) { try await ben.moments.delete(id) }
        try await ana.moments.delete(id)
        try await until { try await ben.moment(id) == nil }
        try await until { try await cy.moment(id) == nil }
    }

    @Test
    func aMomentSharedLaterReachesTheNewFriendAsItWasPosted() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ben, ana)
        let photo = Data((0..<90_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        try photo.write(to: ana.folder.appending(path: "tide.jpg"))
        let draft = AttachmentDraft(source: .inPlace(FileLocation(root: "app", path: "tide.jpg")), name: "tide.jpg", mediaType: "image/jpeg")
        let shared = try await ana.moments.post("Low tide", attachments: [draft], to: .friends([ben.peer.person]))
        let kept = try await ana.moments.post("Only Ben", attachments: [], to: .friends([ben.peer.person]))
        try await until { try await ben.moment(shared) != nil }
        for text in ["Wow", "Oops"] {
            world.advance(seconds: 1)
            try await ben.moments.comment(text, on: shared)
        }
        try await until { try await ana.moment(shared)?.comments.count == 2 }
        let oops = try #require(try await ben.moment(shared)?.comments.last)
        try await ben.moments.deleteComment(oops.id, on: shared)
        world.advance(seconds: 1)
        try await ana.moments.comment("Thanks", on: shared)
        try await ana.moments.setLiked(true, shared)
        try await until { try await ana.moment(shared)?.comments.map(\.text) == ["Wow", "Thanks"] }

        world.advance(days: 2)
        try await world.befriend(cy, ana)
        await #expect(throws: BurrowError.notAllowed) { try await ben.moments.share(shared, with: [cy.peer.person]) }
        try await ana.moments.share(shared, with: [ben.peer.person, cy.peer.person])
        try await until { try await cy.moment(shared)?.comments.map(\.text) == ["Wow", "Thanks"] }
        let (original, arrived) = (try #require(try await ana.moment(shared)), try #require(try await cy.moment(shared)))
        #expect(arrived.postedAt == original.postedAt && arrived.comments == original.comments && arrived.likes == [ana.peer.person])
        #expect(original.audience == .friends([ben.peer.person, cy.peer.person]))
        let fetch = cy.files.fetch(try #require(arrived.attachments.first).file, to: FileLocation(root: "app", path: "tide.jpg"))
        #expect(try await finished(fetch, within: .seconds(10))?.state == .done)
        let copies = try await cy.payloads(of: MomentKinds.copy).compactMap { ChatKinds.decoded(MomentCopy.self, $0, MomentKinds.copy) }
        let copied = copies.compactMap { MomentProjection.verified($0, copiedBy: ana.peer.person)?.change.action }
        #expect(copied.contains { if case .comment(_, "Wow", _, _) = $0 { true } else { false } })
        #expect(!copied.contains { if case .comment(_, "Oops", _, _) = $0 { true } else { false } })

        let entries = try await ana.payloads(of: MomentKinds.post).count
        try await ana.moments.share(shared, with: [cy.peer.person])
        #expect(try await ana.payloads(of: MomentKinds.post).count == entries)
        #expect(try await cy.moment(kept) == nil)

        _ = try await ana.moments.post("New", attachments: [], to: .friends([cy.peer.person]))
        for await event in cy.events {
            guard case .momentPosted(let moment) = event else { continue }
            #expect(moment.text == "New")
            break
        }
        try await ana.moments.delete(shared)
        try await until { try await cy.moment(shared) == nil }
    }

    @Test
    func aDeviceThatHadNotHeardOfTheNewReaderSendsThemItsChangesOnceItHas() async throws {
        let ana = try await world.person(named: "Ana")
        let tablet = try await world.device(of: ana)
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        for friend in [ben, cy] { try await world.befriend(friend, ana) }
        let id = try await ana.moments.post("Low tide", attachments: [], to: .friends([ben.peer.person]))
        try await until { try await tablet.moment(id) != nil }

        await tablet.setOnline(false)
        try await tablet.moments.comment("From the tablet", on: id)
        try await ana.moments.share(id, with: [cy.peer.person])
        try await until { try await cy.moment(id) != nil }
        #expect(try await cy.moment(id)?.comments.isEmpty == true)
        await tablet.setOnline(true)
        try await until { try await cy.moment(id)?.comments.map(\.text) == ["From the tablet"] }
    }

    @Test
    func aCommentTellsTheAuthorOfThePostAndWhoeverItAnswersOnce() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        for friend in [ben, cy] { try await world.befriend(friend, ana) }
        let id = try await ana.moments.post("Low tide", attachments: [], to: .friends([ben.peer.person, cy.peer.person]))
        for friend in [ben, cy] { try await until { try await friend.moment(id) != nil } }
        try await ben.moments.comment("Where?", on: id)
        for node in [ana, cy] { try await until { try await node.moment(id)?.comments.count == 1 } }
        let question = try #require(try await cy.moment(id)?.comments.first)
        try await ana.moments.comment("Everywhere", on: id)
        try await until { try await cy.moment(id)?.comments.count == 2 }
        try await cy.moments.comment("At the pier", attachments: [], replyTo: question.id, on: id)
        for node in [ana, ben] { try await until { try await node.moment(id)?.comments.count == 3 } }
        let last = try await ana.moments.post("Last", attachments: [], to: .friends([ben.peer.person, cy.peer.person]))
        #expect(try await told(ana, before: last) == ["Where?", "At the pier"])
        #expect(try await told(ben, before: last) == ["At the pier"])
        #expect(try await told(cy, before: last) == [])
    }

    private func told(_ node: World.Node, before last: MomentID) async throws -> [String] {
        try await until { try await node.moment(last) != nil }
        await node.chat.groupService.hub.publish(.storageFull)
        var texts: [String] = []
        for await event in node.events {
            if case .commentReceived(let comment, _, isMuted: false) = event { texts.append(comment.text) }
            if case .storageFull = event { break }
        }
        return texts
    }

    @Test
    func aCommentCanCarryFilesThatEveryReaderFetchesThroughTheAuthor() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ben, ana)
        try await world.befriend(cy, ana)
        let id = try await ana.moments.post("New bike", attachments: [], to: .friends([ben.peer.person, cy.peer.person]))
        try await until { try await ben.moment(id) != nil }

        let clip = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try clip.write(to: ben.folder.appending(path: "ride.mp4"))
        let draft = AttachmentDraft(source: .inPlace(FileLocation(root: "app", path: "ride.mp4")), name: "ride.mp4", mediaType: "video/mp4", thumbnail: Data([9]))
        try await ben.moments.comment("", attachments: [draft], replyTo: nil, on: id)

        try await until { try await ana.moment(id)?.comments.first?.attachments.count == 1 }
        let attachment = try #require(try await ana.moment(id)?.comments.first?.attachments.first)
        #expect(attachment.name == "ride.mp4" && attachment.mediaType == "video/mp4" && attachment.thumbnail == Data([9]))
        #expect(try await ana.moment(id)?.comments.first?.text == "")
        try await until { try await cy.moment(id)?.comments.first?.attachments == [attachment] }
        let fromAna = cy.files.fetch(attachment.file, to: FileLocation(root: "app", path: "ride.mp4"))
        #expect(try await eventually { await latest(fromAna)?.state == .waitingForSource })

        let fromBen = ana.files.fetch(attachment.file, to: FileLocation(root: "app", path: "ride.mp4"))
        #expect(try await finished(fromBen)?.state == .done)
        #expect(try await finished(fromAna)?.state == .done)
        #expect(try Data(contentsOf: cy.folder.appending(path: "ride.mp4")) == clip)
    }

    @Test
    func aCommentCanBeDeletedByItsAuthorOrTheMomentsAuthorAndByNoOneElse() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ben, ana)
        try await world.befriend(cy, ana)
        let id = try await ana.moments.post("Picnic", attachments: [], to: .friends([ben.peer.person, cy.peer.person]))
        try await until { try await [ben, cy].asyncAllSatisfy { try await $0.moment(id) != nil } }
        try await ben.moments.comment("Count me in", on: id)
        try await cy.moments.comment("Maybe", on: id)
        try await until { try await [ben, cy, ana].asyncAllSatisfy { try await $0.moment(id)?.comments.count == 2 } }

        let bens = try #require(try await ana.moment(id)?.comments.first { $0.text == "Count me in" }).id
        let cys = try #require(try await ana.moment(id)?.comments.first { $0.text == "Maybe" }).id
        await #expect(throws: BurrowError.notAllowed) { try await cy.moments.deleteComment(bens, on: id) }

        try await ana.moments.deleteComment(bens, on: id)
        try await until { try await [ben, cy].asyncAllSatisfy { try await $0.moment(id)?.comments.map(\.text) == ["Maybe"] } }
        try await cy.moments.deleteComment(cys, on: id)
        try await until { try await [ana, ben].asyncAllSatisfy { try await $0.moment(id)?.comments.isEmpty == true } }
        await #expect(throws: BurrowError.notFound) { try await cy.moments.deleteComment(cys, on: id) }
    }

    @Test
    func aCommentNeedsTextOrAFileAndAtMostFourFiles() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ben, ana)
        let id = try await ana.moments.post("Hello", attachments: [], to: .friends([ben.peer.person]))
        try await until { try await ben.moment(id) != nil }
        await #expect(throws: BurrowError.invalid) { try await ben.moments.comment("", on: id) }
        let draft = AttachmentDraft(source: .inPlace(FileLocation(root: "app", path: "none.jpg")), name: "none.jpg", mediaType: "image/jpeg")
        await #expect(throws: BurrowError.tooLarge(limit: Limits.commentAttachments)) {
            try await ben.moments.comment("x", attachments: Array(repeating: draft, count: Limits.commentAttachments + 1), replyTo: nil, on: id)
        }
        try await ben.moments.comment("fine", on: id)
        try await until { try await ana.moment(id)?.comments.map(\.text) == ["fine"] }
        #expect(try await ana.moment(id)?.comments.first?.attachments == [])
        #expect(try await ana.moment(id)?.comments.first?.replyTo == nil)
    }

    @Test
    func aReplyNamesTheCommentItAnswersAndThatCommentMustExist() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ben, ana)
        try await world.befriend(cy, ana)
        let id = try await ana.moments.post("Trail map", attachments: [], to: .friends([ben.peer.person, cy.peer.person]))
        try await until { try await ben.moment(id) != nil }
        try await ben.moments.comment("Which loop?", on: id)
        try await until { try await ana.moment(id)?.comments.count == 1 }
        let question = try #require(try await ana.moment(id)?.comments.first)

        try await ana.moments.comment("The north one", attachments: [], replyTo: question.id, on: id)
        try await until { try await cy.moment(id)?.comments.count == 2 }
        let answer = try #require(try await cy.moment(id)?.comments.last)
        #expect(answer.text == "The north one" && answer.author == ana.peer.person && answer.replyTo == question.id)
        #expect(try await cy.moment(id)?.comments.first?.replyTo == nil)
        await #expect(throws: BurrowError.invalid) { try await cy.moments.comment("?", attachments: [], replyTo: CommentID.random(), on: id) }
    }

    @Test
    func aCopiedCommentCountsOnlyFromTheMomentsAuthorWithTheCommentersSignature() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ben, ana)
        try await world.befriend(cy, ana)
        let id = try await ana.moments.post("New bike", attachments: [], to: .friends([ben.peer.person, cy.peer.person]))
        try await until { try await ben.moment(id) != nil }
        try await ben.moments.comment("Nice", on: id)
        try await until { try await cy.moment(id)?.comments.count == 1 }

        let copy = try #require(try await cy.payloads(of: MomentKinds.copy).compactMap { ChatKinds.decoded(MomentCopy.self, $0, MomentKinds.copy) }.first)
        #expect(MomentProjection.verified(copy, copiedBy: ana.peer.person) != nil)
        #expect(MomentProjection.verified(copy, copiedBy: cy.peer.person) == nil)
        let cyList = try #require(try await cy.people.book.current(of: cy.peer.person))
        #expect(MomentProjection.verified(MomentCopy(entry: copy.entry, list: cyList), copiedBy: ana.peer.person) == nil)

        try await ana.area.remove(cy.peer.person)
        try await until { await !ana.chats.canWrite(LogScope(.pair(cy.peer.person), me: ana.peer.person)) }
        try await ana.moments.comment("Thanks", on: id)
        try await until { try await ben.moment(id)?.comments.map(\.text) == ["Nice", "Thanks"] }
    }

    enum Knowing: CaseIterable { case asAFriend, fromAnEarlierCopy }

    func comment(_ text: String, on id: MomentID, by device: World.Node, to author: World.Node) async throws -> SignedEntry {
        let change = MomentChange(moment: id, action: .comment(salt: MomentKinds.salt(), text: text, attachments: nil, replyTo: nil), madeAt: nil)
        let body = EntryBody(
            scope: LogScope(.pair(author.peer.person), me: device.peer.person), author: device.peer.device, sequence: 1_000, previous: nil, basis: nil,
            time: HybridTime(milliseconds: world.now, counter: 0, device: device.peer.device), content: .message(try ChatKinds.payload(MomentKinds.change, change))
        )
        return try SignedEntry(body, signedBy: await device.engine.me.signer)
    }

    @Test(arguments: Knowing.allCases)
    func aCopyUnderAnOldDeviceListBringsNoCommentFromARemovedDevice(_ knowing: Knowing) async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let spare = try await world.device(of: ben)
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ben, ana)
        try await world.befriend(cy, ana)
        if knowing == .asAFriend { try await world.befriend(cy, ben) }
        let id = try await ana.moments.post("New bike", attachments: [], to: .friends([ben.peer.person, cy.peer.person]))
        try await until { try await cy.moment(id) != nil }
        try await until { try await ben.moment(id) != nil }
        let old = try #require(try ben.people.book.current(of: ben.peer.person))
        try #require(old.listing?.device(spare.peer.device) != nil)

        try await ben.people.remove(spare.peer.device)
        try await until { try ana.people.book.listing(of: ben.peer.person)?.device(spare.peer.device) == nil }
        if knowing == .fromAnEarlierCopy {
            try await ben.moments.comment("Nice", on: id)
            try await until { try await cy.moment(id)?.comments.map(\.text) == ["Nice"] }
        }
        try await until { try cy.people.book.listing(of: ben.peer.person)?.device(spare.peer.device) == nil }

        let forged = MomentCopy(entry: try await comment("never said", on: id, by: spare, to: ana), list: old)
        let sent = try await ana.engine.append(try ChatKinds.payload(MomentKinds.copy, forged), to: LogScope(.pair(cy.peer.person), me: ana.peer.person))
        try await until { try await cy.engine.positions(of: sent.device).values.contains { $0 >= sent.sequence } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await cy.moment(id)?.comments.contains { $0.text == "never said" } == false)

        try await ben.moments.comment("Safe ride", on: id)
        try await until { try await cy.moment(id)?.comments.last?.text == "Safe ride" }
    }

    @Test
    func aCommentCountedBeforeItsDeviceWasRemovedStaysThroughARebuild() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let spare = try await world.device(of: ben)
        let cy = try await world.person(named: "Cy")
        for friend in [ben, cy] { try await world.befriend(friend, ana) }
        try await world.befriend(cy, ben)
        let id = try await ana.moments.post("New bike", attachments: [], to: .friends([ben.peer.person, cy.peer.person]))
        try await until { try await spare.moment(id) != nil }
        try await spare.moments.comment("Nice", on: id)
        try await until { try await cy.moment(id)?.comments.map(\.text) == ["Nice"] }
        try await ben.people.remove(spare.peer.device)
        try await until { try cy.people.book.listing(of: ben.peer.person)?.device(spare.peer.device) == nil }

        try await cy.engine.database { db in
            for table in ["moment_posts", "moment_scopes", "moment_changes"] { try db.execute(sql: "DELETE FROM \(table)") }
            try db.execute(sql: "UPDATE burrow_schema SET pending = 1 WHERE owner = 'moments'")
        }
        try await cy.engine.rebuild()
        #expect(try await cy.moment(id)?.comments.map(\.text) == ["Nice"])
    }

    @Test
    func aCommentThatNoListVouchesForAnyMoreIsNotCopiedAgainAndAgain() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let spare = try await world.device(of: ben)
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ben, ana)
        let id = try await ana.moments.post("New bike", attachments: [], to: .friends([ben.peer.person]))
        try await until { try await spare.moment(id) != nil }
        try await spare.moments.comment("Nice", on: id)
        try await until { try await ana.moment(id)?.comments.count == 1 }
        try await ben.people.remove(spare.peer.device)
        try await until { try ana.people.book.listing(of: ben.peer.person)?.device(spare.peer.device) == nil }

        try await world.befriend(cy, ana)
        try await ana.moments.share(id, with: [cy.peer.person])
        for text in ["one", "two"] { try await ben.moments.comment(text, on: id) }
        try await until { try await cy.moment(id)?.comments.map(\.text) == ["one", "two"] }
        #expect(try await ana.payloads(of: MomentKinds.copy).count == 2)
        #expect(try await ana.moment(id)?.comments.count == 3)
    }

    @Test
    func aGroupMomentStaysInTheGroupAndFollowsItsRoles() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        let dan = try await world.person(named: "Dan")
        for friend in [ben, cy, dan] { try await world.befriend(friend, ana) }
        let group = try await ana.groups.create(name: "Crag", members: [GroupMember(person: ben.peer.person, role: .member), GroupMember(person: cy.peer.person, role: .reader)])
        try await until { await MainActor.run { cy.directory.groups[group]?.name } == "Crag" }
        try await until { await MainActor.run { ben.directory.groups[group]?.myRole } == .member }

        let first = try await ana.moments.post("Opening day", attachments: [], to: .group(group))
        try await until { try await cy.moment(first)?.audience == .group(group) }
        await #expect(throws: BurrowError.notAllowed) { try await cy.moments.comment("me too", on: first) }
        await #expect(throws: BurrowError.notAllowed) { _ = try await cy.moments.post("hi", attachments: [], to: .group(group)) }
        try await until { try await ben.moment(first) != nil }
        try await ben.moments.comment("See you there", on: first)
        try await until { try await cy.moment(first)?.comments.map(\.text) == ["See you there"] }

        try await ana.groups.add(dan.peer.person, as: .member, to: group)
        let second = try await ana.moments.post("Welcome Dan", attachments: [], to: .group(group))
        try await until { try await dan.moment(second) != nil }
        #expect(try await dan.moment(first) == nil)
    }

    @Test
    func aMomentThatFailsForOneFriendIsPostedToNone() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        for friend in [ben, cy] { try await world.befriend(friend, ana) }
        let blocked = LogScope(.pair(cy.peer.person), me: ana.peer.person).key.map { String(format: "%02x", $0) }.joined()
        try await ana.engine.database { db in
            try db.execute(sql: "CREATE TRIGGER failing BEFORE INSERT ON sync_entries WHEN NEW.scope = X'\(blocked)' BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        }
        await #expect(throws: BurrowError.self) { try await ana.moments.post("Ridge at dawn", attachments: [], to: .friends([ben.peer.person, cy.peer.person])) }
        #expect(try await ana.payloads(of: MomentKinds.post).isEmpty)
    }

    @Test func aPostThatCantBeReadStaysInTheFeed() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let id = try await ana.moments.post("the pier", attachments: [], to: .friends([ben.peer.person]))
        try await until { try await ana.moment(id) != nil }
        try await ana.whileUnreadable("moment_posts") { await ana.chats.showMoment(id) }
        #expect(await MainActor.run { ana.moments.feed.moments.map(\.id) } == [id])
    }
}

private extension Sequence {
    func asyncAllSatisfy(_ test: (Element) async throws -> Bool) async rethrows -> Bool {
        for element in self where !(try await test(element)) { return false }
        return true
    }
}
