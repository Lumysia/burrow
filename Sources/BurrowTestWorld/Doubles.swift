import BurrowCore
import BurrowFriends
import BurrowNetwork
import Foundation
import Synchronization

package final class MemorySecrets: SecretStore {
    package init() {}

    private let values = Mutex<[String: Data]>([:])

    package func read(_ name: String) throws(SecretError) -> Data? { values.withLock { $0[name] } }
    package func write(_ secret: Data, as name: String) throws(SecretError) { values.withLock { $0[name] = secret } }
    package func delete(_ name: String) throws(SecretError) { _ = values.withLock { $0.removeValue(forKey: name) } }
    package func deleteAll() throws(SecretError) { values.withLock { $0 = [:] } }
}

package final class MemoryBoards: FindingBoards {
    package init() {}

    private let records = Mutex<[Data: BoardRecord]>([:])
    private let reachable = Mutex(true)
    private let readDelay = Mutex<Duration?>(nil)
    private let missDelay = Mutex<Duration?>(nil)
    private let holding = Mutex<(on: Bool, held: [CheckedContinuation<Void, Never>])>((false, []))

    package func setReachable(_ on: Bool) { reachable.withLock { $0 = on } }

    package func delayReads(_ delay: Duration?) { readDelay.withLock { $0 = delay } }

    package func delayMisses(_ delay: Duration?) { missDelay.withLock { $0 = delay } }

    package func holdPuts(_ on: Bool) { holding.withLock { $0.on = on } }

    package var heldPuts: Int { holding.withLock { $0.held.count } }

    package func releaseHeldPuts() {
        for put in holding.withLock({ state in defer { state.held = [] }; return state.held }) { put.resume() }
    }

    package var values: [Data] { records.withLock { $0.values.map(\.value) } }

    package func put(_ value: Data, sequence: Int64, at slot: BoardSlot) async throws(BoardError) {
        await withCheckedContinuation { put in
            let held = holding.withLock { state in
                if state.on { state.held.append(put) }
                return state.on
            }
            if !held { put.resume() }
        }
        guard reachable.withLock({ $0 }) else { throw .unreachable }
        records.withLock { records in
            if (records[slot.secret]?.sequence ?? .min) < sequence { records[slot.secret] = BoardRecord(sequence: sequence, value: value) }
        }
    }

    package func get(_ slot: BoardSlot) async -> [BoardRecord] {
        if let delay = readDelay.withLock({ $0 }) { try? await Task.sleep(for: delay) }
        if reachable.withLock({ $0 }), let record = records.withLock({ $0[slot.secret] }) { return [record] }
        if let delay = missDelay.withLock({ $0 }) { try? await Task.sleep(for: delay) }
        return []
    }

    package func answers(_ slot: BoardSlot) -> AsyncStream<[BoardRecord]> {
        AsyncStream { answer in
            Task {
                answer.yield(await get(slot))
                answer.finish()
            }
        }
    }
}

extension AddressBook {
    package func address(of peer: PeerDevice) async -> DeviceAddress? {
        await addresses(of: peer).reduce(nil) { $1 }
    }
}

package final class MemoryLan: Sendable {
    package init() {}

    private let state = Mutex<(entries: [UUID: [LocalEntry]], watchers: [UUID: AsyncStream<LocalEntry>.Continuation])>(([:], [:]))

    package final class Node: LocalNetwork {
        let id = UUID()
        let lan: MemoryLan

        package init(_ lan: MemoryLan) { self.lan = lan }

        package func announce(_ entries: [LocalEntry]) async {
            let watchers = lan.state.withLock { state in
                state.entries[id] = entries
                return Array(state.watchers.values)
            }
            for watcher in watchers { for entry in entries { watcher.yield(entry) } }
        }

        package func found() -> AsyncStream<LocalEntry> {
            let (stream, continuation) = AsyncStream<LocalEntry>.makeStream()
            let existing = lan.state.withLock { state in
                state.watchers[UUID()] = continuation
                return state.entries.values.flatMap { $0 }
            }
            for entry in existing { continuation.yield(entry) }
            return stream
        }

        package func stop() async { lan.state.withLock { _ = $0.entries.removeValue(forKey: id) } }
    }
}

package struct FixedAddress: AddressSource {
    package let address: DeviceAddress

    package init(address: DeviceAddress) {
        self.address = address
    }

    package func addressChanged(from known: DeviceAddress, within limit: Duration) async -> DeviceAddress {
        try? await Task.sleep(for: limit)
        return address
    }
}
