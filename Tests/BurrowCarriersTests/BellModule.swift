@testable import BurrowCarriers
import BurrowCore
import BurrowPeople
import BurrowSync
import BurrowTestWorld
import Foundation
import Synchronization

struct BellModule: ChatHolder {
    static let schemas = ChatModule.schemas

    let chat: ChatModule
    let time = HandTime()
    let doorbell: Doorbell
    let courier: Courier
    let ownRinger: OwnRinger
    let membership: PeopleMembership

    init(_ parts: NodeParts) async throws {
        chat = try await ChatModule(parts)
        membership = parts.membership
        doorbell = Doorbell(me: parts.local.peer, engine: parts.engine, membership: parts.membership, proxied: false, fence: .anyLocal, time: time.ringTime, now: parts.now)
        courier = Courier(me: parts.local.peer, engine: parts.engine, membership: parts.membership, carriers: [], doorbell: doorbell)
        ownRinger = OwnRinger(me: parts.local.peer, engine: parts.engine, store: parts.store, membership: parts.membership, doorbell: doorbell)
    }

    func start() async throws {
        try await chat.start()
        try await courier.start()
    }

    func close() async {
        await ownRinger.close()
        await courier.close()
        await chat.close()
    }
}

extension World.Node {
    var bells: BellModule { module as! BellModule }

    func say(_ content: MessageContent, in scope: Scope) async throws -> MessageID {
        try await chat.conversations.send(Draft(content), to: scope)
    }
}

final class HandTime: Sendable {
    private struct State {
        var held: ContinuousClock.Instant?
        var sleepers: [UUID: (until: ContinuousClock.Instant, wake: AsyncStream<Void>.Continuation)] = [:]
    }

    private let state = Mutex(State())

    var ringTime: RingTime {
        RingTime(now: { self.state.withLock(\.held) ?? .now }, sleep: { await self.sleep($0) })
    }

    var sleepers: Int { state.withLock(\.sleepers.count) }

    func hold() {
        state.withLock { $0.held = .now }
    }

    func advance(milliseconds: Int) {
        state.withLock { state in
            guard let now = state.held?.advanced(by: .milliseconds(milliseconds)) else { return }
            state.held = now
            for sleeper in state.sleepers.values where sleeper.until <= now { sleeper.wake.finish() }
            state.sleepers = state.sleepers.filter { $0.value.until > now }
        }
    }

    private func sleep(_ until: ContinuousClock.Instant) async {
        let (stream, wake) = AsyncStream.makeStream(of: Void.self)
        let id = UUID()
        let isHeld = state.withLock { state in
            guard let now = state.held else { return false }
            if Task.isCancelled || until <= now { wake.finish() } else { state.sleepers[id] = (until, wake) }
            return true
        }
        guard isHeld else { return await RingTime.real.sleep(until) }
        for await _ in stream {}
        state.withLock { $0.sleepers[id] = nil }
    }
}
