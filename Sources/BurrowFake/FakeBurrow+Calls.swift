import BurrowCore
import Foundation
import Synchronization

final class FakeCalls: Sendable {
    let ringing = Newest<[RingingCall]>([])
    private let voices = Mutex<[Scope: FakeVoice]>([:])

    func voice(in scope: Scope) -> FakeVoice {
        voices.withLock { voices in
            if let voice = voices[scope] { return voice }
            let voice = FakeVoice(isAllowed: true)
            voices[scope] = voice
            return voice
        }
    }

    func leaveAll(_ peer: PeerDevice) {
        for voice in voices.withLock({ Array($0.values) }) { voice.end(peer) }
    }

    func ring(_ call: RingingCall) {
        ringing.show(ringing.value.filter { $0.scope != call.scope } + [call])
    }

    func quiet(_ scope: Scope) {
        ringing.show(ringing.value.filter { $0.scope != scope })
    }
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
        let isFirst = calls.voice(in: scope).people.value.isEmpty
        calls.leaveAll(peer)
        calls.quiet(scope)
        let line = try calls.voice(in: scope).join(as: peer)
        if isFirst { _ = try await send(Draft(try CallStart.content(at: Date.now.milliseconds)), to: scope) }
        return line
    }

    public func decline(_ scope: Scope) async throws(BurrowError) {
        calls.quiet(scope)
    }

    @discardableResult
    public func joinCall(as person: PersonID, in scope: Scope? = nil) throws(BurrowError) -> any VoiceLine {
        let scope = scope ?? .pair(person)
        let voice = calls.voice(in: scope)
        let isFirst = voice.people.value.isEmpty
        let line = try voice.join(as: PeerDevice(person: person, device: .random()))
        guard isFirst else { return line }
        let message = receive(try CallStart.content(at: Date.now.milliseconds), from: person, in: scope)
        if let start = CallStart(message.content), !directory.isMuted(scope) { calls.ring(RingingCall(scope: scope, from: person, until: start.ringsUntil)) }
        return line
    }
}
