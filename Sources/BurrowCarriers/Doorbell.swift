import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization

package struct PushTarget: Hashable, Sendable, Codable {
    package static let post = "post"
    package static let kind = KindDescriptor(name: "burrow.push-target", category: .record(.perDevice, .ownAndFriends), maximumBytes: 8192, retention: .forever)

    package let way: String
    package let url: String?

    package init(way: String, url: String?) {
        self.way = way
        self.url = url
    }

    package init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        way = try values.decode(String.self, forKey: .way)
        url = way == Self.post ? try values.decode(String.self, forKey: .url) : nil
    }
}

package enum RingReason: Sendable {
    case waiting
    case call
}

package final class Doorbell: Sendable {
    package static let text = "Something new"
    static let quiet: UInt64 = 10 * 60 * 1000
    static let firstPause: UInt64 = 60 * 1000
    static let timeout: TimeInterval = 10
    static let targetsPerRing = 3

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
    private let now: @Sendable () -> UInt64
    private let lines = Mutex<[DeviceID: Line]>([:])

    package init(me: PeerDevice, engine: SyncEngine, membership: PeopleMembership, proxied: Bool, fence: PushFence = .publicHTTPS, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.engine = engine
        self.membership = membership
        self.proxied = proxied
        self.fence = fence
        self.now = now
    }

    package func setTarget(_ url: URL?) async throws(BurrowError) {
        let value = url.flatMap { try? Wire.encode([PushTarget(way: PushTarget.post, url: $0.absoluteString)]) } ?? Data()
        if case .perDevice(let current) = try await engine.state(of: PushTarget.kind.name), (current[me.device] ?? Data()) == value { return }
        try await engine.apply(.setOwn(value), to: PushTarget.kind.name)
    }

    package func ring(_ device: PeerDevice, for reason: RingReason = .waiting) async {
        guard !proxied,
              let bytes = await membership.record(PushTarget.kind, of: device), !bytes.isEmpty,
              let targets = try? Wire.decode([PushTarget].self, from: bytes, limit: PushTarget.kind.maximumBytes)
        else { return }
        let urls = targets.filter { $0.way == PushTarget.post }.compactMap(\.url).prefix(Self.targetsPerRing).compactMap(URL.init(string:))
        guard !urls.isEmpty, claim(device.device, for: reason) else { return }
        var isTaken = false
        for url in urls where !isTaken { isTaken = await post(to: url) }
        settle(device.device, isTaken: isTaken)
    }

    private func claim(_ device: DeviceID, for reason: RingReason) -> Bool {
        let now = now()
        return lines.withLock { lines in
            guard reason == .call || !lines[device, default: Line()].isQuiet(at: now) else { return false }
            lines[device, default: Line()].ringing += 1
            return true
        }
    }

    private func settle(_ device: DeviceID, isTaken: Bool) {
        let now = now()
        lines.withLock { lines in
            var line = lines[device, default: Line()]
            line.ringing -= 1
            if isTaken {
                line.rung = now
                (line.failed, line.failures) = (nil, 0)
            } else {
                line.failed = now
                line.failures += 1
            }
            lines[device] = line
        }
    }

    private func post(to url: URL) async -> Bool {
        guard await fence.admits(url) else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(Self.text.utf8)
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
