import BurrowCore
import Foundation
import Synchronization

final class LoopbackChannel: Channel {
    let name: ChannelName
    let peer: PeerDevice
    let messages: AsyncThrowingStream<Data, any Error>
    let datagrams: AsyncStream<Data>
    let paths: AsyncStream<[NetworkPath]>
    private let messageInbox: AsyncThrowingStream<Data, any Error>.Continuation
    private let datagramInbox: AsyncStream<Data>.Continuation
    private let pathUpdates: AsyncStream<[NetworkPath]>.Continuation
    private let closed = Mutex(false)

    init(name: ChannelName, peer: PeerDevice, relayOnly: Bool = false) {
        self.name = name
        self.peer = peer
        (messages, messageInbox) = AsyncThrowingStream.makeStream()
        (datagrams, datagramInbox) = AsyncStream.makeStream()
        (paths, pathUpdates) = AsyncStream.makeStream()
        let relay = NetworkPath(route: .relay("relay.example.net"), latency: .milliseconds(80), isSelected: relayOnly)
        pathUpdates.yield(relayOnly ? [relay] : [NetworkPath(route: .direct, latency: .milliseconds(12), isSelected: true), relay])
    }

    func send(_ message: Data) async throws(ChannelError) {
        guard !closed.withLock({ $0 }) else { throw .closed }
        messageInbox.yield(message)
    }

    func sendDatagram(_ datagram: Data) throws(ChannelError) {
        guard !closed.withLock({ $0 }) else { throw .closed }
        datagramInbox.yield(datagram)
    }

    func close() async {
        closed.withLock { $0 = true }
        messageInbox.finish()
        datagramInbox.finish()
        pathUpdates.finish()
    }
}

final class RoomOutlet: Sendable {
    let messages: AsyncStream<RoomPacket>
    let datagrams: AsyncStream<RoomPacket>
    let endings: AsyncStream<RoomEnd>
    private let messageInbox: AsyncStream<RoomPacket>.Continuation
    private let datagramInbox: AsyncStream<RoomPacket>.Continuation
    private let ending: AsyncStream<RoomEnd>.Continuation
    private let blocked = Mutex<Set<PeerDevice>>([])

    init() {
        (messages, messageInbox) = AsyncStream.makeStream()
        (datagrams, datagramInbox) = AsyncStream.makeStream()
        (endings, ending) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(1))
    }

    func deliver(_ packet: RoomPacket, datagram: Bool) {
        guard !blocked.withLock({ $0.contains(packet.from) }) else { return }
        if datagram { datagramInbox.yield(packet) } else { messageInbox.yield(packet) }
    }

    func block(_ member: PeerDevice) {
        _ = blocked.withLock { $0.insert(member) }
    }

    func end(_ reason: RoomEnd) {
        ending.yield(reason)
        ending.finish()
        messageInbox.finish()
        datagramInbox.finish()
    }
}

final class FakeRoom: FriendRoom, PublicRoomHost {
    private struct State {
        var ticket: RoomTicket
        var access: RoomAccess
        var guestLimit: Int?
        var guests: [PeerDevice] = []
        var outlets: [PeerDevice: RoomOutlet] = [:]
        var removed: Set<PeerDevice> = []
        var listing: PublicRoom?
        var watchers: [UUID: AsyncStream<[RoomMember]>.Continuation] = [:]
    }

    let id: RoomID
    let host: PeerDevice
    let requests: AsyncStream<JoinRequest>
    let voice: FakeVoice
    private let outlet = RoomOutlet()
    private let requestInbox: AsyncStream<JoinRequest>.Continuation
    private let state: Mutex<State>
    private weak let owner: FakeBurrow?

    init(id: RoomID, host: PeerDevice, owner: FakeBurrow, access: RoomAccess, guestLimit: Int?, listing: PublicRoom?) throws(BurrowError) {
        if let guestLimit, guestLimit < 1 { throw .invalid }
        self.id = id
        self.host = host
        self.owner = owner
        voice = FakeVoice(isAllowed: listing == nil)
        state = Mutex(State(ticket: listing?.ticket ?? RoomTicket(bytes: Randomness.bytes(48)), access: access, guestLimit: guestLimit, listing: listing))
        (requests, requestInbox) = AsyncStream.makeStream()
    }

