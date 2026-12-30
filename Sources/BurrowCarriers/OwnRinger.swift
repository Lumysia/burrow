import BurrowChats
import BurrowCore
import BurrowPeople
import BurrowSync

package actor OwnRinger {
    static let grace = Duration.seconds(5)
    static let reminder = Duration.seconds(10 * 60)
    static let firstPause = Duration.seconds(60)
    static let life = Duration.seconds(24 * 3600)
    static let ringsPerChat = 2

    private struct Key: Hashable {
        let device: PeerDevice
        let scope: LogScope?
    }

    private struct Waiting: Equatable {
        let dot: Dot?
        let since: ContinuousClock.Instant
    }

    private struct Line {
        var first: Waiting
        var newest: Waiting
        var rings = 0
        var failures = 0
        var due: ContinuousClock.Instant?
    }

    private struct Timer {
        let due: ContinuousClock.Instant
        let task: Task<Void, Never>
    }

    private let me: PeerDevice
    private let engine: SyncEngine
    private let store: Store
    private let membership: PeopleMembership
    private let doorbell: Doorbell
    private let time: RingTime
    private var lines: [Key: Line] = [:]
    private var timers: [PeerDevice: Timer] = [:]
    private var waking: Set<PeerDevice> = []
    private var isClosed = false

    package init(me: PeerDevice, engine: SyncEngine, store: Store, membership: PeopleMembership, doorbell: Doorbell) {
        self.me = me
        self.engine = engine
        self.store = store
        self.membership = membership
        self.doorbell = doorbell
        time = doorbell.time
    }

    package func ring(for ring: OwnRing) async {
        var devices: [PeerDevice] = []
        for device in await membership.devices(in: .own(me.person)) where device.isActive && device.peer != me {
            if await doorbell.canRingOwn(device.peer) { devices.append(device.peer) }
        }
        switch ring {
        case .call:
            await withTaskGroup { group in
                for device in devices { group.addTask { [doorbell] in await doorbell.ringOwn(device, for: .call) } }
            }
        case .message(let id):
            let scope = LogScope(id.scope, me: me.person), dot = Dot(device: id.author, sequence: id.sequence)
            for device in devices { await wait(Key(device: device, scope: scope), for: dot) }
        case .news:
            for device in devices { await wait(Key(device: device, scope: nil), for: nil) }
        }
    }

    package func close() {
        isClosed = true
        for timer in timers.values { timer.task.cancel() }
        timers = [:]
        lines = [:]
    }

    private func wait(_ key: Key, for dot: Dot?) async {
        let waiting = Waiting(dot: dot, since: time.now())
        if let line = lines[key], line.rings > 0, await isSettled(line.newest, key), lines[key]?.newest == line.newest { lines[key] = nil }
        if let line = lines[key] {
            if line.newest.since <= waiting.since { lines[key]?.newest = waiting }
        } else {
            lines[key] = Line(first: waiting, newest: waiting, due: waiting.since + Self.grace)
        }
        schedule(key.device)
    }

    private func schedule(_ device: PeerDevice) {
        guard !isClosed, !waking.contains(device), let due = lines.filter({ $0.key.device == device }).compactMap(\.value.due).min() else { return }
        if let timer = timers[device] {
            guard due < timer.due else { return }
            timer.task.cancel()
        }
        timers[device] = Timer(due: due, task: Task { [weak self, time] in
            await time.sleep(due)
            guard !Task.isCancelled else { return }
            await self?.wake(device)
        })
    }

    private func wake(_ device: PeerDevice) async {
        timers[device] = nil
        waking.insert(device)
        var ready: [Key] = []
        for (key, line) in lines where key.device == device && line.due.map({ $0 <= time.now() }) == true {
            if await isReady(line, key) { ready.append(key) }
        }
        if !ready.isEmpty {
            let answer = await doorbell.ringOwn(device, for: .waiting)
            for key in ready { settle(key, answer) }
        }
        waking.remove(device)
        schedule(device)
    }

    private func isReady(_ line: Line, _ key: Key) async -> Bool {
        if await !isSettled(line.rings == 0 ? line.first : line.newest, key) { return true }
        while let newest = lines[key]?.newest {
            let isOver = await isSettled(newest, key)
            guard lines[key]?.newest == newest else { continue }
            let due = newest.since + Self.grace
            lines[key] = isOver ? nil : Line(first: newest, newest: newest, failures: line.failures, due: due)
            return !isOver && due <= time.now()
        }
        return false
    }

    private func settle(_ key: Key, _ answer: Doorbell.Answer) {
        guard var line = lines[key] else { return }
        switch answer {
        case .taken:
            line.rings += 1
            line.failures = 0
            line.due = line.rings < Self.ringsPerChat ? time.now() + Self.reminder : nil
            lines[key] = key.scope == nil ? nil : line
        case .failed where time.now() - line.newest.since >= Self.life:
            lines[key] = nil
        case .failed:
            line.due = time.now() + min(Self.reminder, Self.firstPause * (1 << min(line.failures, 4)))
            line.failures += 1
            lines[key] = line
        case .gone:
            lines[key] = nil
        }
    }

    private func isSettled(_ waiting: Waiting, _ key: Key) async -> Bool {
        guard let scope = key.scope, let dot = waiting.dot else { return false }
        if (try? await engine.holders(of: dot.device, in: scope))?[key.device.device] ?? 0 >= dot.sequence { return true }
        return (try? store.read { db in try !ChatProjection.isUnread(dot, in: scope, db) }) ?? true
    }
}
