import BurrowCore
import Foundation
import GRDB

extension SyncEngine: RecordEngine {
    package func register(_ kinds: [KindDescriptor]) async throws(BurrowError) {
        var registry = registry
        try database { db in try registry.register(kinds, db) }.get()
        self.registry = registry
    }

    package func apply(_ operation: RecordOperation, to kind: KindName) async throws(BurrowError) {
        let (rule, readers) = try registry.record(kind).get()
        guard Self.operation(operation, fits: rule) else { throw .wrongCategory(kind) }
        for scope in await membership.scopes(for: readers) {
            let basis = await membership.basis(of: scope)
            try database { db in
                let slot = RecordSlot(kind: kind, rule: rule, scope: scope, person: me.peer.person)
                _ = try write(.record(kind: kind, rule: rule, change: try Self.change(for: operation, in: slot, db)), to: scope, basis: basis, db)
            }
            await spread(scope)
        }
        publishRecordChanges()
    }

    package func state(of kind: KindName) async throws(BurrowError) -> RecordState {
        try stateOfRegistered(kind)
    }

    package nonisolated func changes(of kind: KindName) -> AsyncStream<RecordState> {
        let (stream, continuation) = AsyncStream<RecordState>.makeStream()
        let id = UUID()
        Task { await self.watchRecords(kind, continuation, id: id) }
        continuation.onTermination = { _ in Task { await self.unwatchRecords(kind, id) } }
        return stream
    }

    package func seed(_ scope: LogScope) async throws(BurrowError) {
        let basis = await membership.basis(of: scope)
        for descriptor in registry.kinds.values {
            guard case .record(let rule, .ownAndFriends) = descriptor.category else { continue }
            try database { db in
                let target = RecordSlot(kind: descriptor.name, rule: rule, scope: scope, person: me.peer.person)
                guard try Records.isEmpty(target, db) else { return }
                for change in Self.seedChanges(from: try Records.state(of: ownSlot(descriptor.name, rule), db), me: me.peer.device) {
                    _ = try write(.record(kind: descriptor.name, rule: rule, change: change), to: scope, basis: basis, db)
                }
            }
        }
        await spread(scope)
    }

    static func operation(_ operation: RecordOperation, fits rule: MergeRule) -> Bool {
        switch (operation, rule) {
        case (.set, .latestPerKey), (.insert, .addRemoveSet), (.insert, .growOnlySet), (.remove, .addRemoveSet), (.setOwn, .perDevice), (.raise, .maximum): true
        default: false
        }
    }

    static func change(for operation: RecordOperation, in slot: RecordSlot, _ db: Database) throws -> RecordChange {
        switch operation {
        case .set(let key, let value): .set(key: key, value: value, replaces: try Records.dots(of: key, in: slot, db))
        case .insert(let element): .insert(element)
        case .remove(let element): .remove(element, observed: try Records.dots(of: element, in: slot, db))
        case .setOwn(let value): .setOwn(value)
        case .raise(let key, let value): .raise(key: key, to: value)
        }
    }

    static func seedChanges(from state: RecordState, me: DeviceID) -> [RecordChange] {
        switch state {
        case .latest(let values): values.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map { .set(key: $0.key, value: $0.value, replaces: []) }
        case .set(let elements): elements.sorted { $0.lexicographicallyPrecedes($1) }.map { .insert($0) }
        case .perDevice(let values): values[me].map { [.setOwn($0)] } ?? []
        case .maximum(let values): values.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map { .raise(key: $0.key, to: $0.value) }
        }
    }
}
