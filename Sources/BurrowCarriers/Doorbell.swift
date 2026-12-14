import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization

package struct PushTarget: Hashable, Sendable, Codable {
    package let url: String

    package static let kind = KindDescriptor(name: "burrow.push-target", category: .record(.perDevice, .ownAndFriends), maximumBytes: 2048, retention: .forever)
}

package final class Doorbell: Sendable {
    package static let text = "Something new"
    static let quiet: UInt64 = 10 * 60 * 1000
    static let timeout: TimeInterval = 10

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
        let value = url.flatMap { try? Wire.encode(PushTarget(url: $0.absoluteString)) } ?? Data()
        if case .perDevice(let current) = try await engine.state(of: PushTarget.kind.name), (current[me.device] ?? Data()) == value { return }
        try await engine.apply(.setOwn(value), to: PushTarget.kind.name)
    }

    package func ring(_ device: PeerDevice) async {
        guard !proxied,
              let bytes = await membership.record(PushTarget.kind, of: device), !bytes.isEmpty,
              let target = try? Wire.decode(PushTarget.self, from: bytes, limit: PushTarget.kind.maximumBytes),
              let url = URL(string: target.url), await fence.admits(url)
        else { return }
        let now = now()
        guard rung.withLock({ rung in
            if let last = rung[device.device], last + Self.quiet > now { return false }
            rung[device.device] = now
            return true
        }) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(Self.text.utf8)
        _ = try? await session.data(for: request)
    }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
