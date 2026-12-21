import BurrowCore
import Foundation

package actor LinkKeeper {
    package struct Pace: Sendable {
        package let sweep: Duration
        package let longest: Duration

        package init(sweep: Duration = .seconds(180), longest: Duration = .seconds(1800)) {
            self.sweep = sweep
            self.longest = longest
        }

        package func wait(afterFailures count: Int) -> Duration {
            min(sweep * (1 << min(max(count - 1, 0), 16)), longest)
        }
    }

    private let network: any Network
    private let pace: Pace
    private var wanted: Set<PeerDevice> = []
    private var failures: [PeerDevice: (count: Int, next: ContinuousClock.Instant)] = [:]
    private var attempts: [PeerDevice: Task<Void, Never>] = [:]
    private var sweeper: Task<Void, Never>?

    package init(network: any Network, pace: Pace = Pace()) {
        self.network = network
        self.pace = pace
    }

    package func keep(_ peers: Set<PeerDevice>) {
        wanted = peers
        failures = failures.filter { peers.contains($0.key) }
        if sweeper == nil {
            sweeper = Task { await run() }
        }
    }

    package func tryAllNow() async {
        failures = [:]
        await sweep()
    }

    package func retry(_ peer: PeerDevice) async {
        guard wanted.contains(peer) else { return }
        Trace(.link).note("keeper \(peer.logCode): dialing again")
        failures[peer] = nil
        await attempt(peer)
    }

    package func wake(_ peers: Set<PeerDevice>) async {
        let due = peers.filter { wanted.contains($0) && failures[$0] != nil }
        guard !due.isEmpty else { return }
        await withTaskGroup { group in
            for peer in due {
                Trace(.link).note("keeper \(peer.logCode): something new for it, dialing now")
                failures[peer] = nil
                group.addTask { await self.attempt(peer) }
            }
        }
    }

    package func stop() {
        sweeper?.cancel()
        sweeper = nil
        for attempt in attempts.values { attempt.cancel() }
    }

    private func run() async {
        while !Task.isCancelled {
            await sweep()
            try? await Task.sleep(for: pace.sweep)
        }
    }

    private func sweep() async {
        let now = ContinuousClock.now
        let due = wanted.filter { failures[$0].map { $0.next <= now } ?? true }
        let start = ContinuousClock.now
        Trace(.link).note("sweep: \(due.count) of \(wanted.count) devices due")
        await withTaskGroup { group in
            for peer in due {
                group.addTask { await self.attempt(peer) }
            }
        }
        Trace(.link).note("sweep: done in \(start.millisecondsSince) ms")
    }

    private func attempt(_ peer: PeerDevice) async {
        if let running = attempts[peer] { return await running.value }
        let task = Task { [network] in
            let linked = (try? await network.link(to: peer)) != nil
            self.finished(peer, linked: linked)
        }
        attempts[peer] = task
        await task.value
    }

    private func finished(_ peer: PeerDevice, linked: Bool) {
        attempts[peer] = nil
        record(peer, linked: linked)
    }

    private func record(_ peer: PeerDevice, linked: Bool) {
        guard !linked else {
            failures[peer] = nil
            return
        }
        let count = (failures[peer]?.count ?? 0) + 1
        let wait = pace.wait(afterFailures: count)
        failures[peer] = (count, .now + wait)
        Trace(.link).note("keeper \(peer.logCode): not linked, failure \(count), next try in \(wait.components.seconds) s")
    }
}
