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

    init(name: ChannelName, peer: PeerDevice) {
        self.name = name
        self.peer = peer
        (messages, messageInbox) = AsyncThrowingStream.makeStream()
        (datagrams, datagramInbox) = AsyncStream.makeStream()
        (paths, pathUpdates) = AsyncStream.makeStream()
        pathUpdates.yield([NetworkPath(route: .direct, latency: .milliseconds(12), isSelected: true), NetworkPath(route: .relay("relay.example.net"), latency: .milliseconds(80), isSelected: false)])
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

final class FakeRoom: HostedRoom {
    let id = RoomID.random()
    let ticket = RoomTicket(bytes: Randomness.bytes(48))
    let host: PeerDevice
    let requests: AsyncStream<JoinRequest>
    let guests: AsyncStream<[PeerDevice]>
    private let requestInbox: AsyncStream<JoinRequest>.Continuation
    private let guestUpdates: AsyncStream<[PeerDevice]>.Continuation
    private let admitted = Mutex<[PeerDevice]>([])
    private let hub: EventHub

    init(host: PeerDevice, hub: EventHub) {
        self.host = host
        self.hub = hub
        (requests, requestInbox) = AsyncStream.makeStream()
        (guests, guestUpdates) = AsyncStream.makeStream()
    }

    func knock(_ guest: PeerDevice) {
        requestInbox.yield(JoinRequest(guest: guest))
    }

    func admit(_ request: JoinRequest) async throws(BurrowError) -> any Channel {
        update { $0.append(request.guest) }
        return LoopbackChannel(name: "room", peer: request.guest)
    }

    func deny(_ request: JoinRequest) async {}

    func remove(_ guest: PeerDevice) async {
        update { $0.removeAll { $0 == guest } }
    }

    func close() async {
        update { $0 = [] }
        requestInbox.finish()
        guestUpdates.finish()
    }

    private func update(_ change: (inout [PeerDevice]) -> Void) {
        let current = admitted.withLock { guests in
            change(&guests)
            return guests
        }
        guestUpdates.yield(current)
        hub.publish(.roomGuestsChanged(id, current))
    }
}

struct FakeJoinedRoom: JoinedRoom {
    let id: RoomID
    let host: PeerDevice
    let channel: any Channel

    func leave() async {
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
