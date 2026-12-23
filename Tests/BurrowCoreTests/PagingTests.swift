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
    static let moments = (0..<4).map { _ in MomentID.random() }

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
}
