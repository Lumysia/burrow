import Foundation
import Synchronization

package final class Newest<Value: Equatable & Sendable>: Sendable {
    private struct State {
        var value: Value
        var watchers: [UUID: AsyncStream<Value>.Continuation] = [:]
        var finished = false
    }

    private let state: Mutex<State>

    package init(_ value: Value) {
        state = Mutex(State(value: value))
    }

    package var value: Value { state.withLock { $0.value } }

    package var updates: AsyncStream<Value> {
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        state.withLock { state in
            continuation.yield(state.value)
            if state.finished { continuation.finish() } else { state.watchers[id] = continuation }
        }
        continuation.onTermination = { [weak self] _ in self?.state.withLock { _ = $0.watchers.removeValue(forKey: id) } }
        return stream
    }

    package func show(_ value: Value) {
        state.withLock { state in
            guard !state.finished, state.value != value else { return }
            state.value = value
            for watcher in state.watchers.values { watcher.yield(value) }
        }
    }

    package func finish(with value: Value) {
        let watchers = state.withLock { state -> [AsyncStream<Value>.Continuation] in
            guard !state.finished else { return [] }
            state.finished = true
            state.value = value
            defer { state.watchers = [:] }
            return Array(state.watchers.values)
        }
        for watcher in watchers {
            watcher.yield(value)
            watcher.finish()
        }
    }
}
