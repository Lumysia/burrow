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

    private struct LineKey: Hashable {
        let device: DeviceID
        let carriesMessages: Bool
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
    private let now: @Sendable () -> UInt64
    private let lines = Mutex<[LineKey: Line]>([:])
    package let bells: Bells

    package init(me: PeerDevice, engine: SyncEngine, store: Store, membership: PeopleMembership, secrets: any SecretStore, proxied: Bool, fence: PushFence = .publicHTTPS, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.engine = engine
        self.membership = membership
        self.proxied = proxied
        self.fence = fence
        self.now = now
        bells = Bells(me: me, engine: engine, store: store, membership: membership, secrets: secrets, now: now)
    }

    package func set(_ bells: [Bell]) async throws(BurrowError) {
        try Bell.check(bells, schemes: fence.schemes)
        var targets: [PushTarget] = []
        for bell in bells { targets.append(try PushTarget(bell)) }
        guard let value = targets.isEmpty ? Data() : try? Wire.encode(targets) else { throw .invalid }
        if case .perDevice(let current) = try await engine.state(of: PushTarget.kind.name), (current[me.device] ?? Data()) != value {
            try await engine.apply(.setOwn(value), to: PushTarget.kind.name)
        }
        await self.bells.setCarrying(targets.contains(where: \.carriesMessages))
    }

    package func ring(_ device: PeerDevice, for reason: RingReason = .waiting) async {
        let targets = await targets(of: device)
        let relays = targets.filter(\.carriesMessages), others = targets.filter { !$0.carriesMessages }
        if !relays.isEmpty, await carry(to: device, by: relays, for: reason) { return }
        let line = LineKey(device: device.device, carriesMessages: false)
        guard reason != .unread, !others.isEmpty, claim(line, unless: { reason != .call && $0.isQuiet(at: $1) }) else { return }
        var isTaken = false
        for target in others where !isTaken {
            isTaken = await send(to: target) { target.request(to: $0, for: reason, at: self.now()) }
        }
        settle(line, isTaken: isTaken)
    }

    func owes(_ device: PeerDevice) async -> Bool {
        guard await targets(of: device).contains(where: \.carriesMessages), await bells.key(for: device) != nil else { return false }
        return await !bells.due(for: device).isEmpty
    }

    private func targets(of device: PeerDevice) async -> [PushTarget] {
        guard !proxied,
              let bytes = await membership.record(PushTarget.kind, of: device), !bytes.isEmpty,
              let targets = try? Wire.decode([PushTarget].self, from: bytes, limit: PushTarget.kind.maximumBytes)
        else { return [] }
        return Array(targets.filter { $0.url != nil }.prefix(Bell.most))
    }

    private func carry(to device: PeerDevice, by relays: [PushTarget], for reason: RingReason) async -> Bool {
        guard let key = await bells.key(for: device) else { return false }
        let due = await bells.due(for: device)
        guard !due.isEmpty else { return true }
        let line = LineKey(device: device.device, carriesMessages: true)
        guard claim(line, unless: { reason != .call && $0.isPaused(at: $1) }) else { return false }
        let newest = due.suffix(Self.bellsAtOnce)
        for bell in reason == .call ? newest.reversed() : Array(newest) {
            guard let sealed = key.seal(bell.letter) else { continue }
            var isTaken = false
            for relay in relays where !isTaken {
                isTaken = await send(to: relay) { relay.request(to: $0, carrying: sealed) }
            }
            guard isTaken else {
                settle(line, isTaken: false)
                return false
            }
            await bells.rang(device, with: [bell])
        }
        await bells.rang(device, with: due.dropLast(Self.bellsAtOnce))
        settle(line, isTaken: true)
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

    private func settle(_ key: LineKey, isTaken: Bool) {
        let now = now()
        lines.withLock { lines in
            var line = lines[key, default: Line()]
            line.ringing -= 1
            if isTaken {
                line.rung = now
                (line.failed, line.failures) = (nil, 0)
            } else {
                line.failed = now
                line.failures += 1
            }
            lines[key] = line
        }
    }

    private func send(to target: PushTarget, _ request: (URL) -> URLRequest?) async -> Bool {
        guard let url = target.url, await fence.admits(url), var request = request(url) else { return false }
        for (field, value) in ["User-Agent": "Burrow", "Accept-Language": "*", "Accept-Encoding": "identity"] { request.setValue(value, forHTTPHeaderField: field) }
        let answer = StatusAnswer()
        let session = URLSession(configuration: Self.forgetful, delegate: answer, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return await answer.status(of: session.dataTask(with: request)).map { (200..<300).contains($0) } ?? false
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
