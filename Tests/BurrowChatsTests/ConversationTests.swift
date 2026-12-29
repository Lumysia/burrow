import BurrowCore
@testable import BurrowChats
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(2)))
struct ConversationTests {
    let world = chatsWorld()

    func friends() async throws -> (World.Node, World.Node) {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        return (ana, ben)
    }

    @Test
    func aMessageReachesTheFriendUnreadAndComesBackDelivered() async throws {
        let (ana, ben) = try await friends()
        let id = try await ana.conversations.send(Draft(.text("hello")), to: .pair(ben.peer.person))
        let theirs = Scope.pair(ana.peer.person)
        #expect(try await eventually { await ben.item(theirs)?.unread == 1 })
        let item = try #require(await ben.item(theirs))
        #expect(item.title == .person(.friend("Ana")))
        #expect(item.last?.content == .text("hello"))
        #expect(item.last?.status == nil)
        var received = false
        for await event in ben.events {
            if case .messageReceived(let message, let muted, let fromMe) = event, message.id.author == id.author, message.id.sequence == id.sequence {
                #expect(!muted && !fromMe)
                received = true
                break
            }
        }
        #expect(received)
        #expect(try await eventually { try await ana.message(id)?.status == .delivered })
    }

    @Test
    func onlyFriendsCanBeWrittenTo() async throws {
        let ana = try await world.person(named: "Ana")
        let stranger = try await world.person(named: "Cy")
        await #expect(throws: BurrowError.notAllowed) { try await ana.conversations.send(Draft(.text("hi")), to: .pair(stranger.peer.person)) }
        await #expect(throws: BurrowError.tooLarge(limit: Limits.textBytes)) {
            try await ana.conversations.send(Draft(.text(String(repeating: "a", count: Limits.textBytes + 1))), to: .own)
        }
    }

    @Test
    func editsShowTheLatestAndUnsendWinsOverAnyEdit() async throws {
        let (ana, ben) = try await friends()
        let id = try await ana.conversations.send(Draft(.text("first")), to: .pair(ben.peer.person))
        try await ana.conversations.edit(id, to: .text("second"))
        let theirs = MessageID(scope: .pair(ana.peer.person), author: id.author, sequence: id.sequence)
        #expect(try await eventually { try await ben.message(theirs)?.content == .text("second") })
        #expect(try await ben.message(theirs)?.isEdited == true)
        await #expect(throws: BurrowError.notAllowed) { try await ben.conversations.edit(theirs, to: .text("mine now")) }

        let forged = try ChatKinds.payload(ChatKinds.change, ChatChange.edit(target: Dot(device: id.author, sequence: id.sequence), content: .text("forged")))
        _ = try await ben.engine.append(forged, to: LogScope(.pair(ana.peer.person), me: ben.peer.person))
        try await ana.conversations.retract(id)
        world.advance(seconds: 60)
        let late = try ChatKinds.payload(ChatKinds.change, ChatChange.edit(target: Dot(device: id.author, sequence: id.sequence), content: .text("later edit")))
        _ = try await ana.engine.append(late, to: LogScope(.pair(ben.peer.person), me: ana.peer.person))
        #expect(try await eventually { try await ben.message(theirs)?.content == .retracted })
        #expect(try await ana.message(id)?.content == .retracted)
        #expect(try await ana.message(id)?.attachments == [])
    }

    @Test
    func readingClearsUnreadOnEveryDeviceAndTellsTheSender() async throws {
        let (ana, ben) = try await friends()
        let benTablet = try await world.device(of: ben)
        let first = try await ana.conversations.send(Draft(.text("one")), to: .pair(ben.peer.person))
        let second = try await ana.conversations.send(Draft(.text("two")), to: .pair(ben.peer.person))
        let scope = Scope.pair(ana.peer.person)
        #expect(try await eventually { await ben.item(scope)?.unread == 2 })
        #expect(try await eventually { await benTablet.item(scope)?.unread == 2 })

        try await ben.conversations.markRead(in: scope)
        #expect(await ben.item(scope)?.unread == 0)
        #expect(try await eventually { await benTablet.item(scope)?.unread == 0 })
        #expect(try await eventually { try await ana.message(second)?.status == .read })
        #expect(try await ana.message(first)?.status == .read)
        #expect(try await ana.message(second)?.receipts.read == [ben.peer.person])
        #expect(try await ana.message(second)?.receipts.isReadByAll == true)

        try await ben.conversations.setReadReceipts(false)
        #expect(try await eventually { await benTablet.chats.readReceipts == false })
        let third = try await ana.conversations.send(Draft(.text("three")), to: .pair(ben.peer.person))
        #expect(try await eventually { await ben.item(scope)?.unread == 1 })
        try await ben.conversations.markRead(in: scope)
        #expect(try await eventually { try await ana.message(third)?.status == .delivered })
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await ana.message(third)?.status == .delivered)
        #expect(try await ana.message(third)?.receipts.unshared == [ben.peer.person])
    }

    @Test
    func deletingClearingAndHidingFollowThePersonAcrossDevices() async throws {
        let (ana, ben) = try await friends()
        let anaLaptop = try await world.device(of: ana)
        let scope = Scope.pair(ben.peer.person)
        let kept = try await ana.conversations.send(Draft(.text("kept")), to: scope)
        let gone = try await ana.conversations.send(Draft(.text("gone")), to: scope)
        #expect(try await eventually { try await anaLaptop.messages(scope).count == 2 })

        try await ana.conversations.deleteForMe(gone)
        #expect(try await eventually { try await anaLaptop.messages(scope).map(\.id) == [kept] })
        #expect(try await ana.conversations.search("gone", in: nil).isEmpty)

        try await ana.conversations.hide(scope)
        #expect(try await eventually { await anaLaptop.item(scope) == nil })
        world.advance(seconds: 1)
        _ = try await ben.conversations.send(Draft(.text("back")), to: .pair(ana.peer.person))
        #expect(try await eventually { await anaLaptop.item(scope)?.last?.content == .text("back") })

        world.advance(seconds: 1)
        try await anaLaptop.conversations.clear(scope)
        #expect(try await eventually { try await ana.messages(scope).isEmpty })
        #expect(try await eventually { await ana.item(scope) == nil })
    }

    @Test
    func messagesTheAppReadsStayOutOfTheChatAndReachTheApp() async throws {
        let (ana, ben) = try await friends()
        let order = MessageKind<String>("test.order", version: 1, reader: .app, maximumBytes: 1024)
        let card = MessageKind<String>("test.card", version: 1, maximumBytes: 1024)
        let theirs = Scope.pair(ana.peer.person)
        let early = try await ana.conversations.send(Draft(.app(try order.payload("early"))), to: .pair(ben.peer.person))
        #expect(try await eventually { await ben.item(theirs)?.unread == 1 })
        #expect(try await ben.messages(theirs).count == 1)
        for node in [ana, ben] { try await node.engine.register([order.descriptor, card.descriptor]) }
        #expect(try await eventually { await ben.item(theirs) == nil })
        #expect(try await ben.messages(theirs).isEmpty)

        world.advance(seconds: 1)
        _ = try await ana.conversations.send(Draft(.app(try card.payload("look"))), to: .pair(ben.peer.person))
        world.advance(seconds: 1)
        let late = try await ana.conversations.send(Draft(.app(try order.payload("late"))), to: .pair(ben.peer.person))
        #expect(try await eventually { try await ben.conversations.messages(of: [order.descriptor.name], in: theirs).map(\.id.sequence) == [early.sequence, late.sequence] })
        #expect(await ben.item(theirs)?.unread == 1)
        #expect(await ben.item(theirs)?.last?.content == .app(try card.payload("look")))
        #expect(try await ben.messages(theirs).map(\.content) == [.app(try card.payload("look"))])
        for await event in ben.events {
            if case .messageReceived(let message, _, _) = event { #expect(message.id.sequence != late.sequence) }
            if case .appMessageReceived(let message, let isFromMe) = event {
                #expect(message.id.sequence == late.sequence && !isFromMe)
                break
            }
        }

        try await ben.conversations.markRead(in: theirs)
        #expect(await ben.item(theirs)?.unread == 0)
        try await ben.conversations.clear(theirs)
        #expect(try await ben.messages(theirs).isEmpty)
        #expect(try await ben.conversations.messages(of: [order.descriptor.name, card.descriptor.name], in: theirs).map(\.content) == [.app(try order.payload("early")), .app(try order.payload("late"))])
        #expect(await ben.item(theirs) == nil)
    }

    @Test
    func messagesOfAKindComeWithoutTheRestOfTheChat() async throws {
        let (ana, ben) = try await friends()
        let card = MessageKind<String>("test.card", version: 1, maximumBytes: 1024)
        let theirs = Scope.pair(ana.peer.person)
        var cards: [MessageID] = []
        for name in ["one", "two", "three"] {
            _ = try await ana.conversations.send(Draft(.text(name)), to: .pair(ben.peer.person))
            world.advance(seconds: 1)
            cards.append(try await ana.conversations.send(Draft(.app(try card.payload(name))), to: .pair(ben.peer.person)))
            world.advance(seconds: 1)
        }
        let sequences = cards.map(\.sequence)
        #expect(try await eventually { try await ben.conversations.messages(of: [card.descriptor.name], in: theirs).map(\.id.sequence) == sequences })
        #expect(try await ben.conversations.messages(of: [card.descriptor.name], in: theirs, newest: 1).map(\.content) == [.app(try card.payload("three"))])
        #expect(try await ben.conversations.messages(of: ["test.other"], in: theirs).isEmpty)

        try await ana.conversations.retract(cards[2])
        #expect(try await eventually { try await ben.conversations.messages(of: [card.descriptor.name], in: theirs, newest: 1).map(\.content) == [.app(try card.payload("two"))] })
        try await ben.conversations.clear(theirs)
        #expect(try await ben.conversations.messages(of: [card.descriptor.name], in: theirs).isEmpty)
    }

    @Test
    func savedMessagesStayOnMyDevicesAndSearchFindsAnyScript() async throws {
        let ana = try await world.person(named: "Ana")
        let laptop = try await world.device(of: ana)
        let id = try await ana.conversations.send(Draft(.text("钥匙在门垫下面")), to: .own)
        #expect(try await eventually { try await laptop.messages(.own).map(\.id) == [id] })
        #expect(try await laptop.message(id)?.status == .delivered)
        #expect(try await eventually { await laptop.items().first?.title == .saved })
        #expect(try await laptop.conversations.search("门垫", in: .own).map(\.id) == [id])
        #expect(try await laptop.conversations.search("KEY", in: nil).isEmpty)
        _ = try await laptop.conversations.send(Draft(.text("Keys under the mat")), to: .own)
        #expect(try await eventually { try await ana.conversations.search("keys", in: nil).count == 1 })
    }

    @Test
    func unsendingASavedMessageLeavesNothingOnAnyDevice() async throws {
        let ana = try await world.person(named: "Ana")
        let laptop = try await world.device(of: ana)
        let kept = try await ana.conversations.send(Draft(.text("kept")), to: .own)
        let unsent = try await ana.conversations.send(Draft(.text("unsent")), to: .own)
        let view = await laptop.conversations.open(.own)
        #expect(try await eventually { try await laptop.messages(.own).map(\.id) == [kept, unsent] })
        try await laptop.conversations.retract(unsent)
        for device in [ana, laptop] {
            #expect(try await eventually { try await device.messages(.own).map(\.id) == [kept] })
            #expect(try await eventually { await device.item(.own)?.last?.id == kept })
            #expect(try await device.conversations.search("unsent", in: .own).isEmpty)
        }
        #expect(await MainActor.run { view.messages.map(\.id) } == [kept])
        let tablet = try await world.device(of: ana)
        #expect(try await eventually { try await tablet.messages(.own).map(\.id) == [kept] })
    }

    @Test
    func historyOnANewDeviceArrivesQuietlyAndRead() async throws {
        let (ana, ben) = try await friends()
        _ = try await ana.conversations.send(Draft(.text("old news")), to: .pair(ben.peer.person))
        #expect(try await eventually { await ben.item(.pair(ana.peer.person))?.unread == 1 })
        world.advance(seconds: 3600)
        let tablet = try await world.device(of: ben)
        #expect(try await eventually { try await tablet.messages(.pair(ana.peer.person)).first?.arrival == .backfill })
        #expect(try await eventually { await tablet.item(.pair(ana.peer.person)) != nil })
        #expect(await tablet.item(.pair(ana.peer.person))?.unread == 0)
    }

    @Test
    func aMessageSentTheMomentAFriendshipBeginsArrivesAsNews() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let invite = AppPayload(kind: "game.room-invite", version: 1, bytes: Data([1, 2, 3]))
        let received = Mutex<[MessageContent]>([])
        let events = ana.events
        let listener = Task {
            for await event in events {
                if case .messageReceived(let message, _, _) = event { received.withLock { $0.append(message.content) } }
            }
        }
        defer { listener.cancel() }
        try await ana.talk.sendRequest(to: try await ana.talk.lookUp(try await ben.invite()))
        try await until { await ben.relation(of: ana.peer.person) == .requestReceived }
        await ana.setOnline(false)
        try await ben.area.accept(ana.peer.person)
        _ = try await ben.conversations.send(Draft(.app(invite)), to: .pair(ana.peer.person))
        world.advance(seconds: 60)
        await ana.setOnline(true)
        await ben.talk.catchUp()
        try await until { await ana.relation(of: ben.peer.person) == .friend }
        #expect(try await eventually { received.withLock { $0 } == [.app(invite)] })
        #expect(try await ana.messages(.pair(ben.peer.person)).first?.arrival == .live)
        #expect(await ana.item(.pair(ben.peer.person))?.unread == 1)
    }

    @Test
    func aNoteShowsAsTheMessageUntilTheSignedEntryReplacesIt() async throws {
        let (ana, ben) = try await friends()
        let scope = LogScope(.pair(ben.peer.person), me: ana.peer.person)
        let theirs = Scope.pair(ana.peer.person)
        let received = Mutex<[MessageContent]>([])
        let events = ben.events
        let listener = Task {
            for await event in events {
                if case .messageReceived(let message, _, _) = event { received.withLock { $0.append(message.content) } }
            }
        }
        defer { listener.cancel() }
        await ben.setOnline(false)
        _ = try await ana.conversations.send(Draft(.text("one")), to: .pair(ben.peer.person))
        let two = try await ana.conversations.send(Draft(.text("two")), to: .pair(ben.peer.person))
        let entry = try #require(try await ana.engine.entry(Dot(device: two.author, sequence: two.sequence), in: scope)?.decoded())
        guard case .message(let payload) = entry.content else { Issue.record("not a message"); return }

        #expect(await !ben.chats.receiveNote(in: scope, dot: Dot(device: ben.peer.device, sequence: two.sequence), time: entry.time, payload: payload))
        #expect(await ben.chats.receiveNote(in: scope, dot: Dot(device: two.author, sequence: two.sequence), time: entry.time, payload: payload))
        try await until { try await ben.messages(theirs).map(\.content) == [.text("two")] }
        #expect(await ben.item(theirs)?.unread == 1)
        try await ben.conversations.markRead(in: theirs)

        await ben.setOnline(true)
        try await until { try await ben.messages(theirs).map(\.content) == [.text("one"), .text("two")] }
        #expect(try await eventually { await ben.item(theirs)?.unread == 1 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(await ben.item(theirs)?.unread == 1)
        #expect(received.withLock { $0 } == [.text("two"), .text("one")])
    }

    @Test
    func aCarriersHeldMarkShowsUntilTheFriendHasTheMessage() async throws {
        let (ana, ben) = try await friends()
        await ben.setOnline(false)
        let id = try await ana.conversations.send(Draft(.text("see you")), to: .pair(ben.peer.person))
        #expect(try await ana.message(id)?.status == .sending)
        #expect(try await ana.conversations.unsent() == [id])
        let mark = HeldMark(scope: LogScope(.pair(ben.peer.person), me: ana.peer.person), author: id.author, heldBy: .mutualFriend)
        try await ana.engine.apply(.raise(key: try Wire.encode(mark), to: id.sequence), to: HeldMark.kind.name)
        try await until { try await ana.message(id)?.status == .held(.mutualFriend) }
        #expect(try await ana.conversations.unsent().isEmpty)
        let next = try await ana.conversations.send(Draft(.text("bring a coat")), to: .pair(ben.peer.person))
        #expect(try await ana.conversations.unsent() == [next])
        await ben.setOnline(true)
        try await until { try await ana.message(id)?.status == .delivered }
    }

    @Test func aMessageSentRightAfterClearingStaysVisible() async throws {
        let (ana, ben) = try await friends()
        let scope = Scope.pair(ben.peer.person)
        _ = try await ana.conversations.send(Draft(.text("old")), to: scope)
        try await ana.conversations.clear(scope)
        try #require(try await ana.messages(scope).isEmpty)
        let next = try await ana.conversations.send(Draft(.text("new")), to: scope)
        try await until { try await ben.messages(.pair(ana.peer.person)).contains { $0.content == .text("new") } }
        #expect(try await ana.messages(scope).map(\.id) == [next])
        #expect(try await ana.conversations.search("new", in: scope).count == 1)
    }

    @Test func clearingKeepsMessagesThisDeviceHadNotSeen() async throws {
        let (ana, ben) = try await friends()
        let scope = Scope.pair(ana.peer.person)
        let target = Scope.pair(ben.peer.person)
        _ = try await ana.conversations.send(Draft(.text("old")), to: target)
        try await until { await ben.item(scope)?.unread == 1 }
        await ben.setOnline(false)
        world.advance(seconds: 10)
        let pending = try await ana.conversations.send(Draft(.text("pending")), to: target)
        world.advance(seconds: 10)
        try await ben.conversations.clear(scope)
        try #require(try await ben.messages(scope).isEmpty)
        await ben.setOnline(true)
        await ana.engine.catchUp()
        try await until { try await ana.message(pending)?.status == .delivered }
        #expect(try await ben.messages(scope).map(\.content) == [.text("pending")])
        #expect(try await ben.conversations.search("pending", in: scope).count == 1)
        #expect(try await ben.conversations.search("old", in: scope).isEmpty)
    }

    @Test func aHiddenChatComesBackForAMessageThisDeviceHadNotSeen() async throws {
        let (ana, ben) = try await friends()
        let scope = Scope.pair(ana.peer.person)
        _ = try await ana.conversations.send(Draft(.text("old")), to: .pair(ben.peer.person))
        try await until { await ben.item(scope) != nil }
        await ben.setOnline(false)
        world.advance(seconds: 10)
        _ = try await ana.conversations.send(Draft(.text("pending")), to: .pair(ben.peer.person))
        world.advance(seconds: 10)
        try await ben.conversations.hide(scope)
        try #require(await ben.item(scope) == nil)
        await ben.setOnline(true)
        await ana.engine.catchUp()
        try await until { await ben.item(scope)?.last?.content == .text("pending") }
    }

    @Test func readingAfterAClearStillSendsAReceipt() async throws {
        let (ana, ben) = try await friends()
        let scope = Scope.pair(ana.peer.person)
        let old = try await ana.conversations.send(Draft(.text("old")), to: .pair(ben.peer.person))
        try await until { await ben.item(scope)?.unread == 1 }
        try await ben.conversations.clear(scope)
        try #require(try await ben.messages(scope).isEmpty)
        world.advance(seconds: 10)
        let next = try await ana.conversations.send(Draft(.text("new")), to: .pair(ben.peer.person))
        try await until { await ben.item(scope)?.unread == 1 }
        try await ben.conversations.markRead(in: scope)
        #expect(await ben.item(scope)?.unread == 0)
        try await until { try await ana.message(next)?.status == .read }
        #expect(try await ana.message(old)?.status != .read)
    }

    @Test func readingManyMessagesAfterAClearTellsTheSenderAboutAll() async throws {
        let (ana, ben) = try await friends()
        let scope = Scope.pair(ana.peer.person)
        let old = try await ana.conversations.send(Draft(.text("old")), to: .pair(ben.peer.person))
        try await until { await ben.item(scope)?.unread == 1 }
        try await ben.conversations.clear(scope)
        world.advance(seconds: 10)
        var sent: [MessageID] = []
        for number in 0..<170 { sent.append(try await ana.conversations.send(Draft(.text("\(number)")), to: .pair(ben.peer.person))) }
        try await until { await ben.item(scope)?.unread == 170 }
        try await ben.conversations.markRead(in: scope)
        let (first, last) = (sent[0], sent[169])
        try await until { try await ana.message(last)?.status == .read }
        try await until { try await ana.message(first)?.status == .read }
        #expect(try await ana.message(old)?.status != .read)
    }

    @Test func aReceiptOverItsSizeLimitGoesOutInParts() throws {
        let devices = (0..<200).map { _ in DeviceID.random() }
        let receipt = Receipt(through: devices.map { Dot(device: $0, sequence: 1 << 40) }.sorted(), beyond: (0..<500).map { Dot(device: devices[0], sequence: $0) })
        let payloads = try receipt.payloads()
        #expect(payloads.count > 1 && payloads.allSatisfy { $0.bytes.count <= ChatKinds.receipt.maximumBytes })
        let parts = payloads.compactMap { ChatKinds.decoded(Receipt.self, $0, ChatKinds.receipt) }
        #expect(parts.flatMap(\.through) == receipt.through)
        #expect(parts.flatMap(\.beyond) == receipt.beyond)
        #expect(try Receipt(through: [], beyond: [receipt.beyond[0]]).payloads().count == 1)
    }

    @Test func aRefreshThatCantReadLeavesTheChatAsItIs() async throws {
        let (ana, ben) = try await friends()
        let scope = Scope.pair(ana.peer.person)
        let id = try await ana.conversations.send(Draft(.text("first")), to: .pair(ben.peer.person))
        try await until { try await ben.messages(scope).map(\.content) == [.text("first")] }
        let view = await ben.conversations.open(scope)
        let shown = LogScope(scope, me: ben.peer.person)

        try await ben.whileUnreadable("chat_messages") { await ben.chats.refresh(shown) }
        #expect(await MainActor.run { view.messages.map(\.content) } == [.text("first")])
        try await ana.conversations.edit(id, to: .text("second"))
        try await until { await MainActor.run { view.messages.map(\.content) } == [.text("second")] }
    }
}
