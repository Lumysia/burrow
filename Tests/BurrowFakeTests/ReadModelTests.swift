import BurrowCore
import BurrowFake
import Foundation
import Testing

@MainActor
struct ReadModelTests {
    let fake = FakeBurrow(.sample)

    var mira: Person { fake.directory.friends.first { $0.profile.name == "Mira" }! }
    var tomas: Person { fake.directory.friends.first { $0.profile.name == "Tomas" }! }
    var night: ChatGroup { fake.directory.myGroups[0] }

    @Test func theChatListFollowsItsRules() async throws {
        let items = fake.list.items
        #expect(items.first?.id == .own)
        #expect(items.map(\.id).contains(.group(night.id)))
        #expect(items.first { $0.id == .pair(tomas.id) }?.title == .person(.friend("Tom")))
        #expect(items.dropFirst().first?.id == .pair(mira.id))
        let quiet = try await fake.burrow.groups.create(name: "Quiet", members: [])
        #expect(fake.list.items.contains { $0.id == .group(quiet) && $0.last == nil })
        try await fake.burrow.groups.leave(quiet)
        #expect(!fake.list.items.contains { $0.id == .group(quiet) })
        let stranger = PersonID.random()
        fake.receive(.text("hello?"), from: stranger)
        #expect(fake.list.items.first { $0.id == .pair(stranger) }?.title == .person(.stranger(shortCode: stranger.shortCode)))
        #expect(fake.list.title(of: .group(.random())) == .unknownGroup)
    }

    @Test func aHiddenChatComesBackOnlyWithANewerMessage() async throws {
        try await fake.burrow.conversations.hide(.pair(tomas.id))
        #expect(!fake.list.items.contains { $0.id == .pair(tomas.id) })
        fake.receive(.text("still there?"), from: tomas.id)
        #expect(fake.list.items.contains { $0.id == .pair(tomas.id) })
    }

    @Test func messagesTheAppReadsStayOutOfTheChat() async throws {
        let order = MessageKind<String>("test.order", version: 1, reader: .app, maximumBytes: 1024)
        let content = MessageContent.app(try order.payload("start"))
        let before = try #require(fake.list.items.first { $0.id == .pair(mira.id) })
        fake.receive(content, from: mira.id)
        #expect(fake.list.items.first { $0.id == .pair(mira.id) }?.unread == before.unread + 1)
        try await fake.burrow.data.register([order])
        #expect(fake.list.items.first { $0.id == .pair(mira.id) } == before)
        let events = fake.burrow.events()
        let second = fake.receive(content, from: mira.id)
        #expect(fake.list.items.first { $0.id == .pair(mira.id) } == before)
        try await fake.burrow.conversations.clear(.pair(mira.id))
        #expect(try await fake.burrow.conversations.messages(of: [order.descriptor.name], in: .pair(mira.id)).count == 2)
        for await event in events {
            guard case .appMessageReceived(let message, let isFromMe) = event else { continue }
            #expect(message == second && !isFromMe)
            break
        }
    }

    @Test func mutedChatsStayOutOfTheUnreadTotal() async throws {
        let before = fake.list.unreadTotal
        let juno = try #require(fake.directory.people.values.first { $0.profile.name == "Juno" })
        fake.receive(.text("muted ping"), from: juno.id)
        #expect(fake.list.items.first { $0.id == .pair(juno.id) }?.unread == 1)
        #expect(fake.list.unreadTotal == before)
        fake.receive(.text("loud ping"), from: mira.id)
        #expect(fake.list.unreadTotal == before + 1)
    }

    @Test func messageStatusFollowsDeliveryAndReceipts() {
        let id = MessageID(scope: .own, author: .random(), sequence: 1)
        var message = Message(id: id, sender: fake.me, sentAt: Date(), content: .text("hi"), delivery: .local, isRead: true)
        #expect(message.status == .sending)
        message.delivery = .held(.mutualFriend)
        #expect(message.status == .held(.mutualFriend))
        message.delivery = .received
        #expect(message.status == .delivered)
        message.receipts = MessageReceipts(read: [mira.id], delivered: [mira.id])
        #expect(message.status == .read)
        #expect(message.receipts.isReadByAll)
        message.receipts.awaited = [.random()]
        #expect(message.status == .read && !message.receipts.isReadByAll)
        message.delivery = nil
        #expect(message.status == nil)
        #expect(Delivery.received > .held(.ownDevice) && Delivery.held(.mail) > .local)
    }

