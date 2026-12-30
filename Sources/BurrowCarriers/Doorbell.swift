import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization

package enum RingReason: Sendable {
    case waiting
    case call
}

package final class Doorbell: Sendable {
    package static let text = "Something new"
    static let quiet: UInt64 = 10 * 60 * 1000
    static let firstPause: UInt64 = 60 * 1000
    static let timeout: TimeInterval = 10

    enum Answer {
        case taken
        case failed
        case gone
    }

    private struct Line {
        var ringing = 0
        var rung: UInt64?
        var failed: UInt64?
        var failures = 0

        func isQuiet(at now: UInt64) -> Bool {
            let pause = min(Doorbell.quiet, Doorbell.firstPause << min(max(failures - 1, 0), 8))
            return ringing > 0 || Self.isWithin(Doorbell.quiet, of: rung, at: now) || Self.isWithin(pause, of: failed, at: now)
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
    private let lines = Mutex<[DeviceID: Line]>([:])
    private let ended = Mutex<[DeviceID: Set<PushTarget>]>([:])

    package init(me: PeerDevice, engine: SyncEngine, membership: PeopleMembership, proxied: Bool, knownHosts: Set<String> = [], relayOnly: Bool = false, fence: PushFence = .publicHTTPS, time: RingTime = .real, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.engine = engine
        self.membership = membership
        self.proxied = proxied
        self.knownHosts = Set(knownHosts.map { $0.lowercased() })
        isRelayOnly = Mutex(relayOnly)
        self.fence = fence
        self.time = time
        self.now = now
    }

    package func set(_ bells: [Bell], heldBy holders: BellHolders = .friends) async throws(BurrowError) {
        try Bell.check(bells, schemes: fence.schemes)
        var targets: [PushTarget] = []
        for bell in bells { targets.append(try PushTarget(bell)) }
        let isOwn = holders == .ownDevices
        try await write(isOwn ? [] : targets, to: PushTarget.kind)
        try await write(isOwn ? targets : [], to: PushTarget.ownKind)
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

    package func ring(_ device: PeerDevice, for reason: RingReason = .waiting) async {
        let targets = await targets(of: device)
        guard !targets.isEmpty, claim(device.device, for: reason) else { return }
        settle(device.device, await send(to: targets, of: device, for: reason))
    }

    @discardableResult
    func ringOwn(_ device: PeerDevice, for reason: RingReason) async -> Answer {
        let targets = await targets(of: device, in: PushTarget.ownKind)
        guard !targets.isEmpty else { return .gone }
        return await send(to: targets, of: device, for: reason)
    }

    func canRingOwn(_ device: PeerDevice) async -> Bool {
        await !targets(of: device, in: PushTarget.ownKind).isEmpty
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

    private func claim(_ device: DeviceID, for reason: RingReason) -> Bool {
        let now = now()
        return lines.withLock { lines in
            guard reason == .call || !lines[device, default: Line()].isQuiet(at: now) else { return false }
            lines[device, default: Line()].ringing += 1
            return true
        }
    }

    private func settle(_ device: DeviceID, _ answer: Answer) {
        let now = now()
        lines.withLock { lines in
            var line = lines[device, default: Line()]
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
            lines[device] = line
        }
    }

    private func send(to targets: [PushTarget], of device: PeerDevice, for reason: RingReason) async -> Answer {
        var answers: Set<Answer> = []
        for target in targets where !ended.withLock({ $0[device.device]?.contains(target) ?? false }) {
            let answer = await send(to: target, of: device, for: reason)
            if answer == .taken { return .taken }
            if answer == .gone { ended.withLock { _ = $0[device.device, default: []].insert(target) } }
            answers.insert(answer)
        }
        return answers.contains(.failed) ? .failed : .gone
    }

    private func send(to target: PushTarget, of device: PeerDevice, for reason: RingReason) async -> Answer {
        guard let url = target.url, mayRing(url, of: device), await fence.admits(url), var request = target.request(to: url, for: reason, at: now()) else { return .failed }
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
