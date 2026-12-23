import Foundation

package enum RecordOperation: Hashable, Sendable {
    case set(key: Data, value: Data?)
    case insert(Data)
    case remove(Data)
    case setOwn(Data)
    case raise(key: Data, to: UInt64)
}

package enum RecordState: Hashable, Sendable {
    case latest([Data: Data])
    case set(Set<Data>)
    case perDevice([DeviceID: Data])
    case maximum([Data: UInt64])
}

package protocol RecordEngine: Sendable {
    func register(_ kinds: [KindDescriptor]) async throws(BurrowError)
    func apply(_ operation: RecordOperation, to kind: KindName) async throws(BurrowError)
    func state(of kind: KindName) async throws(BurrowError) -> RecordState
    func changes(of kind: KindName) -> AsyncStream<RecordState>
    func state(of kind: KindName, by person: PersonID) async throws(BurrowError) -> RecordState
    func changes(ofOthers kind: KindName) -> AsyncStream<PersonID>
}

package protocol StatusEngine: Sendable {
    func publish(_ value: Data?, key: String, as kind: KindName) async throws(BurrowError)
    func entries(of kind: KindName) -> AsyncStream<[StatusEntry<Data>]>
}

public struct AppData: Sendable {
    package let records: any RecordEngine
    package let statuses: any StatusEngine

    package init(records: any RecordEngine, statuses: any StatusEngine) {
        self.records = records
        self.statuses = statuses
    }

    public func register(_ kinds: [any DataKind]) async throws(BurrowError) {
        let kinds = kinds.map(\.descriptor)
        guard kinds.allSatisfy({ $0.maximumBytes <= Limits.kindBytes }) else { throw .tooLarge(limit: Limits.kindBytes) }
        try await records.register(kinds)
    }

    public func of(_ person: PersonID) -> SharedData {
        SharedData(records: records, person: person)
    }

    public func others(changing kind: some DataKind) -> AsyncStream<PersonID> {
        records.changes(ofOthers: kind.descriptor.name)
    }

    public func set<Key, Value>(_ value: Value?, for key: Key, in kind: LatestRecords<Key, Value>) async throws(BurrowError) {
        try await apply(.set(key: identified(key, for: kind), value: try value.map { value throws(BurrowError) in try encoded(value, for: kind) }), to: kind)
    }

    public func values<Key, Value>(in kind: LatestRecords<Key, Value>) async throws(BurrowError) -> [Key: Value] {
        Self.latest(try await records.state(of: kind.descriptor.name), kind)
    }

    public func changes<Key, Value>(in kind: LatestRecords<Key, Value>) -> AsyncStream<[Key: Value]> {
        records.changes(of: kind.descriptor.name).mapped { Self.latest($0, kind) }
    }

    public func insert<Element>(_ element: Element, into kind: RecordSet<Element>) async throws(BurrowError) {
        try await apply(.insert(identified(element, for: kind)), to: kind)
    }

    public func remove<Element>(_ element: Element, from kind: RecordSet<Element>) async throws(BurrowError) {
        try await apply(.remove(identified(element, for: kind)), to: kind)
    }

    public func elements<Element>(in kind: RecordSet<Element>) async throws(BurrowError) -> Set<Element> {
        Self.elements(try await records.state(of: kind.descriptor.name), kind)
    }

    public func changes<Element>(in kind: RecordSet<Element>) -> AsyncStream<Set<Element>> {
        records.changes(of: kind.descriptor.name).mapped { Self.elements($0, kind) }
    }

    public func insert<Element>(_ element: Element, into kind: GrowingSet<Element>) async throws(BurrowError) {
        try await apply(.insert(identified(element, for: kind)), to: kind)
    }

    public func elements<Element>(in kind: GrowingSet<Element>) async throws(BurrowError) -> Set<Element> {
        Self.elements(try await records.state(of: kind.descriptor.name), kind)
    }

    public func changes<Element>(in kind: GrowingSet<Element>) -> AsyncStream<Set<Element>> {
        records.changes(of: kind.descriptor.name).mapped { Self.elements($0, kind) }
    }

    public func set<Value>(_ value: Value, in kind: PerDeviceRecords<Value>) async throws(BurrowError) {
        try await apply(.setOwn(encoded(value, for: kind)), to: kind)
    }

    public func values<Value>(in kind: PerDeviceRecords<Value>) async throws(BurrowError) -> [DeviceID: Value] {
        Self.perDevice(try await records.state(of: kind.descriptor.name), kind)
    }

    public func changes<Value>(in kind: PerDeviceRecords<Value>) -> AsyncStream<[DeviceID: Value]> {
        records.changes(of: kind.descriptor.name).mapped { Self.perDevice($0, kind) }
    }

    public func raise<Key>(_ key: Key, to value: UInt64, in kind: MaximumRecords<Key>) async throws(BurrowError) {
        guard Int64(exactly: value) != nil else { throw .invalid }
        try await apply(.raise(key: identified(key, for: kind), to: value), to: kind)
    }

