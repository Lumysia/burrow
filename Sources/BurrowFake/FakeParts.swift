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

final class FakeRoom: FriendRoom, PublicRoomHost {
    private struct State {
        var ticket: RoomTicket
        var access: RoomAccess
        var guestLimit: Int?
        var guests: [PeerDevice] = []
        var removed: Set<PeerDevice> = []
        var blocked: Set<PeerDevice> = []
        var listing: PublicRoom?
    }

    let id: RoomID
    let host: PeerDevice
    let arrivals: AsyncStream<RoomMember>
    let guests: AsyncStream<[PeerDevice]>
    let requests: AsyncStream<JoinRequest>
    private let arrivalInbox: AsyncStream<RoomMember>.Continuation
    private let guestUpdates: AsyncStream<[PeerDevice]>.Continuation
    private let requestInbox: AsyncStream<JoinRequest>.Continuation
    private let state: Mutex<State>
    private weak let owner: FakeBurrow?

    init(id: RoomID, host: PeerDevice, owner: FakeBurrow, access: RoomAccess, guestLimit: Int?, listing: PublicRoom?) throws(BurrowError) {
        if let guestLimit, guestLimit < 1 { throw .invalid }
        self.id = id
        self.host = host
        self.owner = owner
        state = Mutex(State(ticket: listing?.ticket ?? RoomTicket(bytes: Randomness.bytes(48)), access: access, guestLimit: guestLimit, listing: listing))
        (arrivals, arrivalInbox) = AsyncStream.makeStream()
        (guests, guestUpdates) = AsyncStream.makeStream()
        (requests, requestInbox) = AsyncStream.makeStream()
    }

    var ticket: RoomTicket { state.withLock { $0.ticket } }
    var access: RoomAccess { state.withLock { $0.access } }
    var isPublic: Bool { state.withLock { $0.listing != nil } }

    func knock(_ guest: PeerDevice) throws(BurrowError) {
        if isPublic {
            guard !state.withLock({ $0.removed.contains(guest) }) else { throw .notAllowed }
            requestInbox.yield(JoinRequest(guest: guest))
        } else {
            try enter(guest)
        }
    }

    func enter(_ guest: PeerDevice) throws(BurrowError) {
        let current = try state.withLock { state throws(BurrowError) -> [PeerDevice] in
            guard !state.removed.contains(guest) else { throw .notAllowed }
            if let limit = state.guestLimit, state.guests.count >= limit { throw .full }
            if !state.guests.contains(guest) { state.guests.append(guest) }
            return state.guests
        }
        arrivalInbox.yield(RoomMember(peer: guest, channel: LoopbackChannel(name: "room", peer: guest, relayOnly: isPublic)))
        announce(current)
    }

    func depart(_ guest: PeerDevice) {
        let current = state.withLock { state in
            state.guests.removeAll { $0 == guest }
            return state.guests
        }
        announce(current)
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
        try enter(request.guest)
    }

    func deny(_ request: JoinRequest) async {}

    func update(details: Data) async throws(BurrowError) {
        guard details.count <= Limits.roomDetailsBytes else { throw .tooLarge(limit: Limits.roomDetailsBytes) }
        guard isPublic else { throw .notAllowed }
        state.withLock { $0.listing = $0.listing.map { PublicRoom(id: $0.id, topics: $0.topics, details: details, guests: $0.guests, guestLimit: $0.guestLimit, expires: $0.expires, ticket: $0.ticket) } }
        await republish()
    }

    func remove(_ guest: PeerDevice) async {
        let current = state.withLock { state in
            state.guests.removeAll { $0 == guest }
            state.removed.insert(guest)
            return state.guests
        }
        announce(current)
        await republish()
    }

    func block(_ member: PeerDevice) async {
        state.withLock { _ = $0.blocked.insert(member) }
    }

    func close() async {
        let listing = state.withLock { state in
            defer { (state.guests, state.listing) = ([], nil) }
            return state.listing
        }
        if let listing { await owner?.list(nil, removing: listing.id) }
        guestUpdates.yield([])
        arrivalInbox.finish()
        requestInbox.finish()
        guestUpdates.finish()
    }

    private func announce(_ current: [PeerDevice]) {
        guestUpdates.yield(current)
        Task { @MainActor [owner, id] in owner?.hub.publish(.roomGuestsChanged(id, current)) }
        Task { await republish() }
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
    let channel: any Channel
    var room: FakeRoom? = nil
    var guest: PeerDevice? = nil
    var members: AsyncStream<[PeerDevice]> { AsyncStream { $0.yield([host]) } }

    func block(_ member: PeerDevice) async {}

    func leave() async {
        if let room, let guest { room.depart(guest) }
        await channel.close()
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

    init(file: FileRef, copy: @escaping @Sendable () async -> Bool) {
        self.file = file
        let (progress, updates) = AsyncStream<FileProgress>.makeStream()
        self.progress = progress
        task.withLock {
            $0 = Task { [weak self] in
                let steps: UInt64 = 4
                for step in 1...steps {
                    while self?.isPaused == true { try? await Task.sleep(for: .milliseconds(100)) }
                    try? await Task.sleep(for: .milliseconds(150))
                    updates.yield(FileProgress(total: file.size, reusedLocally: 0, downloaded: file.size * step / steps, state: .running(sources: 1)))
                }
                let copied = await copy()
                updates.yield(FileProgress(total: file.size, reusedLocally: 0, downloaded: copied ? file.size : 0, state: copied ? .done : .failed(.notFound)))
                updates.finish()
            }
        }
    }

    private var isPaused: Bool { paused.withLock { $0 } }

    func pause() async { paused.withLock { $0 = true } }

    func resume() async { paused.withLock { $0 = false } }

    func cancel() async { task.withLock { $0?.cancel() } }
}

struct FakeSetup: Setup {
    func create(_ profile: Profile, deviceName: String) async throws(BurrowError) -> NewIdentity {
        var scenario = FakeScenario.fresh(profile.name, deviceName: deviceName)
        scenario.profile = profile
        let burrow = await FakeBurrow(scenario).burrow
        return NewIdentity(burrow: burrow, recoveryPhrase: RecoveryPhrase(root: Randomness.bytes(RecoveryPhrase.rootByteCount)))
    }

    func link(deviceName: String) -> any Linking {
        FakeLinking(showsCode: LinkCode(bytes: Randomness.bytes(32), shortCode: "K7Q2-9F3M")) {
            .ready(await FakeBurrow().burrow)
        }
    }

    func recover(_ phrase: RecoveryPhrase, deviceName: String) async throws(BurrowError) -> Burrow {
        await FakeBurrow().burrow
    }
}
