import BurrowCore
import BurrowSync
import Foundation
import Observation

actor Ringer {
    static let settling: UInt64 = 5000

    nonisolated let calls = Newest<[RingingCall]>([])
    private nonisolated let looks: AsyncStream<Scope>
    private nonisolated let looking: AsyncStream<Scope>.Continuation
    private let me: PersonID
    private let conversations: any Conversations
    private let engine: SyncEngine
    private let hub: EventHub
    private let directory: FriendDirectory
    private let now: @Sendable () -> UInt64
    private var isCalling: @Sendable (Scope) -> Bool = { _ in false }
    private var tasks: [Task<Void, Never>] = []
    private var timers: [Scope: Task<Void, Never>] = [:]
    private var ends: [Scope: (start: MessageID, until: UInt64)] = [:]
    private var watching: Set<Scope> = []

    init(me: PersonID, conversations: any Conversations, engine: SyncEngine, hub: EventHub, directory: FriendDirectory, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.conversations = conversations
        self.engine = engine
        self.hub = hub
        self.directory = directory
        self.now = now
        (looks, looking) = AsyncStream.makeStream()
    }

    func start(isCalling: @escaping @Sendable (Scope) -> Bool) async throws(BurrowError) {
        self.isCalling = isCalling
        let events = hub.subscribe()
        let answers = engine.changes(of: LiveKinds.callsAnswered.name)
        tasks = [
            Task { [looking] in
                for await event in events {
                    if case .messageReceived(let message, _, _) = event, CallStart(message.content) != nil { looking.yield(message.id.scope) }
                }
            },
            Task { [looking, calls] in
                for await _ in answers {
                    for call in calls.value { looking.yield(call.scope) }
                }
            },
            Task { [weak self, looks] in
                for await scope in looks { await self?.update(scope) }
            },
        ]
    }

    func close() {
        for task in tasks + timers.values { task.cancel() }
        tasks = []
        timers = [:]
        looking.finish()
        calls.finish(with: [])
    }

    nonisolated func look(at scope: Scope) {
        looking.yield(scope)
    }

    func decline(_ scope: Scope, until: Date? = nil) async throws(BurrowError) {
        defer { look(at: scope) }
        let known = await latest(in: scope)?.until ?? 0
        let end = max(known, until.map { min($0.milliseconds, longest) } ?? 0)
        guard end > now() else { return }
        try await engine.apply(.raise(key: LogScope(scope, me: me).key, to: end + Self.settling), to: LiveKinds.callsAnswered.name)
    }

    func standing(of scope: Scope) async -> CallStanding {
        guard let start = await latest(in: scope) else { return .unknown }
        if await answered(scope) >= start.until { return .handled }
        if await isMuted(scope) { return .muted }
        return isCalling(scope) && start.until > now() ? .ringing : .missed
    }

    private var longest: UInt64 { now() + UInt64(CallStart.ringing / .milliseconds(1)) }

    func settle(_ scope: Scope) async {
        try? await decline(scope)
    }

    private func latest(in scope: Scope) async -> (from: PersonID, until: UInt64)? {
        guard let message = try? await conversations.messages(of: [CallStart.kind], in: scope, newest: 1).last, message.sender != me, let start = CallStart(message.content) else { return nil }
        if let known = ends[scope], known.start == message.id { return (message.sender, known.until) }
        let until = min(start.ringsUntil.milliseconds, longest)
        ends[scope] = (message.id, until)
        return (message.sender, until)
    }

    private func answered(_ scope: Scope) async -> UInt64 {
        guard case .maximum(let values) = try? await engine.state(of: LiveKinds.callsAnswered.name) else { return 0 }
        return values[LogScope(scope, me: me).key] ?? 0
    }

    private func update(_ scope: Scope) async {
        var ringing: RingingCall?
        if isCalling(scope), let start = await latest(in: scope), start.until > now(), start.until > (await answered(scope)), await !isMuted(scope) {
            ringing = RingingCall(scope: scope, from: start.from, until: Date(milliseconds: start.until))
        }
        timers.removeValue(forKey: scope)?.cancel()
        if let ringing {
            let left = ringing.until.milliseconds - min(now(), ringing.until.milliseconds)
            timers[scope] = Task { [looking] in
                guard (try? await Task.sleep(for: .milliseconds(left))) != nil else { return }
                looking.yield(scope)
            }
        }
        let others = calls.value.filter { $0.scope != scope }
        calls.show(others + (ringing.map { [$0] } ?? []))
    }

    private func isMuted(_ scope: Scope) async -> Bool {
        let directory = directory
        guard watching.insert(scope).inserted else { return await MainActor.run { directory.isMuted(scope) } }
        return await MainActor.run {
            withObservationTracking { directory.isMuted(scope) } onChange: { [weak self] in
                Task { await self?.directoryChanged(for: scope) }
            }
        }
    }

    private func directoryChanged(for scope: Scope) {
        watching.remove(scope)
        look(at: scope)
    }
}
