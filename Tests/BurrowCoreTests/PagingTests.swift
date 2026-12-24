import Foundation
import Synchronization
import Testing
@testable import BurrowCore

@MainActor
struct PagingTests {
    final class Gate: Sendable {
        private let waiting = Mutex<CheckedContinuation<Void, Never>?>(nil)

        func wait() async {
            await withCheckedContinuation { continuation in waiting.withLock { $0 = continuation } }
        }

        var isReached: Bool { waiting.withLock { $0 != nil } }

        func open() { waiting.withLock { $0.take() }?.resume() }
    }

    func reached(_ gate: Gate) async {
        while !gate.isReached { await Task.yield() }
    }

    func message(_ sequence: UInt64, _ text: String) -> Message {
        Message(id: MessageID(scope: .own, author: Self.device, sequence: sequence), sender: Self.person, sentAt: Date(timeIntervalSince1970: Double(sequence)), content: .text(text), isRead: true)
    }

    func moment(_ sequence: UInt64, _ text: String) -> Moment {
        Moment(id: Self.moments[Int(sequence)], author: Self.person, postedAt: Date(timeIntervalSince1970: Double(sequence)), text: text)
    }

    static let device = DeviceID.random()
    static let person = PersonID.random()
    static let moments = (0..<10).map { _ in MomentID.random() }

    @Test func aMessageChangedWhileItsPageLoadsKeepsTheChange() async throws {
        let gate = Gate()
        let page = [message(1, "first"), message(2, "before"), message(3, "gone")]
        let newest = message(9, "newest")
        let loader = ConversationView(scope: .own, list: ChatList(directory: FriendDirectory(me: Self.person)), history: HistoryStatus()) { before, _ in
            guard before != nil else { return MessagePage(messages: [newest], hasOlder: true) }
            await gate.wait()
            return MessagePage(messages: page, hasOlder: false)
        }
        try await loader.loadOlder()
        let loading = Task { try await loader.loadOlder() }
        await reached(gate)
        loader.apply(message(2, "after"))
        loader.forget(message(3, "gone").id)
        gate.open()
        try await loading.value
        #expect(loader.messages.map(\.content) == [.text("first"), .text("after"), .text("newest")])
    }

    @Test(arguments: [true, false]) func aPageReadBeforeARefreshIsRefreshedOnceShown(refreshesWhileLoading: Bool) async throws {
        let gate = Gate()
        let page = [message(1, "before")]
        let refreshes = Mutex(0)
        let view = ConversationView(scope: .own, list: ChatList(directory: FriendDirectory(me: Self.person)), history: HistoryStatus(), refresh: { refreshes.withLock { $0 += 1 } }) { _, _ in
            await gate.wait()
            return MessagePage(messages: page, hasOlder: false)
        }
        let loading = Task { try await view.loadOlder() }
        await reached(gate)
        if refreshesWhileLoading { #expect(view.messagesToRefresh().isEmpty) }
        gate.open()
        try await loading.value
        #expect(refreshes.withLock(\.self) == (refreshesWhileLoading ? 1 : 0))
        #expect(view.messagesToRefresh().map(\.content) == [.text("before")])
    }

    @Test func aPostChangedOrRemovedWhileItsPageLoadsStaysThatWay() async throws {
        let gate = Gate()
        let page = [moment(3, "gone"), moment(2, "before"), moment(1, "first")]
        let feed = MomentFeed { _, _ in
            await gate.wait()
            return MomentPage(moments: page, hasOlder: false)
        }
        let loading = Task { try await feed.loadOlder() }
        await reached(gate)
        feed.apply(moment(2, "after"))
        feed.forget(moment(3, "gone").id)
        gate.open()
        try await loading.value
        #expect(feed.moments.map(\.text) == ["after", "first"])
    }

    @Test(arguments: [true, false]) func whatArrivesWhileAPageLoadsIsShownOnceThePageReachesIt(hasOlder: Bool) async throws {
        let gate = Gate()
        let (newest, oldest) = (message(9, "newest"), message(3, "oldest"))
        let view = ConversationView(scope: .own, list: ChatList(directory: FriendDirectory(me: Self.person)), history: HistoryStatus()) { before, _ in
            guard before != nil else { return MessagePage(messages: [newest], hasOlder: true) }
            await gate.wait()
            return MessagePage(messages: [oldest], hasOlder: hasOlder)
        }
        try await view.loadOlder()
        let loading = Task { try await view.loadOlder() }
        await reached(gate)
        view.apply(message(5, "between"))
        view.apply(message(1, "beyond"))
        view.apply(message(6, "gone"))
        view.forget(message(6, "gone").id)
        #expect(view.messages.map(\.content) == [.text("newest")])
        gate.open()
        try await loading.value
        #expect(view.messages.map(\.content) == (hasOlder ? [] : [.text("beyond")]) + [.text("oldest"), .text("between"), .text("newest")])
    }

    @Test(arguments: [true, false]) func aPostThatArrivesWhileAPageLoadsIsShownOnceThePageReachesIt(hasOlder: Bool) async throws {
        let gate = Gate()
        let (newest, oldest) = (moment(9, "newest"), moment(3, "oldest"))
        let feed = MomentFeed { before, _ in
            guard before != nil else { return MomentPage(moments: [newest], hasOlder: true) }
            await gate.wait()
            return MomentPage(moments: [oldest], hasOlder: hasOlder)
        }
        try await feed.loadOlder()
        let loading = Task { try await feed.loadOlder() }
        await reached(gate)
        feed.apply(moment(5, "between"))
        feed.apply(moment(1, "beyond"))
        feed.apply(moment(6, "gone"))
        feed.forget(moment(6, "gone").id)
        gate.open()
        try await loading.value
        #expect(feed.moments.map(\.text) == ["newest", "between", "oldest"] + (hasOlder ? [] : ["beyond"]))
    }

    @Test func postsOfTheSameMomentPageInTheOrderTheStoreKeepsThem() async throws {
        let stored = Self.moments.sorted(by: >).map { Moment(id: $0, author: Self.person, postedAt: Date(timeIntervalSince1970: 1), text: "") }
        let feed = MomentFeed { before, _ in
            let start = before.flatMap { anchor in stored.firstIndex { $0.id == anchor.id } }.map { $0 + 1 } ?? 0
            let end = min(stored.count, start + 4)
            return MomentPage(moments: Array(stored[start..<end]), hasOlder: end < stored.count)
        }
        for loaded in [4, 8, 10] {
            try await feed.loadOlder()
            #expect(feed.moments == Array(stored.prefix(loaded)))
        }
        #expect(!feed.hasOlder)
    }
}
