import BurrowCore
import Foundation
import Synchronization

final class RoomVoice: Sendable {
    private struct Guest {
        let device: PeerDevice
        let line: MediaLine
        var isMuted: Bool
        var pace = VoicePace()
    }

    private struct State {
        var isAllowed: Bool
        var isClosed = false
        var guests: [UInt16: Guest] = [:]
        var silenced: Set<PersonID> = []
        var host: HostVoice?
        var isHostMuted = false
        var loudest = LoudestVoices()
    }

    private let me: PeerDevice
    private let blocks: @Sendable (PeerDevice) -> Bool
    private let shares = RoomShares()
    private let state: Mutex<State>

    init(me: PeerDevice, isAllowed: Bool, blocks: @escaping @Sendable (PeerDevice) -> Bool) {
        self.me = me
        self.blocks = blocks
        state = Mutex(State(isAllowed: isAllowed))
    }

    func join() throws(BurrowError) -> HostVoice {
        let voice = HostVoice(self, desk: ShareDesk(blocks: blocks))
        let replaced = try state.withLock { state throws(BurrowError) in
            guard state.isAllowed, !state.isClosed else { throw .notAllowed }
            state.isHostMuted = false
            defer { state.host = voice }
            return state.host
        }
        replaced?.finish()
        state.withLock { show($0) }
        return voice
    }

    func serve(_ line: MediaLine, slot: UInt16, isMuted: Bool, seated: @Sendable () -> [UInt16: PeerDevice]) async {
        let channel = line.channel
        let taken = state.withLock { state -> (isIn: Bool, replaced: MediaLine?) in
            guard state.isAllowed, !state.isClosed else { return (false, nil) }
            let replaced = state.guests.updateValue(Guest(device: channel.peer, line: line, isMuted: isMuted), forKey: slot)
            show(state)
            return (true, replaced?.line)
        }
        guard taken.isIn else { return line.finish(with: .refused) }
        taken.replaced?.finish()
        keep(seated())
        let hearing = line.hear { [weak self] in
            self?.hear($0, from: slot, on: line)
        } pictures: { [weak self] in
            if self?.isSeated(line, slot) == true { self?.shares.take(picture: $0, from: slot) }
        }
        do {
            for try await bytes in channel.messages {
                switch try? Wire.decode(MediaFrame.self, from: bytes, limit: MediaFrame.noteBytes) {
                case .muted(let isMuted): change(slot, on: line) { $0.isMuted = isMuted }
                case .share(let target, let note): if isSeated(line, slot) { shares.take(note, for: target, from: slot) }
                default: break
                }
            }
        } catch {}
        for task in hearing { task.cancel() }
        line.finish()
        state.withLock { state in
            guard state.guests[slot]?.line === line else { return }
            state.guests[slot] = nil
            state.loudest.remove(slot)
            show(state)
        }
    }

    func keep(_ seats: [UInt16: PeerDevice]) {
        end { slot, guest in seats[slot] != guest.device }
    }

    func setAllowed(_ isAllowed: Bool) {
        state.withLock { $0.isAllowed = isAllowed }
        if !isAllowed { endAll() }
    }

    func close() {
        state.withLock { $0.isClosed = true }
        endAll()
    }

    func silence(_ person: PersonID, _ isSilenced: Bool) {
        state.withLock { state in
            if isSilenced { state.silenced.insert(person) } else { state.silenced.remove(person) }
            show(state)
        }
    }

    fileprivate func speak(_ frame: VoiceFrame, as voice: HostVoice) {
        guard frame.bytes.count <= VoiceFrame.payloadLimit else { return }
        let lines = state.withLock { state -> [MediaLine] in
            guard state.host === voice, !state.isHostMuted, state.loudest.passes(RoomFrame.host, loudness: frame.loudness, at: .now) else { return [] }
            return state.guests.values.map(\.line)
        }
        let datagram = frame.datagram(from: RoomFrame.host)
        for line in lines { try? line.channel.sendDatagram(datagram) }
    }

    fileprivate func setMuted(_ isMuted: Bool, as voice: HostVoice) {
        state.withLock { state in
            guard state.host === voice else { return }
            state.isHostMuted = isMuted
            show(state)
        }
    }

