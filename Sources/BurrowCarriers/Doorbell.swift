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

    package let way: String
    package let url: String

    package static let kind = KindDescriptor(name: "burrow.push-target", category: .record(.perDevice, .ownAndFriends), maximumBytes: 2048, retention: .forever)
}

package enum RingReason: Sendable {
    case waiting
    case call
}

package final class Doorbell: Sendable {
    package static let text = "Something new"
    static let quiet: UInt64 = 10 * 60 * 1000
    static let timeout: TimeInterval = 10
    static let targetsPerRing = 3

    private let me: PeerDevice
    private let engine: SyncEngine
    private let membership: PeopleMembership
    private let fence: PushFence
    private let proxied: Bool
    private let now: @Sendable () -> UInt64
    private let rung = Mutex<[DeviceID: UInt64]>([:])
    private let session: URLSession

    package init(me: PeerDevice, engine: SyncEngine, membership: PeopleMembership, proxied: Bool, fence: PushFence = .publicHTTPS, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.engine = engine
        self.membership = membership
        self.proxied = proxied
        self.fence = fence
        self.now = now
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Self.timeout
        configuration.timeoutIntervalForResource = Self.timeout
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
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
        let now = now()
        let claim = rung.withLock { rung -> (before: UInt64?, isTaken: Bool) in
            let before = rung[device.device]
            if reason == .waiting, let before, before + Self.quiet > now { return (before, false) }
            rung[device.device] = now
            return (before, true)
        }
        guard claim.isTaken else { return }
        for target in targets.filter({ $0.way == PushTarget.post }).prefix(Self.targetsPerRing) {
            if await post(to: target) { return }
        }
        rung.withLock { if $0[device.device] == now { $0[device.device] = claim.before } }
    }

    private func post(to target: PushTarget) async -> Bool {
        guard let url = URL(string: target.url), await fence.admits(url) else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(Self.text.utf8)
        guard let (_, response) = try? await session.data(for: request), let answer = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(answer.statusCode)
    }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
