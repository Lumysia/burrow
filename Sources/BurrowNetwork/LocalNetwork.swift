import BurrowCore
import Foundation
import Synchronization

package struct LocalEntry: Hashable, Sendable {
    package let name: String
    package let value: Data

    package init(name: String, value: Data) {
        self.name = name
        self.value = value
    }
}

package protocol LocalNetwork: Sendable {
    func announce(_ entries: [LocalEntry]) async
    func found() -> AsyncStream<LocalEntry>
    func stop() async
}

#if canImport(Network)
import Network

package final class BonjourNetwork: LocalNetwork {
    package static let serviceType = "_burrow._udp"
    static let chunkBytes = 200

    private let queue = DispatchQueue(label: "burrow.bonjour")
    private let state = Mutex<State>(State())

    private struct State {
        var listeners: [NWListener] = []
        var browser: NWBrowser?
        var watchers: [UUID: AsyncStream<LocalEntry>.Continuation] = [:]
    }

    package init() {}

    package func announce(_ entries: [LocalEntry]) async {
        let listeners = entries.compactMap { entry -> NWListener? in
            guard let listener = try? NWListener(using: .udp) else { return nil }
            listener.service = NWListener.Service(name: entry.name, type: Self.serviceType, domain: nil, txtRecord: Self.record(entry.value))
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: queue)
            return listener
        }
        let old = state.withLock { state in
            defer { state.listeners = listeners }
            return state.listeners
        }
        for listener in old { listener.cancel() }
    }

    package func found() -> AsyncStream<LocalEntry> {
        let (stream, continuation) = AsyncStream<LocalEntry>.makeStream()
        let id = UUID()
        let start = state.withLock { state -> Bool in
            state.watchers[id] = continuation
            return state.browser == nil
        }
        continuation.onTermination = { [weak self] _ in _ = self?.state.withLock { $0.watchers.removeValue(forKey: id) } }
        if start { browse() }
        return stream
    }

    package func stop() async {
        let (listeners, browser, watchers) = state.withLock { state in
            defer { state = State() }
            return (state.listeners, state.browser, Array(state.watchers.values))
        }
        for listener in listeners { listener.cancel() }
        browser?.cancel()
        for watcher in watchers { watcher.finish() }
    }

    private func browse() {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: .udp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint, case .bonjour(let record) = result.metadata, let value = Self.value(record) else { continue }
                let entry = LocalEntry(name: name, value: value)
                for watcher in state.withLock({ Array($0.watchers.values) }) { watcher.yield(entry) }
            }
        }
        state.withLock { $0.browser = browser }
        browser.start(queue: queue)
    }

    static func record(_ value: Data) -> NWTXTRecord {
        var record = NWTXTRecord()
        for (index, start) in stride(from: 0, to: value.count, by: chunkBytes).enumerated() {
            record.setEntry(.data(value.subdata(in: start..<min(start + chunkBytes, value.count))), for: String(index))
        }
        return record
    }

    static func value(_ record: NWTXTRecord) -> Data? {
        var value = Data()
        var index = 0
        while case .data(let chunk)? = record.getEntry(for: String(index)) {
            value.append(chunk)
            index += 1
        }
        return value.isEmpty ? nil : value
    }
}
#endif
