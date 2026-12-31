import BurrowCore
import BurrowFriends
import BurrowPeople
import BurrowSync
import Foundation
import Synchronization

package final class CallBoard: Calls {
    static let answer: Duration = .seconds(2)

    private struct Caller {
        let line: MediaLine
        let joined: UInt64
        var isMuted: Bool
        var pace = VoicePace()
    }

    private struct Call {
        var callers: [PeerDevice: Caller] = [:]
        let people = Newest<[VoicePerson]>([])
    }

    private struct Mine {
        let voice: CallVoice
        let scope: Scope
        let joined: UInt64
        var isMuted = false
        var legs: [PeerDevice: CallLeg] = [:]
    }

    private struct State {
        var calls: [Scope: Call] = [:]
        var mine: Mine?
        var isClosed = false
        var tasks: [Task<Void, Never>] = []
        var entering: Task<Void, Never>?
    }

    private let me: PeerDevice
    private let membership: PeopleMembership
    private let conversations: any Conversations
    private let engine: SyncEngine
    private let ringer: Ringer
    private let timing: LiveTiming
    private let limit: Int
    private let now: @Sendable () -> UInt64
    private let dial: @Sendable (PeerDevice) async -> MediaLine?
    private let ring: @Sendable (PeerDevice) async -> Void
    private let state = Mutex(State())

    init(me: PeerDevice, membership: PeopleMembership, conversations: any Conversations, engine: SyncEngine, hub: EventHub, directory: FriendDirectory, timing: LiveTiming, limit: Int, now: @escaping @Sendable () -> UInt64, ring: @escaping @Sendable (PeerDevice) async -> Void, dial: @escaping @Sendable (PeerDevice) async -> MediaLine?) {
        self.me = me
        self.membership = membership
        self.conversations = conversations
        self.engine = engine
        self.timing = timing
        self.limit = limit
        self.now = now
        self.dial = dial
        self.ring = ring
        ringer = Ringer(me: me.person, conversations: conversations, engine: engine, hub: hub, directory: directory, now: now)
    }

    func start() async throws(BurrowError) {
        try await ringer.start { [weak self] in self?.isCalling($0) ?? false }
        let changes = await engine.membershipChanges()
        let watching = Task { [weak self] in
            for await _ in changes { await self?.keepMembers() }
        }
        state.withLock { $0.tasks = [watching] }
    }

    func close() async {
        let (voice, lines, tasks, watched) = state.withLock { state in
            state.isClosed = true
            defer { state.tasks = [] }
            return (state.mine?.voice, state.calls.values.flatMap { $0.callers.values.map(\.line) }, state.tasks, state.calls.values.map(\.people))
        }
        for task in tasks { task.cancel() }
        if let voice { end(voice) }
        for line in lines { line.finish() }
        for people in watched { people.finish(with: []) }
        await ringer.close()
    }

    package var ringing: AsyncStream<[RingingCall]> { ringer.calls.updates }

    package func people(in scope: Scope) -> AsyncStream<[VoicePerson]> {
        state.withLock { state in
            let call = state.calls[scope] ?? Call()
            state.calls[scope] = call
            if state.isClosed { call.people.finish(with: []) }
            return call.people
        }.updates
    }

    package func join(_ scope: Scope) async throws(BurrowError) -> any VoiceLine {
        let entering = state.withLock { state in
            let before = state.entering
            let entering = Task { () -> Result<CallVoice, BurrowError> in
                await before?.value
                do throws(BurrowError) { return .success(try await enter(scope)) } catch { return .failure(error) }
            }
            state.entering = Task { _ = await entering.value }
            return entering
        }
        return try await entering.value.get()
    }

    private func enter(_ scope: Scope) async throws(BurrowError) -> CallVoice {
        guard scope != .own else { throw .invalid }
        let logScope = LogScope(scope, me: me.person)
        guard await membership.scopes().contains(logScope) else { throw .notAllowed }
        let isFirst = try state.withLock { state throws(BurrowError) in try others(in: scope, state).isEmpty && state.mine?.scope != scope }
        if isFirst { _ = try await conversations.send(Draft(try CallStart.content(at: now())), to: scope) }
        let voice = CallVoice(self, desk: ShareDesk { [circle = membership.circle] in circle.refuses($0.person) })
        let replaced = try state.withLock { state throws(BurrowError) in
            let latest = try others(in: scope, state).values.map(\.joined).max() ?? 0
            if state.calls[scope] == nil { state.calls[scope] = Call() }
            let replaced = state.mine
            state.mine = Mine(voice: voice, scope: scope, joined: max(now(), latest == .max ? latest : latest + 1))
            if let replaced { show(replaced.scope, state) }
            show(scope, state)
            return replaced
        }
        if let replaced { finish(replaced) }
        await keepLegs()
        guard isFirst else {
            await ringer.settle(scope)
            return voice
        }
        Task { [weak self] in
            guard (try? await Task.sleep(for: Self.answer)) != nil else { return }
            await self?.ringSilent(for: voice)
        }
        return voice
    }

    private func others(in scope: Scope, _ state: borrowing State) throws(BurrowError) -> [PeerDevice: Caller] {
        guard !state.isClosed else { throw .notAllowed }
        let callers = state.calls[scope]?.callers ?? [:]
        guard Set(callers.keys.map(\.person)).subtracting([me.person]).count < limit else { throw .full }
        return callers
    }

    static func seated(_ joined: [PeerDevice: UInt64], limit: Int) -> Set<PersonID> {
        var seated: Set<PersonID> = []
        for peer in joined.sorted(by: { ($0.value, $0.key.device) < ($1.value, $1.key.device) }).map(\.key) where seated.count < limit { seated.insert(peer.person) }
        return seated
    }

    private func seated(in scope: Scope, _ state: borrowing State) -> Set<PersonID> {
        var joined = state.calls[scope]?.callers.mapValues(\.joined) ?? [:]
        if let mine = state.mine, mine.scope == scope { joined[me] = mine.joined }
        guard joined.count > limit else { return Set(joined.keys.map(\.person)) }
        return Self.seated(joined, limit: limit)
    }

    package func standing(of scope: Scope) async -> CallStanding {
        await ringer.standing(of: scope)
    }

    package func decline(_ scope: Scope, until: Date?) async throws(BurrowError) {
        try await ringer.decline(scope, until: until)
    }

    func linked(_ peer: PeerDevice) {
        state.withLock { $0.mine?.legs[peer] }?.retry()
    }

    func serve(_ line: MediaLine, scope logScope: LogScope, joined: UInt64, isMuted: Bool) async {
        let channel = line.channel
        let peer = channel.peer
        guard let scope = logScope.scope(for: me.person), scope != .own, await admits(peer, to: logScope) else { return line.finish(with: .refused) }
        let taken = state.withLock { state -> (isIn: Bool, replaced: MediaLine?, over: CallVoice?, reason: BurrowError?) in
            guard !state.isClosed else { return (false, nil, nil, nil) }
            if let mine = state.mine, mine.scope == scope { mine.voice.desk.forget(peer) }
            let replaced = state.calls[scope, default: Call()].callers.updateValue(Caller(line: line, joined: joined, isMuted: isMuted), forKey: peer)
            show(scope, state)
            guard let mine = state.mine, mine.scope == scope else { return (true, replaced?.line, nil, nil) }
            let hasMoved = peer.person == me.person && (mine.joined, me.device) < (joined, peer.device)
            let isFull = !seated(in: scope, state).contains(me.person)
            return (true, replaced?.line, hasMoved || isFull ? mine.voice : nil, hasMoved ? nil : .full)
        }
        guard taken.isIn else { return line.finish(with: .refused) }
        taken.replaced?.finish()
        line.post(.people([]))
        if let over = taken.over { end(over, because: taken.reason) }
        ringer.look(at: scope)
        await keepMembers()
        let hearing = line.hear { [weak self] in
            self?.hear($0, from: peer, on: line, in: scope)
        } pictures: { [weak self] in
            self?.desk(for: peer, on: line, in: scope)?.take(picture: $0, from: peer)
        }
        var hasHungUp = false
        do {
            for try await bytes in channel.messages {
                switch try? Wire.decode(MediaFrame.self, from: bytes, limit: MediaFrame.noteBytes) {
                case .muted(let isMuted):
                    state.withLock { state in
                        guard state.calls[scope]?.callers[peer]?.line === line else { return }
                        state.calls[scope]?.callers[peer]?.isMuted = isMuted
                        show(scope, state)
                    }
                case .share(_, let note): desk(for: peer, on: line, in: scope)?.take(note, from: peer)
                default: break
                }
            }
            hasHungUp = true
        } catch {}
        for task in hearing { task.cancel() }
        line.finish()
        drop(peer, line, from: scope)
        if hasHungUp, peer.person != me.person, let voice = aloneVoice(in: scope) { endIfStillAlone(voice, in: scope) }
    }

    private func aloneVoice(in scope: Scope) -> CallVoice? {
        state.withLock { state in
            guard let mine = state.mine, mine.scope == scope, state.calls[scope]?.callers.keys.contains(where: { $0.person != me.person }) != true else { return nil }
            return mine.voice
        }
    }

    private func endIfStillAlone(_ voice: CallVoice, in scope: Scope) {
        Task { [weak self] in
            guard (try? await Task.sleep(for: Self.answer)) != nil, let self, aloneVoice(in: scope) === voice else { return }
            await leave(voice)
        }
    }

    private func desk(for peer: PeerDevice, on line: MediaLine, in scope: Scope) -> ShareDesk? {
        state.withLock { state in
            guard let mine = state.mine, mine.scope == scope, state.calls[scope]?.callers[peer]?.line === line, seated(in: scope, state).contains(peer.person) else { return nil }
            return mine.voice.desk
        }
    }

    private func reroute() {
        state.withLock { state in
            if let mine = state.mine { show(mine.scope, state) }
        }
    }

    fileprivate func speak(_ frame: VoiceFrame, as voice: CallVoice) {
        guard frame.bytes.count <= VoiceFrame.payloadLimit else { return }
        let legs = state.withLock { state -> [CallLeg] in
            guard let mine = state.mine, mine.voice === voice, !mine.isMuted, let callers = state.calls[mine.scope]?.callers else { return [] }
            let seated = seated(in: mine.scope, state)
            return mine.legs.filter { callers[$0.key] != nil && seated.contains($0.key.person) }.map(\.value)
        }
        let datagram = frame.datagram(from: 0)
        for leg in legs { leg.send(datagram) }
    }

    fileprivate func setMuted(_ isMuted: Bool, as voice: CallVoice) {
        state.withLock { state in
            guard let mine = state.mine, mine.voice === voice else { return }
            state.mine?.isMuted = isMuted
            for leg in mine.legs.values { leg.setMuted(isMuted) }
            show(mine.scope, state)
        }
    }

    fileprivate func leave(_ voice: CallVoice) async {
        guard let scope = end(voice) else { return }
        await ringer.settle(scope)
    }

    private func ringSilent(for voice: CallVoice) async {
        let silent = state.withLock { state -> [PeerDevice] in
            guard let mine = state.mine, mine.voice === voice else { return [] }
            return mine.legs.filter { $0.key.person != me.person && !$0.value.isAnswered }.map(\.key)
        }
        await withTaskGroup(of: Void.self) { group in
            for device in silent { group.addTask { [ring] in await ring(device) } }
        }
    }

    private func isCalling(_ scope: Scope) -> Bool {
        state.withLock { state in
            guard state.mine?.scope != scope, let callers = state.calls[scope]?.callers, !callers.isEmpty else { return false }
            return !callers.keys.contains { $0.person == me.person }
        }
    }

    private func admits(_ peer: PeerDevice, to scope: LogScope) async -> Bool {
        guard await membership.scopes(sharedWith: peer.person).contains(scope) else { return false }
        return await members(of: scope).contains(peer)
    }

    private func members(of scope: LogScope) async -> Set<PeerDevice> {
        Set(await membership.devices(in: scope).filter(\.isActive).map(\.peer)).subtracting([me])
    }

    private func keepMembers() async {
        let scopes = state.withLock { state in state.calls.filter { !$0.value.callers.isEmpty }.map(\.key) }
        for scope in scopes {
            let logScope = LogScope(scope, me: me.person)
            for peer in state.withLock({ $0.calls[scope]?.callers.keys.map(\.self) ?? [] }) where await !admits(peer, to: logScope) {
                guard let line = state.withLock({ $0.calls[scope]?.callers[peer]?.line }) else { continue }
                line.finish(with: .refused)
                drop(peer, line, from: scope)
            }
        }
        await keepLegs()
    }

    private func keepLegs() async {
        guard let (voice, scope) = state.withLock({ state in state.mine.map { ($0.voice, $0.scope) } }) else { return }
        let logScope = LogScope(scope, me: me.person)
        guard await membership.scopes().contains(logScope) else {
            end(voice)
            return
        }
        let members = await members(of: logScope)
        let gone = state.withLock { state -> [CallLeg] in
            guard var mine = state.mine, mine.voice === voice else { return [] }
            let gone = mine.legs.filter { !members.contains($0.key) }
            for peer in gone.keys { mine.legs[peer] = nil }
            for peer in members where mine.legs[peer] == nil {
                mine.legs[peer] = CallLeg(place: .conversation(logScope, joined: mine.joined), isMuted: mine.isMuted, firstPause: timing.firstRetry, changed: { [weak self] in self?.reroute() }) { [dial] in await dial(peer) }
            }
            state.mine = mine
            return Array(gone.values)
        }
        for leg in gone { leg.end() }
    }

    private func drop(_ peer: PeerDevice, _ line: MediaLine, from scope: Scope) {
        let isGone = state.withLock { state in
            guard state.calls[scope]?.callers[peer]?.line === line else { return false }
            state.calls[scope]?.callers[peer] = nil
            show(scope, state)
            return true
        }
        if isGone { ringer.look(at: scope) }
    }

    @discardableResult
    private func end(_ voice: CallVoice, because reason: BurrowError? = nil) -> Scope? {
        let ended = state.withLock { state -> Mine? in
            guard let mine = state.mine, mine.voice === voice else { return nil }
            state.mine = nil
            show(mine.scope, state)
            return mine
        }
        guard let ended else { return nil }
        voice.reason.withLock { $0 = reason }
        finish(ended)
        return ended.scope
    }

    private func finish(_ mine: Mine) {
        mine.voice.desk.finish()
        for leg in mine.legs.values { leg.end() }
        mine.voice.inbox.finish()
    }

    private func hear(_ datagram: Data, from peer: PeerDevice, on line: MediaLine, in scope: Scope) {
        if Track(of: datagram) != .voice { desk(for: peer, on: line, in: scope)?.take(datagram: datagram, from: peer) }
        guard let (_, frame) = VoiceFrame.split(datagram), !membership.circle.refuses(peer.person) else { return }
        let voice = state.withLock { state -> CallVoice? in
            guard let mine = state.mine, mine.scope == scope, var caller = state.calls[scope]?.callers[peer], caller.line === line, !caller.isMuted, seated(in: scope, state).contains(peer.person) else { return nil }
            let passes = caller.pace.allows(at: .now)
            state.calls[scope]?.callers[peer] = caller
            return passes ? mine.voice : nil
        }
        voice?.inbox.deliver(VoicePacket(from: peer, frame: frame))
    }

    private func show(_ scope: Scope, _ state: borrowing State) {
        guard let call = state.calls[scope] else { return }
        var people = call.callers.map { (joined: $1.joined, person: VoicePerson(peer: $0, isMuted: $1.isMuted, isSilenced: false)) }
        if let mine = state.mine, mine.scope == scope { people.append((mine.joined, VoicePerson(peer: me, isMuted: mine.isMuted, isSilenced: false))) }
        let seated = seated(in: scope, state)
        let shown = people.filter { seated.contains($0.person.peer.person) }.sorted { ($0.joined, $0.person.peer.device) < ($1.joined, $1.person.peer.device) }.map(\.person)
        call.people.show(shown)
        guard let mine = state.mine, mine.scope == scope else { return }
        mine.voice.inbox.people.show(shown)
        let others = shown.map(\.peer).filter { $0 != me }
        let routes = others.compactMap { peer in mine.legs[peer]?.line.map { (peer, ShareRoute(line: $0, slot: 0)) } }
        mine.voice.desk.update(present: others, routes: Dictionary(uniqueKeysWithValues: routes))
    }
}

final class CallVoice: VoiceLine {
    let inbox = VoiceInbox()
    let desk: ShareDesk
    fileprivate let reason = Mutex<BurrowError?>(nil)
    private let board: CallBoard

    init(_ board: CallBoard, desk: ShareDesk) {
        self.board = board
        self.desk = desk
    }

    var people: AsyncStream<[VoicePerson]> { inbox.people.updates }
    var packets: AsyncStream<VoicePacket> { inbox.packets }
    var shares: AsyncStream<[GameShare]> { desk.shares }
    var endedBecause: BurrowError? { reason.withLock { $0 } }

    func send(_ frame: VoiceFrame) {
        board.speak(frame, as: self)
    }

    func setMuted(_ muted: Bool) {
        board.setMuted(muted, as: self)
    }

    func share(_ details: Data) throws(BurrowError) -> any ShareLine {
        try desk.share(details)
    }

    func watch(_ sharer: PeerDevice) -> any WatchedShare {
        desk.watch(sharer)
    }

    func leave() async {
        await board.leave(self)
    }
}