    fileprivate func leave(_ voice: HostVoice) {
        voice.finish()
        state.withLock { state in
            guard state.host === voice else { return }
            state.host = nil
            state.loudest.remove(RoomFrame.host)
            show(state)
        }
    }

    private func hear(_ datagram: Data, from slot: UInt16, on line: MediaLine) {
        if Track(of: datagram) != .voice, isSeated(line, slot) { shares.take(datagram: datagram, from: slot) }
        guard let (_, frame) = VoiceFrame.split(datagram) else { return }
        let heard = state.withLock { state -> (from: PeerDevice, host: HostVoice?, lines: [MediaLine])? in
            guard var guest = state.guests[slot], guest.line === line, !guest.isMuted, !state.silenced.contains(guest.device.person) else { return nil }
            let passes = guest.pace.allows(at: .now) && state.loudest.passes(slot, loudness: frame.loudness, at: .now)
            state.guests[slot] = guest
            return passes ? (guest.device, state.host, state.guests.filter { $0.key != slot }.map(\.value.line)) : nil
        }
        guard let heard else { return }
        let forwarded = frame.datagram(from: slot)
        for other in heard.lines { try? other.channel.sendDatagram(forwarded) }
        if let host = heard.host, !blocks(heard.from) { host.inbox.deliver(VoicePacket(from: heard.from, frame: frame)) }
    }

    private func isSeated(_ line: MediaLine, _ slot: UInt16) -> Bool {
        state.withLock { $0.guests[slot]?.line === line }
    }

    private func change(_ slot: UInt16, on line: MediaLine, _ body: (inout Guest) -> Void) {
        state.withLock { state in
            guard var guest = state.guests[slot], guest.line === line else { return }
            body(&guest)
            state.guests[slot] = guest
            show(state)
        }
    }

    private func endAll() {
        end { _, _ in true }
        let host = state.withLock { state in
            defer { state.host = nil }
            return state.host
        }
        host?.finish()
        state.withLock { show($0) }
    }

    private func end(_ ends: (UInt16, Guest) -> Bool) {
        let ending = state.withLock { state in
            let ending = state.guests.filter { ends($0.key, $0.value) }
            for slot in ending.keys { shares.take(.ended, for: RoomFrame.host, from: slot) }
            for slot in ending.keys {
                state.guests[slot] = nil
                state.loudest.remove(slot)
            }
            if !ending.isEmpty { show(state) }
            return ending.values.map(\.line)
        }
        for line in ending { line.finish(with: .refused) }
    }

    private func show(_ state: borrowing State) {
        var seats = state.guests.sorted { $0.key < $1.key }.map { slot, guest in
            (guest.device, MediaSeat(slot: slot, muted: guest.isMuted, silenced: state.silenced.contains(guest.device.person)))
        }
        if state.host != nil { seats.insert((me, MediaSeat(slot: RoomFrame.host, muted: state.isHostMuted, silenced: false)), at: 0) }
        for guest in state.guests.values { guest.line.post(.people(seats.map(\.1))) }
        state.host?.inbox.people.show(seats.map { VoicePerson(peer: $0, isMuted: $1.muted, isSilenced: $1.silenced) })
        shares.update(state.guests.mapValues { RoomShares.Guest(device: $0.device, line: $0.line) }, host: state.host?.desk)
    }
}

final class HostVoice: VoiceLine {
    let inbox = VoiceInbox()
    let desk: ShareDesk
    private let room: RoomVoice

    init(_ room: RoomVoice, desk: ShareDesk) {
        self.room = room
        self.desk = desk
    }

    func finish() {
        inbox.finish()
        desk.finish()
    }

    var people: AsyncStream<[VoicePerson]> { inbox.people.updates }
    var packets: AsyncStream<VoicePacket> { inbox.packets }
    var shares: AsyncStream<[GameShare]> { desk.shares }

    func send(_ frame: VoiceFrame) {
        room.speak(frame, as: self)
    }

    func setMuted(_ muted: Bool) {
        room.setMuted(muted, as: self)
    }

    func share(_ details: Data) throws(BurrowError) -> any ShareLine {
        try desk.share(details)
    }

    func watch(_ sharer: PeerDevice) -> any WatchedShare {
        desk.watch(sharer)
    }

    func leave() async {
        room.leave(self)
    }
}
