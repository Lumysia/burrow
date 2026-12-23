import BurrowCore
import Foundation
import GRDB

extension SyncEngine: RecordEngine {
    package func register(_ kinds: [KindDescriptor]) async throws(BurrowError) {
        var registry = registry
        try database { db in
            let registered = try registry.register(kinds, db)
            if case .success = registered {
                for projection in projections { try projection.registered(kinds, db) }
            }
            return registered
        }.get()
        self.registry = registry
    }

    package func apply(_ operation: RecordOperation, to kind: KindName) async throws(BurrowError) {
        let (rule, readers) = try registry.record(kind).get()
        guard Self.operation(operation, fits: rule) else { throw .wrongCategory(kind) }
        let own = LogScope.own(me.peer.person)
        var bases: [LogScope: Digest?] = [own: await membership.basis(of: own)]
        for scope in await membership.scopes(for: readers) where scope != own {
            bases[scope] = await membership.basis(of: scope)
        }
        try database { db in
            let change = try Self.change(for: operation, in: ownSlot(kind, rule), db)
            let original = try write(.record(kind: kind, rule: rule, change: change, origin: nil), to: own, basis: bases[own] ?? nil, db)
            let origin = Origin(dot: original.dot, time: original.time)
            for (scope, basis) in bases where scope != own {
                try write(.record(kind: kind, rule: rule, change: change, origin: origin), to: scope, basis: basis, db)
            }
        }
        for scope in bases.keys { await wrote(scope) }
        publishRecordChanges()
    }

    package func descriptor(of kind: KindName) -> KindDescriptor? {
        registry.kinds[kind]
    }

    package func state(of kind: KindName) async throws(BurrowError) -> RecordState {
        try stateOfRegistered(kind)
    }

    package func state(of kind: KindName, by person: PersonID) async throws(BurrowError) -> RecordState {
        guard person != me.peer.person else { return try stateOfRegistered(kind) }
        let (rule, _) = try registry.record(kind).get()
        return try records(of: kind, rule: rule, in: LogScope(.pair(person), me: me.peer.person), of: person)
    }

    package nonisolated func changes(of kind: KindName) -> AsyncStream<RecordState> {
        let (stream, continuation) = AsyncStream<RecordState>.makeStream()
        let id = UUID()
        Task { await self.watchRecords(kind, continuation, id: id) }
        continuation.onTermination = { _ in Task { await self.unwatchRecords(kind, id) } }
        return stream
    }

    package func seed(_ scope: LogScope, for readers: Readers) async throws(BurrowError) {
        let basis = await membership.basis(of: scope)
        let listed = Set(await membership.devices(in: .own(me.peer.person)).filter(\.isActive).map(\.peer.device))
        for descriptor in registry.kinds.values {
            guard case .record(let rule, readers) = descriptor.category else { continue }
            try database { db in
                let target = RecordSlot(kind: descriptor.name, rule: rule, scope: scope, person: me.peer.person)
                for content in try RecordCopies(source: ownSlot(descriptor.name, rule), target: target, writer: me.peer.device, listed: listed).owed(db) {
                    try write(content, to: scope, basis: basis, db)
                }
            }
        }
        await wrote(scope)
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
}
