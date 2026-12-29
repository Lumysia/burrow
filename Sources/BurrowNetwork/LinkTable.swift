import BurrowCore
import Foundation

actor LinkTable {
    enum Way {
        case link(IrohLink)
        case arriving
        case dial(Task<IrohLink, any Error>)
    }

    private struct Dial {
        let id: UUID
        let task: Task<IrohLink, any Error>
        let again: AsyncStream<Void>.Continuation
        var reached: Set<Data> = []
    }

    private var links: [PeerDevice: (link: IrohLink, since: ContinuousClock.Instant)] = [:]
    private var dials: [PeerDevice: Dial] = [:]
    private var arrivals: [PeerDevice: Set<UUID>] = [:]
    private var waiters: [PeerDevice: [UUID: CheckedContinuation<IrohLink?, Never>]] = [:]
    private var closed = false

    func liveLinks() -> [IrohLink] {
        links.values.map(\.link).filter { !$0.isClosed }
    }

    func way(to peer: PeerDevice, dialing start: @escaping @Sendable (UUID, AsyncStream<Void>) async throws -> IrohLink) -> Way {
        if let link = live(peer) { return .link(link) }
        if arrivals[peer] != nil { return .arriving }
        if let running = dials[peer] { return .dial(running.task) }
        let id = UUID()
        let (agains, again) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task { try await start(id, agains) }
        dials[peer] = Dial(id: id, task: task, again: again)
        Task {
            _ = await task.result
            self.dialEnded(peer, id)
        }
        return .dial(task)
    }

    func dialAgain(_ peer: PeerDevice?) {
        for (dialed, dial) in dials where dial.reached.isEmpty && (peer ?? dialed) == dialed { dial.again.yield() }
    }

    func reached(_ peer: PeerDevice, _ attempt: UUID, at endpoint: Data) -> Bool {
        guard dials[peer]?.id == attempt else { return false }
        dials[peer]?.reached.insert(endpoint)
        return true
    }

    func left(_ peer: PeerDevice, _ attempt: UUID, at endpoint: Data) {
        guard dials[peer]?.id == attempt else { return }
        dials[peer]?.reached.remove(endpoint)
    }

    func keepsIncoming(_ arrival: UUID, from peer: PeerDevice, at endpoint: Data, since: ContinuousClock.Instant, me: DeviceID) -> Bool {
        if live(peer) != nil, let linked = links[peer]?.since, linked > since { return false }
        if let dial = dials[peer] {
            guard !dial.reached.contains(endpoint) || peer.device < me else { return false }
            Trace(.link).note("incoming \(peer.logCode): kept, this device's dial gives way")
            dials[peer] = nil
            dial.task.cancel()
        }
        arrivals[peer, default: []].insert(arrival)
        return true
    }

    func arrivalEnded(_ arrival: UUID, from peer: PeerDevice) {
        arrivals[peer]?.remove(arrival)
        guard arrivals[peer]?.isEmpty == true else { return }
        arrivals[peer] = nil
        wake(peer, with: live(peer))
    }

    func registerDialed(_ link: IrohLink, _ attempt: UUID) -> Bool {
        guard dials[link.peer]?.id == attempt else {
            link.close(.superseded)
            return false
        }
        dials[link.peer] = nil
        register(link)
        return true
    }

    func register(_ link: IrohLink) {
        guard !closed else { return link.close(.done) }
        let replaced = links.updateValue((link, .now), forKey: link.peer)
        wake(link.peer, with: link)
        replaced?.link.close(.superseded)
    }

    func remove(_ link: IrohLink) {
        if links[link.peer]?.link === link { links[link.peer] = nil }
    }

    func awaitLink(_ peer: PeerDevice, for duration: Duration) async -> IrohLink? {
        if let link = live(peer) { return link }
        let id = UUID()
        let limit = Task {
            try? await Task.sleep(for: duration)
            self.stopWaiting(peer, id)
        }
        defer { limit.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters[peer, default: [:]][id] = continuation
            }
        } onCancel: {
            limit.cancel()
        }
    }

    func startOver() -> [IrohLink] {
        for dial in dials.values { dial.task.cancel() }
        dials = [:]
        defer { links = [:] }
        return links.values.map(\.link)
    }

    func closeAll() -> [IrohLink] {
        closed = true
        defer { links = [:] }
        return links.values.map(\.link)
    }

    private func live(_ peer: PeerDevice) -> IrohLink? {
        links[peer].flatMap { $0.link.isClosed ? nil : $0.link }
    }

    private func wake(_ peer: PeerDevice, with link: IrohLink?) {
        for waiter in (waiters.removeValue(forKey: peer) ?? [:]).values { waiter.resume(returning: link) }
    }

    private func stopWaiting(_ peer: PeerDevice, _ id: UUID) {
        waiters[peer]?.removeValue(forKey: id)?.resume(returning: nil)
    }

    private func dialEnded(_ peer: PeerDevice, _ attempt: UUID) {
        if dials[peer]?.id == attempt { dials[peer] = nil }
    }
}
