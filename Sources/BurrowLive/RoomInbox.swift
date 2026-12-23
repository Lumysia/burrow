import BurrowCore
import Foundation
import Synchronization

final class RoomInbox: Sendable {
    private struct State {
        var blocked: Set<PersonID> = []
        var members: [RoomMember] = []
        var watchers: [UUID: AsyncStream<[RoomMember]>.Continuation] = [:]
        var unread: [PeerDevice: Int] = [:]
        var waiters: [CheckedContinuation<Bool, Never>] = []
        var finished = false
    }

    static let unreadBytes = 1 << 20

    let datagrams: AsyncStream<RoomPacket>
    private let arrived: AsyncStream<(charged: PeerDevice, packet: RoomPacket)>
    private let messageInbox: AsyncStream<(charged: PeerDevice, packet: RoomPacket)>.Continuation
    private let datagramInbox: AsyncStream<RoomPacket>.Continuation
    private let state = Mutex(State())

    init() {
        (arrived, messageInbox) = AsyncStream.makeStream()
        (datagrams, datagramInbox) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    var messages: AsyncStream<RoomPacket> {
        AsyncStream { [arrived, self] in
            for await (charged, packet) in arrived {
                took(packet, charged: charged)
                return packet
            }
            return nil
        }
    }

    var members: AsyncStream<[RoomMember]> {
        let (stream, continuation) = AsyncStream<[RoomMember]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let current = state.withLock { state -> [RoomMember]? in
            guard !state.finished else { return nil }
            state.watchers[id] = continuation
            return state.members
        }
        guard let current else {
            continuation.yield([])
            continuation.finish()
            return stream
        }
        continuation.yield(current)
        continuation.onTermination = { [weak self] _ in self?.state.withLock { _ = $0.watchers.removeValue(forKey: id) } }
        return stream
    }

    var current: [RoomMember] { state.withLock { $0.members } }

    func show(_ members: [RoomMember]) {
        let watchers = state.withLock { state -> [AsyncStream<[RoomMember]>.Continuation] in
            guard !state.finished, state.members != members else { return [] }
            state.members = members
            return Array(state.watchers.values)
        }
        for watcher in watchers { watcher.yield(members) }
    }

    func deliver(datagram packet: RoomPacket) {
        guard !state.withLock({ $0.blocked.contains(packet.from.person) }) else { return }
        datagramInbox.yield(packet)
    }

    func deliver(_ packet: RoomPacket, through session: LiveSession) async {
        let (charged, cost) = (session.peer, LiveSession.cost(packet.bytes))
        while true {
            let isDone = await withCheckedContinuation { waiter in
                let isDone = state.withLock { state in
                    if state.finished || state.blocked.contains(packet.from.person) { return true }
                    let unread = state.unread[charged] ?? 0
                    guard unread == 0 || unread + cost <= Self.unreadBytes else {
                        if session.isClosed { return true }
                        state.waiters.append(waiter)
                        return false
                    }
                    if case .enqueued = messageInbox.yield((charged, packet)) { state.unread[charged] = unread + cost }
                    return true
                }
                if isDone { waiter.resume(returning: true) }
            }
            if isDone { return }
        }
    }

    func recheck() {
        let waiters = state.withLock { state in
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: false) }
    }

    private func took(_ packet: RoomPacket, charged: PeerDevice) {
        state.withLock { state in
            let left = (state.unread[charged] ?? 0) - LiveSession.cost(packet.bytes)
            state.unread[charged] = left > 0 ? left : nil
        }
        recheck()
    }

    func block(_ member: PeerDevice) {
        _ = state.withLock { $0.blocked.insert(member.person) }
        recheck()
    }

    func finish() {
        let watchers = state.withLock { state -> [AsyncStream<[RoomMember]>.Continuation] in
            guard !state.finished else { return [] }
            state.finished = true
            state.members = []
            defer { state.watchers = [:] }
            return Array(state.watchers.values)
        }
        for watcher in watchers {
            watcher.yield([])
            watcher.finish()
        }
        recheck()
        messageInbox.finish()
        datagramInbox.finish()
    }
}
