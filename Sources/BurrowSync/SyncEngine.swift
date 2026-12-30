import BurrowCore
import Foundation
import GRDB

package struct LoggedMessage: Hashable, Sendable {
    package let scope: LogScope
    package let dot: Dot
    package let author: PersonID
    package let time: HybridTime
    package let shownTime: HybridTime
    package let basis: Digest?
    package let payload: AppPayload
    package let arrival: Arrival

    package init(scope: LogScope, dot: Dot, author: PersonID, time: HybridTime, shownTime: HybridTime? = nil, basis: Digest?, payload: AppPayload, arrival: Arrival) {
        self.scope = scope
        self.dot = dot
        self.author = author
        self.time = time
        self.shownTime = shownTime ?? time
        self.basis = basis
        self.payload = payload
        self.arrival = arrival
    }
}

package struct Post: Sendable {
    package let payload: AppPayload
    package let scope: LogScope

    package init(_ payload: AppPayload, to scope: LogScope) {
        self.payload = payload
        self.scope = scope
    }
}

package protocol LogProjection: Sendable {
    var owner: String { get }
    func apply(_ message: LoggedMessage, _ db: Database) throws
    func rebuilt(_ db: Database) throws
    func registered(_ kinds: [KindDescriptor], _ db: Database) throws
    func holdingsChanged(in scope: LogScope) async
    func awaitsBasis(of entry: EntryBody) -> Bool
    var graph: (any EntryGraph)? { get }
}

extension LogProjection {
    package func rebuilt(_ db: Database) throws {}
    package func registered(_ kinds: [KindDescriptor], _ db: Database) throws {}
    package func awaitsBasis(of entry: EntryBody) -> Bool { false }
    package var graph: (any EntryGraph)? { nil }
}

