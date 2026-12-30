import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization

package enum RingReason: Int, Comparable, Sendable {
    case unread
    case waiting
    case call

    package static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

package final class Doorbell: Sendable {
    package static let text = "Something new"
    static let quiet: UInt64 = 10 * 60 * 1000
    static let firstPause: UInt64 = 60 * 1000
    static let timeout: TimeInterval = 10
    static let bellsAtOnce = 8

    enum Answer {
        case taken
        case failed
        case gone
    }

    private struct LineKey: Hashable {
        let device: DeviceID
        let sort: Sort
    }

    private enum Sort: Hashable {
        case carrying
        case telling
    }

    private struct Line {
        var ringing = 0
        var rung: UInt64?
        var failed: UInt64?
        var failures = 0

        func isQuiet(at now: UInt64) -> Bool {
            ringing > 0 || Self.isWithin(Doorbell.quiet, of: rung, at: now) || isPaused(at: now)
        }

        func isPaused(at now: UInt64) -> Bool {
            Self.isWithin(min(Doorbell.quiet, Doorbell.firstPause << min(max(failures - 1, 0), 8)), of: failed, at: now)
        }

        private static func isWithin(_ span: UInt64, of time: UInt64?, at now: UInt64) -> Bool {
            time.map { now >= $0 && now - $0 < span } ?? false
        }
    }

    private let me: PeerDevice
    private let engine: SyncEngine
    private let membership: PeopleMembership
    private let fence: PushFence
    private let proxied: Bool
    private let knownHosts: Set<String>
    private let isRelayOnly: Mutex<Bool>
    let time: RingTime
    private let now: @Sendable () -> UInt64
    private let lines = Mutex<[LineKey: Line]>([:])
    private let ended = Mutex<[DeviceID: Set<PushTarget>]>([:])
    package let bells: Bells

    package init(me: PeerDevice, engine: SyncEngine, store: Store, membership: PeopleMembership, secrets: any SecretStore, proxied: Bool, knownHosts: Set<String> = [], relayOnly: Bool = false, fence: PushFence = .publicHTTPS, time: RingTime = .real, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.engine = engine
        self.membership = membership
        self.proxied = proxied
        self.knownHosts = Set(knownHosts.map { $0.lowercased() })
        isRelayOnly = Mutex(relayOnly)
        self.fence = fence
        self.time = time
        self.now = now
        bells = Bells(me: me, engine: engine, store: store, membership: membership, secrets: secrets, time: time, now: now)
    }

    package func set(_ bells: [Bell], heldBy holders: BellHolders = .friends) async throws(BurrowError) {
        try Bell.check(bells, heldBy: holders, schemes: fence.schemes)
        var targets: [PushTarget] = []
        for bell in bells { targets.append(try PushTarget(bell)) }
        let isOwn = holders == .ownDevices
        try await write(isOwn ? [] : targets, to: PushTarget.kind)
        try await write(isOwn ? targets : [], to: PushTarget.ownKind)
        await self.bells.setCarrying(targets.contains(where: \.carriesMessages))
    }

    package func set(relayOnly: Bool) {
        isRelayOnly.withLock { $0 = relayOnly }
    }

    private func mayRing(_ url: URL, of device: PeerDevice) -> Bool {
        device.person == me.person || !isRelayOnly.withLock { $0 } || url.host.map { knownHosts.contains($0.lowercased()) } ?? false
    }

    private func write(_ targets: [PushTarget], to kind: KindDescriptor) async throws(BurrowError) {
        guard let value = targets.isEmpty ? Data() : try? Wire.encode(targets) else { throw .invalid }
        guard case .perDevice(let current) = try await engine.state(of: kind.name), (current[me.device] ?? Data()) != value else { return }
        try await engine.apply(.setOwn(value), to: kind.name)
    }

    @discardableResult
    package func ring(_ device: PeerDevice, for reason: RingReason = .waiting, after grace: Duration = .zero) async -> Duration? {
        let targets = await targets(of: device)
        let relays = targets.filter(\.carriesMessages), others = targets.filter { !$0.carriesMessages }
        var wait: Duration?
        if !relays.isEmpty, let key = await bells.key(for: device) {
            let due = await bells.due(for: device, after: grace)
            wait = due.wait
            let taken = await bells.take(due.bells, for: device)
            if taken.isEmpty { return wait }
            let isCarried = await carry(taken, to: device, under: key, by: relays, for: reason)
            await bells.release(taken, for: device)
            if isCarried { return wait }
        }
        let line = LineKey(device: device.device, sort: .telling)
        guard reason != .unread, !others.isEmpty, claim(line, unless: { reason != .call && $0.isQuiet(at: $1) }) else { return wait }
        let answer = await send(to: others, of: device) { target in { target.request(to: $0, for: reason, at: self.now()) } }
        settle(line, answer)
        return wait
    }

    @discardableResult
    func ringOwn(_ device: PeerDevice, for reason: RingReason) async -> Answer {
        let targets = await targets(of: device, in: PushTarget.ownKind)
        guard !targets.isEmpty else { return .gone }
        return await send(to: targets, of: device) { target in { target.request(to: $0, for: reason, at: self.now()) } }
    }

    func canRingOwn(_ device: PeerDevice) async -> Bool {
        await !targets(of: device, in: PushTarget.ownKind).isEmpty
    }

    func owes(_ device: PeerDevice) async -> Bool {
        guard await targets(of: device).contains(where: \.carriesMessages), await bells.key(for: device) != nil else { return false }
        return await !bells.due(for: device).bells.isEmpty
    }

    private func targets(of device: PeerDevice, in kind: KindDescriptor = PushTarget.kind) async -> [PushTarget] {
        guard !proxied,
              let bytes = await membership.record(kind, of: device), !bytes.isEmpty,
              let targets = try? Wire.decode([PushTarget].self, from: bytes, limit: kind.maximumBytes)
        else { return [] }
        let ended = ended.withLock { ended in
            ended[device.device]?.formIntersection(targets)
            return ended[device.device] ?? []
        }
        return targets.filter { $0.url.map { mayRing($0, of: device) } ?? false }.prefix(Bell.most).filter { !ended.contains($0) }
    }

    private func carry(_ due: [DueBell], to device: PeerDevice, under key: BellKey, by relays: [PushTarget], for reason: RingReason) async -> Bool {
        let line = LineKey(device: device.device, sort: .carrying)
        guard claim(line, unless: { reason != .call && $0.isPaused(at: $1) }) else { return false }
        let newest = due.suffix(Self.bellsAtOnce)
        for bell in reason == .call ? newest.reversed() : Array(newest) {
            guard let sealed = key.seal(bell.letter) else { continue }
            let answer = await send(to: relays, of: device) { relay in { relay.request(to: $0, carrying: sealed) } }
            guard answer == .taken else {
                settle(line, answer)
                return false
            }
            await bells.rang(device, with: [bell])
        }
        await bells.rang(device, with: due.dropLast(Self.bellsAtOnce))
        settle(line, .taken)
        return true
    }

    private func claim(_ key: LineKey, unless isShut: (Line, UInt64) -> Bool) -> Bool {
        let now = now()
        return lines.withLock { lines in
            guard !isShut(lines[key, default: Line()], now) else { return false }
            lines[key, default: Line()].ringing += 1
            return true
        }
    }

    private func settle(_ key: LineKey, _ answer: Answer) {
        let now = now()
        lines.withLock { lines in
            var line = lines[key, default: Line()]
            line.ringing -= 1
            switch answer {
            case .taken:
                line.rung = now
                (line.failed, line.failures) = (nil, 0)
            case .failed:
                line.failed = now
                line.failures += 1
            case .gone:
                break
            }
            lines[key] = line
        }
    }

    private func send(to targets: [PushTarget], of device: PeerDevice, _ request: (PushTarget) -> (URL) -> URLRequest?) async -> Answer {
        var answers: Set<Answer> = []
        for target in targets where !ended.withLock({ $0[device.device]?.contains(target) ?? false }) {
            let answer = await send(to: target, of: device, request(target))
            if answer == .taken { return .taken }
            if answer == .gone { ended.withLock { _ = $0[device.device, default: []].insert(target) } }
            answers.insert(answer)
        }
        return answers.contains(.failed) ? .failed : .gone
    }

    private func send(to target: PushTarget, of device: PeerDevice, _ request: (URL) -> URLRequest?) async -> Answer {
        guard let url = target.url, mayRing(url, of: device), await fence.admits(url), var request = request(url) else { return .failed }
        for (field, value) in ["User-Agent": "Burrow", "Accept-Language": "*", "Accept-Encoding": "identity"] { request.setValue(value, forHTTPHeaderField: field) }
        let answer = StatusAnswer()
        let session = URLSession(configuration: Self.forgetful, delegate: answer, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return switch await answer.status(of: session.dataTask(with: request)) {
        case .some(200..<300): .taken
        case 410 where target.canEnd: .gone
        default: .failed
        }
    }

    private static var forgetful: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return configuration
    }
}

private final class StatusAnswer: NSObject, URLSessionDataDelegate, Sendable {
    private let asking = Mutex<CheckedContinuation<Int?, Never>?>(nil)

    func status(of task: URLSessionDataTask) async -> Int? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                asking.withLock { $0 = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func answer(_ status: Int?) {
        asking.withLock { asking in
            defer { asking = nil }
            return asking
        }?.resume(returning: status)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        answer((response as? HTTPURLResponse)?.statusCode)
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        answer(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
