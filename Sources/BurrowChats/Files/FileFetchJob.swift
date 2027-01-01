import BurrowCore
import Foundation
import Synchronization

package final class FileFetchJob: FileFetch {
    package let file: FileRef
    package let progress: AsyncStream<FileProgress>
    let destination: FileLocation
    let kept: Bool
    private let continuation: AsyncStream<FileProgress>.Continuation
    private let service: FileService
    private let state: Mutex<State>

    private struct State {
        var task: Task<Void, Never>?
        var progress: FileProgress
        var paused = false
        var stopped = false
        var waiting = false
        var woken = false
        var arrivals: AsyncStream<PeerDevice>.Continuation?
        var run = 0
        var sources: [PeerDevice] = []
        var relayAllowed: Bool
        var relayed: Set<PeerDevice> = []
        var watching = false
        var feeds: [FileLocation] = []
        var notWhole: Set<FedFile> = []
        var reused: Set<Data> = []
    }

    init(file: FileRef, destination: FileLocation, route: FetchRoute, service: FileService, kept: Bool = false) {
        self.file = file
        self.destination = destination
        self.kept = kept
        self.service = service
        state = Mutex(State(progress: FileProgress(total: file.size, reusedLocally: 0, downloaded: 0, state: .waitingForSource), relayAllowed: route == .any))
        (progress, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    var isStopped: Bool { state.withLock { $0.stopped } }

    var key: FetchKey { FetchKey(file: file.id, destination: destination) }

    enum Outcome {
        case again, waiting, finished, replaced
    }

    func start() {
        state.withLock { state in
            guard state.task == nil, !state.paused, !state.stopped else { return }
            state.waiting = false
            state.woken = false
            state.run += 1
            let run = state.run
            state.task = Task { [service] in await service.run(self, run) }
        }
    }

    package func pause() async {
        let task = state.withLock { state -> Task<Void, Never>? in
            state.paused = true
            defer { state.task = nil }
            return state.task
        }
        task?.cancel()
        update { $0.state = .paused }
    }

    package func resume() async {
        state.withLock { $0.paused = false }
        start()
    }

    package func cancel() async {
        stop()
        await service.abandon(self)
        continuation.finish()
    }

    package func allowRelay() async {
        let task = state.withLock { state -> Task<Void, Never>? in
            guard !state.relayAllowed else { return nil }
            state.relayAllowed = true
            defer { state.task = nil }
            return state.task
        }
        task?.cancel()
        await task?.value
        start()
    }

    package func feed(from location: FileLocation) async {
        let task = state.withLock { state -> Task<Void, Never>? in
            if !state.feeds.contains(location) { state.feeds.append(location) }
            defer { state.task = nil }
            return state.task
        }
        task?.cancel()
        await task?.value
        start()
    }

    var feeds: [FileLocation] { state.withLock { $0.feeds } }

    func mayCheckWhole(_ file: FedFile) -> Bool {
        state.withLock { !$0.notWhole.contains(file) }
    }

    func failedWholeCheck(_ file: FedFile) {
        state.withLock { _ = $0.notWhole.insert(file) }
    }

    func reused(_ hash: Data) {
        state.withLock { _ = $0.reused.insert(hash) }
    }

    func hasReused(_ hash: Data) -> Bool {
        state.withLock { $0.reused.contains(hash) }
    }

    func found(reused: UInt64, downloaded: UInt64, sources: Int) {
        guard state.withLock({ reused + downloaded > $0.progress.reusedLocally + $0.progress.downloaded }) else { return }
        update { progress in
            progress.reusedLocally = reused
            progress.downloaded = downloaded
            progress.state = .running(sources: sources)
        }
    }

    func mayUse(_ route: NetworkPath.Route?, of source: PeerDevice) -> Bool {
        state.withLock { state in
            guard !state.relayAllowed, case .relay = route else { return true }
            state.relayed.insert(source)
            return false
        }
    }

    func takeRelayed() -> (sources: Set<PeerDevice>, watch: Bool) {
        state.withLock { state in
            defer { state.relayed = [] }
            let watch = !state.watching && !state.relayed.isEmpty
            if watch { state.watching = true }
            return (state.relayed, watch)
        }
    }

    func watched() {
        state.withLock { $0.watching = false }
    }

    func replaced() {
        stop()
        continuation.finish()
    }

    func stop() {
        state.withLock { state in
            state.stopped = true
            state.task?.cancel()
            state.task = nil
        }
    }

    /// The sources whose link comes up from now on. One listener at a time.
    func arrivals() -> AsyncStream<PeerDevice> {
        let (stream, continuation) = AsyncStream<PeerDevice>.makeStream()
        state.withLock { $0.arrivals = continuation }
        return stream
    }

    func linked(_ source: PeerDevice) {
        _ = state.withLock { $0.arrivals }?.yield(source)
        wake()
    }

    func wake() {
        let waiting = state.withLock { state in
            if state.task != nil { state.woken = true }
            return state.waiting
        }
        if waiting { start() }
    }

    func asks(_ sources: [PeerDevice]) {
        state.withLock { $0.sources = sources }
    }

    var asked: [PeerDevice] { state.withLock { $0.sources } }

    func ended(_ run: Int, waiting: Bool) -> Outcome {
        state.withLock { state in
            guard state.run == run, state.task != nil else { return .replaced }
            if waiting, state.woken {
                state.woken = false
                return .again
            }
            state.task = nil
            state.waiting = waiting
            return waiting ? .waiting : .finished
        }
    }

    func update(_ change: (inout FileProgress) -> Void) {
        let progress = state.withLock { state -> FileProgress in
            change(&state.progress)
            return state.progress
        }
        continuation.yield(progress)
        if progress.state == .done { continuation.finish() }
    }
}
