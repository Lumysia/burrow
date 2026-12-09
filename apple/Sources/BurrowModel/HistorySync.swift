import Foundation
import BurrowKit

public struct HistorySync: Equatable, Sendable {
    public var expected = 0
    public var received = 0
    public var conversations = 0

    public init(expected: Int = 0, received: Int = 0, conversations: Int = 0) {
        self.expected = expected
        self.received = received
        self.conversations = conversations
    }

    public var fraction: Double { expected == 0 ? 1 : min(1, Double(received) / Double(expected)) }
    public var done: Bool { received >= expected }
}

extension Friends {
    func historyComing(conversations: UInt64, messages: UInt64) {
        guard messages > 0 else { return }
        var sync = historySync ?? HistorySync()
        sync.expected = max(sync.expected, sync.received + Int(messages))
        sync.conversations = max(sync.conversations, Int(conversations))
        historySync = sync
    }

    func historyArrived(_ added: UInt64) {
        guard var sync = historySync else { return }
        sync.received += Int(added)
        historySync = sync.done ? nil : sync
    }
}
