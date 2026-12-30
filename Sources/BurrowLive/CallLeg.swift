import BurrowCore
import Foundation
import Synchronization

final class CallLeg: Sendable {
    static let longestPause: Duration = .seconds(30)

    private struct State {
        var line: MediaLine?
        var isMuted: Bool
        var isEnded = false
        var isAnswered = false
        var running: Task<Void, Never>?
    }

    private let place: MediaPlace
    private let firstPause: Duration
    private let dial: @Sendable () async -> MediaLine?
    private let changed: @Sendable () -> Void
    private let state: Mutex<State>
    private let wakes: AsyncStream<Void>
    private let wake: AsyncStream<Void>.Continuation

    init(place: MediaPlace, isMuted: Bool, firstPause: Duration, changed: @escaping @Sendable () -> Void, dial: @escaping @Sendable () async -> MediaLine?) {
        self.place = place
        self.firstPause = firstPause
        self.dial = dial
        self.changed = changed
        state = Mutex(State(isMuted: isMuted))
        (wakes, wake) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        let running = Task { await run() }
        state.withLock { $0.running = running }
    }

    var isAnswered: Bool { state.withLock { $0.isAnswered } }
    var line: MediaLine? { state.withLock { $0.line } }

    func retry() {
        wake.yield()
    }

    func setMuted(_ isMuted: Bool) {
        state.withLock { state in
            guard state.isMuted != isMuted else { return }
            state.isMuted = isMuted
            state.line?.post(.muted(isMuted))
        }
    }

    func send(_ datagram: Data) {
        try? state.withLock { $0.line }?.channel.sendDatagram(datagram)
    }

    func end() {
        let (line, running) = state.withLock { state in
            state.isEnded = true
            defer { state.line = nil }
            return (state.line, state.running)
        }
        running?.cancel()
        wake.finish()
        line?.finish()
    }

    private func run() async {
        var pause = firstPause
        var woken = wakes.makeAsyncIterator()
        while !Task.isCancelled {
            let start = ContinuousClock.now
            await talk()
            if start.duration(to: .now) > Self.longestPause { pause = firstPause }
            let timer = Task { [wake, pause] in
                try await Task.sleep(for: pause)
                wake.yield()
            }
            defer { timer.cancel() }
            guard await woken.next() != nil else { return }
            pause = min(pause * 2, Self.longestPause)
        }
    }

    private func talk() async {
        guard let line = await dial() else { return }
        let channel = line.channel
        let isMuted = state.withLock { $0.isMuted }
        guard let hello = try? Wire.encode(MediaFrame.hello(version: MediaFrame.version, place: place, muted: isMuted)),
              (try? await channel.send(hello)) != nil
        else { return line.finish() }
        defer {
            line.finish()
            state.withLock { state in
                guard state.line === line else { return }
                state.line = nil
                state.isAnswered = false
            }
            changed()
        }
        let isOpen = state.withLock { state in
            guard !state.isEnded else { return false }
            state.line = line
            if state.isMuted != isMuted { line.post(.muted(state.isMuted)) }
            return true
        }
        guard isOpen else { return }
        changed()
        do {
            for try await bytes in channel.messages {
                switch try? Wire.decode(MediaFrame.self, from: bytes, limit: MediaFrame.maximumBytes) {
                case .people: state.withLock { if $0.line === line { $0.isAnswered = true } }
                case .refused: return
                default: break
                }
            }
        } catch {}
    }
}
