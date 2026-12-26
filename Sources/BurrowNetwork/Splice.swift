#if canImport(Network)
import BurrowCore
import Foundation
import Network
import Synchronization

final class LoopbackRoute: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "burrow.route")
    private let ready: AsyncStream<UInt16?>
    private let bound = Mutex<UInt16?>(nil)
    private let endpoint: Mutex<NWEndpoint>
    private let splices = Mutex<[ObjectIdentifier: Splice]>([:])

    init?(to endpoint: NWEndpoint, onFailure: @escaping @Sendable (LoopbackRoute) -> Void) {
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        self.listener = listener
        self.endpoint = Mutex(endpoint)
        let (ready, tell) = AsyncStream<UInt16?>.makeStream()
        self.ready = ready
        listener.newConnectionHandler = { [weak self] near in
            guard let self else { return near.cancel() }
            carry(near)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                self?.bound.withLock { $0 = listener?.port?.rawValue }
                tell.finish()
            case .failed:
                tell.finish()
                if let self { onFailure(self) }
            case .cancelled: tell.finish()
            default: break
            }
        }
        listener.start(queue: queue)
    }

    var isCarrying: Bool { splices.withLock { !$0.isEmpty } }

    func address() async -> String? {
        for await _ in ready {}
        return bound.withLock { $0 }.map { "\(Loopback.host):\($0)" }
    }

    func lead(to endpoint: NWEndpoint) { self.endpoint.withLock { $0 = endpoint } }

    func stop() {
        listener.cancel()
        for splice in splices.withLock({ Array($0.values) }) { splice.end() }
    }

    private func carry(_ near: NWConnection) {
        let parameters = NWParameters.udp
        parameters.includePeerToPeer = true
        let splice = Splice(near: near, far: NWConnection(to: endpoint.withLock { $0 }, using: parameters)) { [weak self] splice in
            _ = self?.splices.withLock { $0.removeValue(forKey: ObjectIdentifier(splice)) }
        }
        splices.withLock { $0[ObjectIdentifier(splice)] = splice }
        splice.start()
    }
}

final class Splice: Sendable {
    static let idleLimit: Duration = .seconds(60)

    private struct State {
        var ended = false
        var bytes = 0
        var lastPacket = ContinuousClock.now
        var watch: Task<Void, Never>?
    }

    private let near: NWConnection
    private let far: NWConnection
    private let onEnd: @Sendable (Splice) -> Void
    private let queue = DispatchQueue(label: "burrow.splice", qos: .userInteractive)
    private let state = Mutex(State())
    private let since = ContinuousClock.now

    init(near: NWConnection, far: NWConnection, onEnd: @escaping @Sendable (Splice) -> Void) {
        self.near = near
        self.far = far
        self.onEnd = onEnd
    }

    func start() {
        far.stateUpdateHandler = { [self] state in
            switch state {
            case .ready: Trace(.link).note("nearby: carrying packets over \(far.currentPath?.availableInterfaces.first?.name ?? "an unnamed interface")")
            case .failed, .cancelled: end()
            default: break
            }
        }
        near.stateUpdateHandler = { [self] state in
            switch state {
            case .failed, .cancelled: end()
            default: break
            }
        }
        far.start(queue: queue)
        near.start(queue: queue)
        pump(from: near, to: far)
        pump(from: far, to: near)
        let watch = Task { [weak self] in
            while let idle = self?.idleTime, idle < Self.idleLimit {
                try? await Task.sleep(for: Self.idleLimit - idle)
                if Task.isCancelled { return }
            }
            self?.end()
        }
        state.withLock { $0.watch = watch }
    }

    func end() {
        let ended = state.withLock { state -> State? in
            guard !state.ended else { return nil }
            state.ended = true
            return state
        }
        guard let ended else { return }
        ended.watch?.cancel()
        near.stateUpdateHandler = nil
        far.stateUpdateHandler = nil
        near.cancel()
        far.cancel()
        Trace(.link).note("nearby: stopped carrying after \(since.millisecondsSince) ms, \(ended.bytes) bytes")
        onEnd(self)
    }

    private var idleTime: Duration { state.withLock { ContinuousClock.now - $0.lastPacket } }

    private func pump(from source: NWConnection, to target: NWConnection) {
        source.receiveMessage { [weak self] packet, _, _, error in
            guard let self else { return }
            guard error == nil else { return end() }
            guard let packet else { return pump(from: source, to: target) }
            state.withLock { state in
                state.bytes += packet.count
                state.lastPacket = .now
            }
            target.send(content: packet, completion: .contentProcessed { [weak self] _ in self?.pump(from: source, to: target) })
        }
    }
}
#endif
