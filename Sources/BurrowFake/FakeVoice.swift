import BurrowCore
import Foundation
import Synchronization

final class FakeVoice: Sendable {
    private struct State {
        var isAllowed: Bool
        var lines: [(line: FakeVoiceLine, isMuted: Bool)] = []
        var silenced: Set<PersonID> = []
    }

    let people = Newest<[VoicePerson]>([])
    let shares = FakeShares()
    private let state: Mutex<State>

    init(isAllowed: Bool) {
        state = Mutex(State(isAllowed: isAllowed))
    }

    func join(as peer: PeerDevice) throws(BurrowError) -> FakeVoiceLine {
        guard state.withLock({ $0.isAllowed }) else { throw .notAllowed }
        end(peer)
        let line = FakeVoiceLine(peer: peer, voice: self)
        change { $0.lines.append((line, false)) }
        return line
    }

    func setAllowed(_ isAllowed: Bool) {
        state.withLock { $0.isAllowed = isAllowed }
        if !isAllowed { end { _ in true } }
    }

    func silence(_ person: PersonID, _ isSilenced: Bool) {
        change { if isSilenced { $0.silenced.insert(person) } else { $0.silenced.remove(person) } }
    }

    func end(_ peer: PeerDevice) {
        end { $0.peer == peer }
    }

    func end(where ends: (FakeVoiceLine) -> Bool) {
        let ending = state.withLock { $0.lines.map(\.line).filter(ends) }
        change { state in state.lines.removeAll { line, _ in ending.contains { $0 === line } } }
        for line in ending {
            line.inbox.finish()
            shares.leave(line.peer)
        }
    }

    fileprivate func setMuted(_ isMuted: Bool, _ line: FakeVoiceLine) {
        change { state in
            guard let index = state.lines.firstIndex(where: { $0.line === line }) else { return }
            state.lines[index].isMuted = isMuted
        }
    }

    fileprivate func speak(_ frame: VoiceFrame, as line: FakeVoiceLine) {
        let others = state.withLock { state -> [FakeVoiceLine] in
            guard !state.silenced.contains(line.peer.person), state.lines.contains(where: { $0.line === line && !$0.isMuted }) else { return [] }
            return state.lines.map(\.line).filter { $0 !== line }
        }
        for other in others { other.inbox.deliver(VoicePacket(from: line.peer, frame: frame)) }
    }

    private func change(_ body: (inout State) -> Void) {
        state.withLock { state in
            body(&state)
            let people = state.lines.map { VoicePerson(peer: $0.line.peer, isMuted: $0.isMuted, isSilenced: state.silenced.contains($0.line.peer.person)) }
            self.people.show(people)
            for (line, _) in state.lines { line.inbox.people.show(people) }
        }
    }
}

final class FakeVoiceLine: VoiceLine {
    let peer: PeerDevice
    let inbox = VoiceInbox()
    private let voice: FakeVoice

    init(peer: PeerDevice, voice: FakeVoice) {
        self.peer = peer
        self.voice = voice
    }

    var people: AsyncStream<[VoicePerson]> { inbox.people.updates }
    var packets: AsyncStream<VoicePacket> { inbox.packets }
    var shares: AsyncStream<[GameShare]> { voice.shares.shares(for: peer) }

    func send(_ frame: VoiceFrame) {
        voice.speak(frame, as: self)
    }

    func setMuted(_ muted: Bool) {
        voice.setMuted(muted, self)
    }

    func share(_ details: Data) throws(BurrowError) -> any ShareLine {
        try voice.shares.share(details, as: peer)
    }

    func watch(_ sharer: PeerDevice) -> any WatchedShare {
        voice.shares.watch(sharer, as: peer)
    }

    func leave() async {
        voice.end { $0 === self }
    }
}
