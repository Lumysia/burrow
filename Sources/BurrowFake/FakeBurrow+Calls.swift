import BurrowCore
import Foundation
import Synchronization

final class FakeCalls: Sendable {
    let ringing = Newest<[RingingCall]>([])
    private let answered = Mutex<Set<Scope>>([])
    private let voices = Mutex<[Scope: FakeVoice]>([:])

    func voice(in scope: Scope) -> FakeVoice {
        voices.withLock { voices in
            if let voice = voices[scope] { return voice }
            let voice = FakeVoice(isAllowed: true)
            voices[scope] = voice
            return voice
        }
    }

    func checkRoom(for person: PersonID, in scope: Scope) throws(BurrowError) {
        let others = Set(voice(in: scope).people.value.map(\.peer.person)).subtracting([person])
        guard others.count < Limits.callPeople else { throw .full }
    }

    func leaveAll(_ peer: PeerDevice) {
        for voice in voices.withLock({ Array($0.values) }) { voice.end(peer) }
    }

    func ring(_ call: RingingCall) {
        answered.withLock { _ = $0.remove(call.scope) }
        ringing.show(ringing.value.filter { $0.scope != call.scope } + [call])
    }

    func quiet(_ scope: Scope) {
        ringing.show(ringing.value.filter { $0.scope != scope })
    }

    func answer(_ scope: Scope) {
        answered.withLock { _ = $0.insert(scope) }
        quiet(scope)
    }

    func isAnswered(_ scope: Scope) -> Bool { answered.withLock { $0.contains(scope) } }
}

extension FakeBurrow: Calls {
    public nonisolated var ringing: AsyncStream<[RingingCall]> { calls.ringing.updates }

    public nonisolated func people(in scope: Scope) -> AsyncStream<[VoicePerson]> {
        calls.voice(in: scope).people.updates
    }

    public func join(_ scope: Scope) async throws(BurrowError) -> any VoiceLine {
        switch scope {
        case .own: throw .invalid
        case .pair(let person): guard try self.person(person).relation == .friend else { throw .notAllowed }
        case .group(let group): guard try self.group(group).myRole != nil else { throw .notAllowed }
        }
        let peer = PeerDevice(person: me, device: thisDevice)
        try calls.checkRoom(for: me, in: scope)
        let isFirst = calls.voice(in: scope).people.value.isEmpty
        if isFirst { _ = try await send(Draft(try CallStart.content(at: Date.now.milliseconds)), to: scope) }
        calls.leaveAll(peer)
        calls.answer(scope)
        return try calls.voice(in: scope).join(as: peer)
    }

    public func decline(_ scope: Scope, until: Date?) async throws(BurrowError) {
        calls.answer(scope)
    }

    public func standing(of scope: Scope) async -> CallStanding {
        if calls.isAnswered(scope) { return .handled }
        if calls.ringing.value.contains(where: { $0.scope == scope }) { return .ringing }
        guard let message = messages[scope, default: []].last(where: { CallStart($0.content) != nil }), message.sender != me else { return .unknown }
        return directory.isMuted(scope) ? .muted : .missed
    }

    public func hangUp(as person: PersonID, in scope: Scope? = nil) {
        let scope = scope ?? .pair(person)
        let voice = calls.voice(in: scope)
        for peer in voice.people.value.map(\.peer) where peer.person == person { voice.end(peer) }
        if voice.people.value.isEmpty { calls.quiet(scope) }
    }

    @discardableResult
    public func joinCall(as person: PersonID, in scope: Scope? = nil) throws(BurrowError) -> any VoiceLine {
        let scope = scope ?? .pair(person)
        let voice = calls.voice(in: scope)
        try calls.checkRoom(for: person, in: scope)
        let isFirst = voice.people.value.isEmpty
        let line = try voice.join(as: PeerDevice(person: person, device: .random()))
        guard isFirst else { return line }
        let message = receive(try CallStart.content(at: Date.now.milliseconds), from: person, in: scope)
        if let start = CallStart(message.content), !directory.isMuted(scope) { calls.ring(RingingCall(scope: scope, from: person, until: start.ringsUntil)) }
        return line
    }
}
