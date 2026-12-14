import BurrowCore
import Foundation
import Synchronization

final class RoomInbox: Sendable {
    private struct State {
        var blocked: Set<PeerDevice> = []
        var members: [RoomMember] = []
        var watchers: [UUID: AsyncStream<[RoomMember]>.Continuation] = [:]
        var finished = false
    }

    let messages: AsyncStream<RoomPacket>
    let datagrams: AsyncStream<RoomPacket>
    private let messageInbox: AsyncStream<RoomPacket>.Continuation
    private let datagramInbox: AsyncStream<RoomPacket>.Continuation
    private let state = Mutex(State())

    init() {
        (messages, messageInbox) = AsyncStream.makeStream()
        (datagrams, datagramInbox) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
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

    func deliver(_ packet: RoomPacket, datagram: Bool) {
        guard !state.withLock({ $0.blocked.contains(packet.from) }) else { return }
        if datagram { datagramInbox.yield(packet) } else { messageInbox.yield(packet) }
    }

    func block(_ member: PeerDevice) {
        _ = state.withLock { $0.blocked.insert(member) }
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
        messageInbox.finish()
        datagramInbox.finish()
    }
}