    var ticket: RoomTicket { state.withLock { $0.ticket } }
    var access: RoomAccess { state.withLock { $0.access } }
    var isPublic: Bool { state.withLock { $0.listing != nil } }
    var messages: AsyncStream<RoomPacket> { outlet.messages }
    var datagrams: AsyncStream<RoomPacket> { outlet.datagrams }

    var members: AsyncStream<[RoomMember]> {
        let (stream, continuation) = AsyncStream<[RoomMember]>.makeStream()
        let id = UUID()
        let current = state.withLock { state in
            state.watchers[id] = continuation
            return roster(state)
        }
        continuation.yield(current)
        continuation.onTermination = { [weak self] _ in self?.state.withLock { _ = $0.watchers.removeValue(forKey: id) } }
        return stream
    }

    func knock(_ guest: PeerDevice) async throws(BurrowError) -> RoomOutlet? {
        if isPublic {
            guard !state.withLock({ $0.removed.contains(guest) }) else { throw .notAllowed }
            requestInbox.yield(JoinRequest(guest: guest))
            return nil
        }
        return try await enter(guest)
    }

    @discardableResult
    func enter(_ guest: PeerDevice) async throws(BurrowError) -> RoomOutlet {
        let (outlet, current) = try state.withLock { state throws(BurrowError) -> (RoomOutlet, [PeerDevice]) in
            guard !state.removed.contains(guest) else { throw .notAllowed }
            if let outlet = state.outlets[guest] { return (outlet, state.guests) }
            if let limit = state.guestLimit, state.guests.count >= limit { throw .full }
            let outlet = RoomOutlet()
            state.guests.append(guest)
            state.outlets[guest] = outlet
            return (outlet, state.guests)
        }
        await announce(current)
        return outlet
    }

    func depart(_ guest: PeerDevice, as reason: RoomEnd = .left) async {
        let (outlet, current) = state.withLock { state in
            state.guests.removeAll { $0 == guest }
            return (state.outlets.removeValue(forKey: guest), state.guests)
        }
        voice.end(guest)
        outlet?.end(reason)
        await announce(current)
    }

    func deliver(_ bytes: Data, from sender: PeerDevice, to recipient: RoomRecipient, datagram: Bool) throws(ChannelError) {
        let outlets = try state.withLock { state throws(ChannelError) -> [RoomOutlet] in
            guard sender == host || state.outlets[sender] != nil else { throw .closed }
            let guests = state.outlets.filter { $0.key != sender && (recipient == .everyone || recipient == .member($0.key)) }.map(\.value)
            let toHost = sender != host && (recipient == .everyone || recipient == .member(host))
            return guests + (toHost ? [outlet] : [])
        }
        for target in outlets { target.deliver(RoomPacket(from: sender, bytes: bytes), datagram: datagram) }
    }

    private func roster(_ state: State) -> [RoomMember] {
        let relayed = state.listing != nil
        let path = NetworkPath(route: relayed ? .relay("relay.example.net") : .direct, latency: .milliseconds(relayed ? 80 : 12), isSelected: true)
        return [RoomMember(peer: host, isHost: true)] + state.guests.map { RoomMember(peer: $0, isHost: false, path: path) }
    }

    func send(_ message: Data, to recipient: RoomRecipient) async throws(ChannelError) {
        try deliver(message, from: host, to: recipient, datagram: false)
    }

    func sendDatagram(_ datagram: Data, to recipient: RoomRecipient) throws(ChannelError) {
        try deliver(datagram, from: host, to: recipient, datagram: true)
    }

    func setGuestLimit(_ limit: Int?) async throws(BurrowError) {
        if let limit, limit < 1 { throw .invalid }
        state.withLock { $0.guestLimit = limit }
        await republish()
    }

    func setAccess(_ access: RoomAccess) async throws(BurrowError) {
        guard !isPublic else { throw .notAllowed }
        state.withLock { $0.access = access }
    }

    func renewTicket() async throws(BurrowError) -> RoomTicket {
        guard !isPublic else { throw .notAllowed }
        let (old, new) = state.withLock { state in
            let old = state.ticket
            state.ticket = RoomTicket(bytes: Randomness.bytes(48))
            return (old, state.ticket)
        }
        await owner?.retire(old)
        return new
    }

    func approve(_ request: JoinRequest) async throws(BurrowError) {
        guard isPublic else { throw .notAllowed }
        try await enter(request.guest)
    }

