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

    package static let silence = BoardSilence(reason: "memory: connection refused")

    package func read(_ slot: BoardSlot) async -> BoardReading {
        if let delay = readDelay.withLock({ $0 }) { try? await Task.sleep(for: delay) }
        let isReachable = reachable.withLock { $0 }
        if isReachable, let record = records.withLock({ $0[slot.secret] }) { return BoardReading(records: [record]) }
        if let delay = missDelay.withLock({ $0 }) { try? await Task.sleep(for: delay) }
        return BoardReading(records: [], silences: isReachable ? [] : [Self.silence])
    }

    package func answers(_ slot: BoardSlot) -> AsyncStream<BoardReading> {
        AsyncStream { answer in
            Task {
                answer.yield(await read(slot))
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

    private struct State {
        var entries: [UUID: [LocalEntry]] = [:]
        var routes: [String: String] = [:]
        var watchers: [UUID: AsyncStream<[LocalEntry]>.Continuation] = [:]
    }

    private let state = Mutex(State())

    private func change(_ step: (inout State) -> Void) {
        state.withLock { state in
            step(&state)
            let entries = state.entries.values.flatMap { $0 }
            for watcher in state.watchers.values { watcher.yield(entries) }
        }
    }

    package final class Node: LocalNetwork {
        let id = UUID()
        let lan: MemoryLan

        package init(_ lan: MemoryLan) { self.lan = lan }

        package func announce(_ entries: [LocalEntry], answeringAt port: UInt16?) async {
            lan.change { state in
                for old in state.entries[id] ?? [] { state.routes[old.name] = nil }
                state.entries[id] = entries
                if let port { for entry in entries { state.routes[entry.name] = "127.0.0.1:\(port)" } }
            }
        }

        package func sightings() async -> AsyncStream<[LocalEntry]> {
            let (stream, continuation) = AsyncStream<[LocalEntry]>.makeStream()
            lan.change { $0.watchers[UUID()] = continuation }
            return stream
        }

        package func route(to name: String) async -> String? { lan.state.withLock { $0.routes[name] } }

        package func cutOffs() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }

        package func allow(_ isAllowed: Bool) async {}

        package func access() async -> NetworkReport.LocalAccess { .allowed }

        package func stop() async { lan.change { $0.entries[id] = nil } }
    }
}

package struct FixedAddress: AddressSource {
    package let address: DeviceAddress
    package let localPort: UInt16?

    package init(address: DeviceAddress, localPort: UInt16? = nil) {
        self.address = address
        self.localPort = localPort
    }

    package func addressChanged(from known: DeviceAddress, within limit: Duration) async -> DeviceAddress {
        try? await Task.sleep(for: limit)
        return address
    }
}