package actor SyncEngine {
    private let executor = QueueExecutor(label: "burrow.sync")
    package nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    let me: LocalDevice
    let store: Store
    let membership: any Membership
    let network: any Network
    let clock: HybridClock
    let hub: EventHub
    let history: HistoryStatus
    var registry = Registry()
    var sessions: [UUID: SessionState] = [:]
    var membershipVersion = 0
    var links: [PeerDevice: any Link] = [:]
    var fetching: [LogScope: [DeviceID: UInt64]] = [:]
    var publishedGaps: [HistoryGap] = []
    var historyTurn = 0
    var handed: [CarrierRoute: [DeviceID: [LogScope: [DeviceID: UInt64]]]] = [:]
    var growthWatchers: [UUID: AsyncStream<LogScope>.Continuation] = [:]
    var writeWatchers: [UUID: AsyncStream<LogScope>.Continuation] = [:]
    var owedReceipts: Set<DeviceID> = []
    var pendingAdvances: Set<LogKey> = []
    var provenAnchors: [LogKey: LogAnchor] = [:]
    var catching: Task<Void, Never>?
    var catchAgain = false
    var settling: [UUID: Settling] = [:]
    static let advanceChunk = 64
    private var recordWatchers: [KindName: [UUID: AsyncStream<RecordState>.Continuation]] = [:]
    private var messageWatchers: [UUID: AsyncStream<LoggedMessage>.Continuation] = [:]
    var membershipWatchers: [UUID: AsyncStream<Void>.Continuation] = [:]
    var forkWatchers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var peopleWatchers: [KindName: [UUID: AsyncStream<PersonID>.Continuation]] = [:]
    private var listener: Task<Void, Never>?
    var projections: [any LogProjection] = []

    package init(me: LocalDevice, store: Store, membership: any Membership, network: any Network, clock: HybridClock, hub: EventHub, history: HistoryStatus) {
        self.me = me
        self.store = store
        self.membership = membership
        self.network = network
        self.clock = clock
        self.hub = hub
        self.history = history
    }

    package func start() {
        guard listener == nil else { return }
        let links = network.links
        listener = Task { [weak self] in
            await self?.forgetUnknownReports()
            for await link in links { await self?.adopt(link) }
        }
    }

    package func close() async {
        listener?.cancel()
        listener = nil
        catching?.cancel()
        catching = nil
        for state in sessions.values { await state.session.close() }
        sessions = [:]
        links = [:]
        for watchers in recordWatchers.values { for watcher in watchers.values { watcher.finish() } }
        for watcher in messageWatchers.values { watcher.finish() }
        for watcher in membershipWatchers.values { watcher.finish() }
        membershipWatchers = [:]
        for watcher in forkWatchers.values { watcher.finish() }
        forkWatchers = [:]
        for watcher in growthWatchers.values { watcher.finish() }
        growthWatchers = [:]
        for watcher in writeWatchers.values { watcher.finish() }
        writeWatchers = [:]
        for watchers in peopleWatchers.values { for watcher in watchers.values { watcher.finish() } }
        peopleWatchers = [:]
        recordWatchers = [:]
        messageWatchers = [:]
    }

    func database<T>(_ body: (Database) throws -> T) throws(BurrowError) -> T {
        do {
            let result = try store.write(body)
            let messages = pendingMessages
            pendingMessages = []
            for message in messages { for watcher in messageWatchers.values { watcher.yield(message) } }
            if hasForked { for watcher in forkWatchers.values { watcher.yield() } }
            hasForked = false
            return result
        } catch {
            pendingMessages = []
            hasForked = false
            changedKinds = []
            changedPeople = [:]
            throw BurrowError(storing: error)
        }
    }

    func reading<T>(_ body: (Database) throws -> T) throws(BurrowError) -> T {
        try store.reading(body)
    }

    package func append(_ payload: AppPayload, to scope: LogScope) async throws(BurrowError) -> Dot {
        try await commit([Post(payload, to: scope)])[0]
    }

    package func commit(_ posts: [Post], alongside: @Sendable (Database) throws -> Void = { _ in }) async throws(BurrowError) -> [Dot] {
        var bases: [LogScope: Digest] = [:]
        for post in posts {
            let descriptor = try registry.message(post.payload.kind).get()
            guard post.payload.bytes.count <= descriptor.maximumBytes else { throw .tooLarge(limit: descriptor.maximumBytes) }
            if bases[post.scope] == nil, let basis = await membership.basis(of: post.scope) { bases[post.scope] = basis }
        }
        let bodies = try database { db in
            let bodies = try posts.map { post in try write(.message(post.payload), to: post.scope, basis: bases[post.scope], db) }
            try alongside(db)
            return bodies
        }
        var spread: Set<LogScope> = []
        for post in posts where spread.insert(post.scope).inserted { await wrote(post.scope) }
        return bodies.map(\.dot)
    }

    package func project(into projection: any LogProjection) {
        projections.append(projection)
    }

    package func messages() -> AsyncStream<LoggedMessage> {
        let (stream, continuation) = AsyncStream<LoggedMessage>.makeStream()
        let id = UUID()
        messageWatchers[id] = continuation
        continuation.onTermination = { _ in Task { await self.unwatchMessages(id) } }
        return stream
    }

    private func unwatchMessages(_ id: UUID) {
        messageWatchers[id] = nil
    }

    package func membershipChanges() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        membershipWatchers[id] = continuation
        continuation.onTermination = { _ in Task { await self.unwatchMembership(id) } }
        return stream
    }

    private func unwatchMembership(_ id: UUID) {
        membershipWatchers[id] = nil
    }

    @discardableResult
    func write(_ content: EntryContent, to scope: LogScope, basis: Digest?, _ db: Database) throws -> EntryBody {
        let position = try db.log(scope, me.peer.device)
        let body = EntryBody(scope: scope, author: me.peer.device, sequence: position.contiguous + 1, previous: position.head, basis: basis, time: clock.now(), content: content)
        let signed = try SignedEntry(body, signedBy: me.signer)
        _ = try db.joined(scope, at: body.time)
        try db.storeEntry(signed, body, applied: true)
        try effects(of: body, author: me.peer.person, writer: nil, db)
        try db.setPosition(body.sequence, head: signed.digest, scope, me.peer.device)
        return body
    }

    func receive(_ signed: SignedEntry, devices: [ScopeDevice]) throws(BurrowError) -> LogScope? {
        guard let body = signed.decoded(),
              let author = devices.first(where: { $0.peer.device == body.author }),
              author.lastSequence.map({ body.sequence <= max($0, author.end?.sequence ?? 0) }) ?? true,
              body.sequence > 0, body.sequence < UInt64(Int64.max),
              signed.isSigned(by: author.verifyingKey)
        else { return nil }
        try? clock.witness(body.time)
        let writer = RecordWriter(author, among: devices)
        return try database { db in
            let position = try db.log(body.scope, body.author)
            guard !position.forked else { return nil }
            let anchor = author.anchor.flatMap { body.sequence > position.contiguous && body.sequence <= $0.point.sequence ? $0 : nil }
            if let stored = try db.storedEntry(body.scope, body.author, body.sequence) {
                guard stored.signed.digest != signed.digest else { return nil }
                guard let anchor else {
                    try markForked(body.scope, body.author, db)
                    return nil
                }
                if body.sequence == anchor.point.sequence, stored.signed.digest == anchor.point.head { return nil }
                if case .proven = try db.proof(of: anchor, above: position, in: body.scope) { return nil }
                try db.dropEntry(body.scope, body.author, body.sequence)
            }
            guard body.sequence > position.contiguous else { return nil }
            if let anchor {
                guard anchor.point.head != nil else { return nil }
            } else {
                try db.record(body, above: position)
            }
            try db.storeEntry(signed, body, applied: false)
            if try advance(body.scope, author: author, writer: writer, db) {
                pendingAdvances.insert(LogKey(scope: body.scope, author: body.author))
            }
            return body.scope
        }
    }

    package func receive(_ entries: [SignedEntry], in scopes: Set<LogScope>? = nil) async -> Set<LogScope> {
        var touched = Set<LogScope>()
        var devices: [LogScope: [ScopeDevice]] = [:]
        for signed in entries {
            guard let scope = signed.decoded()?.scope, scopes?.contains(scope) ?? true else { continue }
            if devices[scope] == nil { devices[scope] = await membership.devices(in: scope) }
            if let scope = try? receive(signed, devices: devices[scope] ?? []) { touched.insert(scope) }
        }
        await drainAdvances()
        return touched
    }

    func drainAdvances() async {
        publishRecordChanges()
        while let key = pendingAdvances.first {
            let devices = await membership.devices(in: key.scope)
            guard let author = devices.first(where: { $0.peer.device == key.author }) else {
                pendingAdvances.remove(key)
                continue
            }
            let writer = RecordWriter(author, among: devices)
            let more = (try? database { db in try advance(key.scope, author: author, writer: writer, db) }) ?? false
            if !more { pendingAdvances.remove(key) }
            publishRecordChanges()
            await Task.yield()
        }
    }

    private func advance(_ scope: LogScope, author: ScopeDevice, writer: RecordWriter, _ db: Database) throws -> Bool {
        let start = try db.log(scope, author.peer.device)
        var contiguous = start.contiguous
        var head = start.head
        let last = try reachable(of: author, above: start, in: scope, db)
        let pruned = try db.pruned(scope, author.peer.device)
        var applied = 0
        while contiguous < last {
            guard applied < Self.advanceChunk else {
                try db.setPosition(contiguous, head: head, scope, author.peer.device)
                return true
            }
            let next = contiguous + 1
            if let range = pruned.first(where: { $0.range.contains(next) })?.range {
                contiguous = range.upperBound
                head = nil
                continue
            }
            guard let stored = try db.storedEntry(scope, author.peer.device, next), let body = stored.signed.decoded() else { break }
            if let head, body.previous != head {
                try markForked(scope, author.peer.device, db)
                return false
            }
            if projections.contains(where: { $0.awaitsBasis(of: body) }) { break }
            try effects(of: body, author: author.peer.person, writer: writer, db)
            try db.markApplied(scope, author.peer.device, next)
            contiguous = next
            head = stored.signed.digest
            applied += 1
        }
        try db.setPosition(contiguous, head: head, scope, author.peer.device)
        return false
    }

    private func reachable(of author: ScopeDevice, above position: LogPosition, in scope: LogScope, _ db: Database) throws -> UInt64 {
        let open = author.lastSequence ?? .max
        guard let anchor = author.anchor, anchor.point.sequence > position.contiguous else { return open }
        let key = LogKey(scope: scope, author: author.peer.device)
        let proven = max(open, anchor.point.sequence)
        guard provenAnchors[key] != anchor else { return proven }
        switch try db.proof(of: anchor, above: position, in: scope) {
        case .missing: return author.lastSequence ?? position.contiguous
        case .refuted: return open
        case .proven(let first, let notes):
            for note in notes { try db.record(note, above: position) }
            if first > position.contiguous + 1 { try db.recordPruned(position.contiguous + 1...first - 1, unseen: true, scope, author.peer.device) }
            provenAnchors[key] = anchor
            return proven
        }
    }

    private func effects(of body: EntryBody, author: PersonID, writer: RecordWriter?, _ db: Database) throws {
        switch body.content {
        case .record(let kind, let rule, let change, let origin):
            if let origin {
                guard body.scope != .own(author), rule == .perDevice ? origin.dot.device == body.author : writer?.mayName(origin.dot) ?? true else { return }
            }
            try apply(change, to: RecordSlot(kind: kind, rule: rule, scope: body.scope, person: author), at: Placement(dot: origin?.dot ?? body.dot, time: origin?.time ?? body.time, isCopy: origin != nil), writer: writer, db)
        case .copy(let signed):
            guard body.scope != .own(author), let original = signed.decoded(), original.scope == .own(author),
                  case .record(let kind, .perDevice, let change, nil) = original.content, writer?.signed(signed, by: original.author) ?? true
            else { return }
            try apply(change, to: RecordSlot(kind: kind, rule: .perDevice, scope: body.scope, person: author), at: Placement(dot: original.dot, time: original.time, isCopy: true), writer: writer, db)
        case .message:
            try deliver(body, by: author, db)
        case .pruned:
            for (range, _) in PruneNote(body)?.ranges ?? [] where body.author == me.peer.device {
                try db.recordPruned(range, unseen: false, body.scope, body.author)
            }
        case .senderKey:
            break
        }
    }

    private func apply(_ change: RecordChange, to slot: RecordSlot, at placement: Placement, writer: RecordWriter?, _ db: Database) throws {
        guard change.fits(slot.rule) else { return }
        try Records.apply(change, at: placement, in: slot, by: writer, db)
        if slot.person == me.peer.person, slot.scope == .own(me.peer.person) { changedKinds.insert(slot.kind) }
        if slot.person != me.peer.person { changedPeople[slot.kind, default: []].insert(slot.person) }
    }

    func deliver(_ body: EntryBody, by author: PersonID, _ db: Database) throws {
        guard let message = message(body, by: author, since: try db.joined(.own(me.peer.person), at: clock.now())) else { return }
        for projection in projections { try projection.apply(message, db) }
        pendingMessages.append(message)
    }

    var changedKinds: Set<KindName> = []
    var changedPeople: [KindName: Set<PersonID>] = [:]
    private var pendingMessages: [LoggedMessage] = []
    private var hasForked = false

    func markForked(_ scope: LogScope, _ author: DeviceID, _ db: Database) throws {
        try db.markForked(scope, author)
        hasForked = true
    }

    func publishRecordChanges() {
        let kinds = changedKinds
        changedKinds = []
        for kind in kinds {
            if let watchers = recordWatchers[kind], !watchers.isEmpty, let state = try? stateOfRegistered(kind) {
                for watcher in watchers.values { watcher.yield(state) }
            }
            hub.publish(.recordsChanged(kind))
        }
        let people = changedPeople
        changedPeople = [:]
        for (kind, persons) in people {
            for watcher in peopleWatchers[kind]?.values.map({ $0 }) ?? [] {
                for person in persons { watcher.yield(person) }
            }
        }
    }

    package nonisolated func changes(ofOthers kind: KindName) -> AsyncStream<PersonID> {
        let (stream, continuation) = AsyncStream<PersonID>.makeStream()
        let id = UUID()
        Task { await self.watchPeople(kind, continuation, id: id) }
        continuation.onTermination = { _ in Task { await self.unwatchPeople(kind, id) } }
        return stream
    }

    func watchPeople(_ kind: KindName, _ continuation: AsyncStream<PersonID>.Continuation, id: UUID) {
        peopleWatchers[kind, default: [:]][id] = continuation
    }

    func unwatchPeople(_ kind: KindName, _ id: UUID) {
        peopleWatchers[kind]?[id] = nil
    }

    func ownSlot(_ kind: KindName, _ rule: MergeRule) -> RecordSlot {
        RecordSlot(kind: kind, rule: rule, scope: .own(me.peer.person), person: me.peer.person)
    }

    func watchRecords(_ kind: KindName, _ continuation: AsyncStream<RecordState>.Continuation, id: UUID) {
        recordWatchers[kind, default: [:]][id] = continuation
        if let state = try? stateOfRegistered(kind) { continuation.yield(state) }
    }

    func unwatchRecords(_ kind: KindName, _ id: UUID) {
        recordWatchers[kind]?[id] = nil
    }

    func stateOfRegistered(_ kind: KindName) throws(BurrowError) -> RecordState {
        let (rule, _) = try registry.record(kind).get()
        return try reading { db in try Records.state(of: ownSlot(kind, rule), db) }
    }
}