    public func values<Key>(in kind: MaximumRecords<Key>) async throws(BurrowError) -> [Key: UInt64] {
        Self.maximum(try await records.state(of: kind.descriptor.name), kind)
    }

    public func changes<Key>(in kind: MaximumRecords<Key>) -> AsyncStream<[Key: UInt64]> {
        records.changes(of: kind.descriptor.name).mapped { Self.maximum($0, kind) }
    }

    public func publish<Value>(_ value: Value?, key: String = "", as kind: StatusKind<Value>) async throws(BurrowError) {
        try await statuses.publish(value.map { value throws(BurrowError) in try encoded(value, for: kind) }, key: key, as: kind.descriptor.name)
    }

    public func entries<Value>(of kind: StatusKind<Value>) -> AsyncStream<[StatusEntry<Value>]> {
        statuses.entries(of: kind.descriptor.name).mapped { entries in
            entries.compactMap { entry in
                Self.decoded(Value.self, entry.value, kind).map { StatusEntry(peer: entry.peer, key: entry.key, value: $0, updated: entry.updated) }
            }
        }
    }

    private func apply(_ operation: RecordOperation, to kind: some DataKind) async throws(BurrowError) {
        try await records.apply(operation, to: kind.descriptor.name)
    }

    private func encoded(_ value: some Encodable, for kind: some DataKind) throws(BurrowError) -> Data {
        try limited(try? Wire.encode(value), kind)
    }

    private func identified(_ value: some Encodable, for kind: some DataKind) throws(BurrowError) -> Data {
        try limited(try? Wire.identity(value), kind)
    }

    private func limited(_ bytes: Data?, _ kind: some DataKind) throws(BurrowError) -> Data {
        guard let bytes else { throw .invalid }
        guard bytes.count <= kind.descriptor.maximumBytes else { throw .tooLarge(limit: kind.descriptor.maximumBytes) }
        return bytes
    }

    fileprivate static func decoded<Value: Decodable>(_ type: Value.Type, _ bytes: Data, _ kind: some DataKind) -> Value? {
        try? Wire.decode(type, from: bytes, limit: kind.descriptor.maximumBytes)
    }

    fileprivate static func latest<Key, Value>(_ state: RecordState, _ kind: LatestRecords<Key, Value>) -> [Key: Value] {
        guard case .latest(let entries) = state else { return [:] }
        return Dictionary(entries.compactMap { key, value in
            guard let key = decoded(Key.self, key, kind), let value = decoded(Value.self, value, kind) else { return nil }
            return (key, value)
        }, uniquingKeysWith: { first, _ in first })
    }

    fileprivate static func elements<Element: Decodable & Hashable>(_ state: RecordState, _ kind: some DataKind) -> Set<Element> {
        guard case .set(let elements) = state else { return [] }
        return Set(elements.compactMap { decoded(Element.self, $0, kind) })
    }

    fileprivate static func perDevice<Value>(_ state: RecordState, _ kind: PerDeviceRecords<Value>) -> [DeviceID: Value] {
        guard case .perDevice(let values) = state else { return [:] }
        return values.compactMapValues { decoded(Value.self, $0, kind) }
    }

    fileprivate static func maximum<Key>(_ state: RecordState, _ kind: MaximumRecords<Key>) -> [Key: UInt64] {
        guard case .maximum(let values) = state else { return [:] }
        return Dictionary(values.compactMap { key, value in decoded(Key.self, key, kind).map { ($0, value) } }, uniquingKeysWith: max)
    }
}

public struct SharedData: Sendable {
    let records: any RecordEngine
    public let person: PersonID

    public func values<Key, Value>(in kind: LatestRecords<Key, Value>) async throws(BurrowError) -> [Key: Value] {
        AppData.latest(try await records.state(of: kind.descriptor.name, by: person), kind)
    }

    public func elements<Element>(in kind: RecordSet<Element>) async throws(BurrowError) -> Set<Element> {
        AppData.elements(try await records.state(of: kind.descriptor.name, by: person), kind)
    }

    public func elements<Element>(in kind: GrowingSet<Element>) async throws(BurrowError) -> Set<Element> {
        AppData.elements(try await records.state(of: kind.descriptor.name, by: person), kind)
    }

    public func values<Value>(in kind: PerDeviceRecords<Value>) async throws(BurrowError) -> [DeviceID: Value] {
        AppData.perDevice(try await records.state(of: kind.descriptor.name, by: person), kind)
    }

    public func values<Key>(in kind: MaximumRecords<Key>) async throws(BurrowError) -> [Key: UInt64] {
        AppData.maximum(try await records.state(of: kind.descriptor.name, by: person), kind)
    }
}

extension AsyncStream {
    package func mapped<Mapped: Sendable>(_ transform: @escaping @Sendable (Element) -> Mapped) -> AsyncStream<Mapped> where Element: Sendable {
        let (stream, continuation) = AsyncStream<Mapped>.makeStream()
        let task = Task {
            for await element in self { continuation.yield(transform(element)) }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