    func deny(_ request: JoinRequest) async {}

    func update(details: Data) async throws(BurrowError) {
        guard details.count <= Limits.roomDetailsBytes else { throw .tooLarge(limit: Limits.roomDetailsBytes) }
        guard isPublic else { throw .notAllowed }
        state.withLock { $0.listing = $0.listing.map { PublicRoom(id: $0.id, topics: $0.topics, details: details, guests: $0.guests, guestLimit: $0.guestLimit, expires: $0.expires, ticket: $0.ticket) } }
        await republish()
    }

    func remove(_ guest: PeerDevice) async {
        state.withLock { _ = $0.removed.insert(guest) }
        await depart(guest, as: .removed)
    }

    func block(_ member: PeerDevice) async {
        outlet.block(member)
    }

    func joinVoice() async throws(BurrowError) -> any VoiceLine {
        try voice.join(as: host)
    }

    func setVoiceAllowed(_ allowed: Bool) async {
        voice.setAllowed(allowed)
    }

    func silence(_ guest: PeerDevice, _ silenced: Bool) async {
        voice.silence(guest.person, silenced)
    }

    func close() async {
        voice.setAllowed(false)
        let (listing, outlets, watchers) = state.withLock { state in
            defer { (state.guests, state.listing, state.outlets, state.watchers) = ([], nil, [:], [:]) }
            return (state.listing, Array(state.outlets.values), Array(state.watchers.values))
        }
        if let listing { await owner?.list(nil, removing: listing.id) }
        for outlet in outlets { outlet.end(.closed) }
        for watcher in watchers {
            watcher.yield([])
            watcher.finish()
        }
        outlet.end(.closed)
        requestInbox.finish()
    }

    private func announce(_ current: [PeerDevice]) async {
        let (members, watchers) = state.withLock { (roster($0), Array($0.watchers.values)) }
        for watcher in watchers { watcher.yield(members) }
        Task { @MainActor [owner, id] in owner?.hub.publish(.roomGuestsChanged(id, current)) }
        await republish()
    }

    private func republish() async {
        let listing = state.withLock { state -> PublicRoom? in
            state.listing = state.listing.map { PublicRoom(id: $0.id, topics: $0.topics, details: $0.details, guests: state.guests.count, guestLimit: state.guestLimit, expires: $0.expires, ticket: $0.ticket) }
            return state.listing
        }
        guard let listing else { return }
        await owner?.list(listing)
    }
}

struct FakeJoinedRoom: JoinedRoom {
    let id: RoomID
    let host: PeerDevice
    let guest: PeerDevice
    let room: FakeRoom?
    let outlet: RoomOutlet
    let voice: FakeVoice

    init(id: RoomID, host: PeerDevice, guest: PeerDevice, room: FakeRoom? = nil, outlet: RoomOutlet = RoomOutlet()) {
        self.id = id
        self.host = host
        self.guest = guest
        self.room = room
        self.outlet = outlet
        voice = room?.voice ?? FakeVoice(isAllowed: true)
    }

    func joinVoice() async throws(BurrowError) -> any VoiceLine {
        try voice.join(as: guest)
    }

    var messages: AsyncStream<RoomPacket> { outlet.messages }
    var datagrams: AsyncStream<RoomPacket> { outlet.datagrams }
    var members: AsyncStream<[RoomMember]> { room?.members ?? AsyncStream { $0.yield([RoomMember(peer: host, isHost: true)]) } }

    func send(_ message: Data, to recipient: RoomRecipient) async throws(ChannelError) {
        try room?.deliver(message, from: guest, to: recipient, datagram: false)
    }

    func sendDatagram(_ datagram: Data, to recipient: RoomRecipient) throws(ChannelError) {
        try room?.deliver(datagram, from: guest, to: recipient, datagram: true)
    }

    func block(_ member: PeerDevice) async {
        outlet.block(member)
    }

    func leave() async {
        if let room { await room.depart(guest) } else {
            voice.end(guest)
            outlet.end(.left)
        }
    }

    func ended() async -> RoomEnd {
        for await reason in outlet.endings { return reason }
        return .left
    }
}