    @Test func backfilledHistorySlotsInByTimeAndTheGapStateIsOrdered() async throws {
        let view = await fake.burrow.conversations.open(.pair(mira.id))
        try await view.loadOlder()
        let oldest = try #require(view.messages.first)
        await fake.backfill(.pair(mira.id), from: PeerDevice(person: fake.me, device: .random()), messages: 3, step: .milliseconds(1))
        #expect(view.messages.prefix(3).allSatisfy { $0.arrival == .backfill && $0.sentAt < oldest.sentAt })
        #expect(view.messages == view.messages.sorted { $0.sentAt < $1.sentAt })
        #expect(view.backfill == .complete)
        let source = PeerDevice(person: fake.me, device: .random())
        let scope = Scope.pair(mira.id)
        fake.setHistory(overall: .complete, gaps: [
            HistoryGap(scope: scope, author: .random(), sequences: 1...4, state: .missing(.pastRetention)),
            HistoryGap(scope: scope, author: .random(), sequences: 1...4, state: .waitingForSource),
        ])
        #expect(view.backfill == .waitingForSource)
        fake.setHistory(overall: .complete, gaps: fake.historyStatus.gaps + [HistoryGap(scope: scope, author: .random(), sequences: 1...2, state: .fetching(from: source, received: 1, total: nil))])
        #expect(view.backfill == .fetching(from: source, received: 1, total: nil))
        #expect(fake.historyStatus.state(of: .own) == .complete)
    }
}

struct AppDataTests {
    struct Score: Codable, Hashable, Sendable {
        let title: String
    }

    let favorites = RecordSet<String>("library.favorites", readers: .own, maximumBytes: 256)
    let playTime = PerDeviceRecords<Int>("play.time", readers: .own, maximumBytes: 64)
    let notes = LatestRecords<String, String>("library.notes", readers: .own, maximumBytes: 64)
    let invite = MessageKind<Score>("game.invite", version: 2, maximumBytes: 1024)

    @Test func typedRecordsFollowTheirMergeRule() async throws {
        let burrow = await FakeBurrow(.fresh("Ren")).burrow
        await #expect(throws: BurrowError.unregisteredKind("library.favorites")) { try await burrow.data.insert("a", into: favorites) }
        try await burrow.data.register([favorites, playTime, notes, invite])
        try await burrow.data.insert("racer", into: favorites)
        try await burrow.data.insert("puzzle", into: favorites)
        try await burrow.data.remove("racer", from: favorites)
        #expect(try await burrow.data.elements(in: favorites) == ["puzzle"])
        try await burrow.data.set(42, in: playTime)
        #expect(try await burrow.data.values(in: playTime).values.first == 42)
        try await burrow.data.set("first", for: "racer", in: notes)
        try await burrow.data.set("second", for: "racer", in: notes)
        #expect(try await burrow.data.values(in: notes) == ["racer": "second"])
        await #expect(throws: BurrowError.tooLarge(limit: 64)) { try await burrow.data.set(String(repeating: "x", count: 80), for: "racer", in: notes) }
    }

    @Test func messageKindsTellANewerVersionApart() throws {
        let payload = try invite.payload(Score(title: "Racer"))
        guard case .value(let score) = invite.decode(payload) else { Issue.record("expected a value"); return }
        #expect(score.title == "Racer")
        let newer = AppPayload(kind: "game.invite", version: 3, bytes: payload.bytes)
        guard case .newerVersion(3) = invite.decode(newer) else { Issue.record("expected newerVersion"); return }
        guard case .otherKind = invite.decode(AppPayload(kind: "game.result", version: 1, bytes: payload.bytes)) else { Issue.record("expected otherKind"); return }
    }
}