final class FakeLinking: Linking {
    let steps: AsyncThrowingStream<LinkingStep, any Error>
    private let output: AsyncThrowingStream<LinkingStep, any Error>.Continuation
    private let answers: AsyncStream<Bool>.Continuation
    private let task: Mutex<Task<Void, Never>?> = Mutex(nil)

    init(showsCode code: LinkCode?, finish: @escaping @Sendable () async -> LinkingStep?) {
        (steps, output) = AsyncThrowingStream.makeStream()
        let (answerStream, answers) = AsyncStream<Bool>.makeStream()
        self.answers = answers
        let output = output
        task.withLock {
            $0 = Task {
                if let code { output.yield(.showCode(code)) }
                output.yield(.compare(words: Suite.one.comparisonWords(for: Randomness.bytes(32), count: 4)))
                var answers = answerStream.makeAsyncIterator()
                guard await answers.next() == true, let last = await finish() else {
                    return output.finish(throwing: BurrowError.notAllowed)
                }
                output.yield(last)
                output.finish()
            }
        }
    }

    func confirm(wordsMatch: Bool) async {
        answers.yield(wordsMatch)
    }

    func approve(with phrase: RecoveryPhrase) async throws(BurrowError) {
        answers.yield(true)
    }

    func cancel() async {
        task.withLock { $0?.cancel() }
        output.finish(throwing: CancellationError())
    }
}

final class FakeFetch: FileFetch {
    let file: FileRef
    let progress: AsyncStream<FileProgress>
    private let task: Mutex<Task<Void, Never>?> = Mutex(nil)
    private let paused = Mutex(false)
    private let relayOnly: Mutex<Bool>

    init(file: FileRef, relayOnly: Bool, reused: @escaping @Sendable () async -> UInt64, copy: @escaping @Sendable () async -> Bool) {
        self.file = file
        self.relayOnly = Mutex(relayOnly)
        let (progress, updates) = AsyncStream<FileProgress>.makeStream()
        self.progress = progress
        task.withLock {
            $0 = Task { [weak self] in
                if self?.isRelayOnly == true { updates.yield(FileProgress(total: file.size, reusedLocally: 0, downloaded: 0, state: .waitingForDirectPath)) }
                while self?.isRelayOnly == true { try? await Task.sleep(for: .milliseconds(100)) }
                let reused = await reused()
                let fetched = file.size - reused
                let steps: UInt64 = 4
                for step in 1...steps {
                    while self?.isPaused == true { try? await Task.sleep(for: .milliseconds(100)) }
                    try? await Task.sleep(for: .milliseconds(150))
                    updates.yield(FileProgress(total: file.size, reusedLocally: reused, downloaded: fetched * step / steps, heldFromStart: file.size * step / steps, state: .running(sources: 1)))
                }
                let copied = await copy()
                updates.yield(FileProgress(total: file.size, reusedLocally: copied ? reused : 0, downloaded: copied ? fetched : 0, state: copied ? .done : .failed(.notFound)))
                updates.finish()
            }
        }
    }

    private var isPaused: Bool { paused.withLock { $0 } }

    private var isRelayOnly: Bool { relayOnly.withLock { $0 } }

    func allowRelay() async { relayOnly.withLock { $0 = false } }

    func feed(from location: FileLocation) async {}

    func pause() async { paused.withLock { $0 = true } }

    func resume() async { paused.withLock { $0 = false } }

    func cancel() async { task.withLock { $0?.cancel() } }
}

struct FakeSetup: Setup {
    func create(_ profile: Profile, deviceName: String) async throws(BurrowError) -> NewIdentity {
        var scenario = FakeScenario.fresh(profile.name, deviceName: deviceName)
        scenario.profile = profile
        let fake = await FakeBurrow(scenario)
        return NewIdentity(burrow: await fake.burrow, recoveryPhrase: try await fake.replaceRootKey())
    }

    func link(deviceName: String) -> any Linking {
        FakeLinking(showsCode: LinkCode(bytes: Randomness.bytes(32), shortCode: "K7Q2-9F3M")) {
            .ready(await FakeBurrow().burrow)
        }
    }

    func recover(_ phrase: RecoveryPhrase, deviceName: String) async throws(BurrowError) -> Burrow {
        var scenario = FakeScenario.fresh("", deviceName: deviceName)
        scenario.me = phrase.person
        let fake = await FakeBurrow(scenario)
        await fake.keep(phrase)
        return await fake.burrow
    }
}
