import BurrowCore
import Foundation
import Synchronization

struct ShareRoute {
    let line: MediaLine
    let slot: UInt16

    func post(_ note: ShareNote) {
        line.post(.share(slot: slot, note: note))
    }
}

final class ShareOutlet: Sendable {
    static let patience: Duration = .milliseconds(250)
    static let inFlight = 16

    private struct State {
        var details: Data
        var isHeldBefore: Bool
        var isHeldHere: Bool
        var isWatched = false
        var isWaiting = true
        var pace = AskPace()
        var inFlight = 0
        var sent: UInt64 = 0
        var lastWhole: UInt64 = 0
        var following: Task<Void, Never>?

        var isHeld: Bool { isHeldBefore || isHeldHere }
    }

    private enum Step {
        case drop, ask, send(UInt64)
    }

    let route: ShareRoute
    private let ask: @Sendable () -> Void
    private let state: Mutex<State>

    init(_ route: ShareRoute, details: Data, isHeld: Bool, ask: @escaping @Sendable () -> Void) {
        self.route = route
        self.ask = ask
        let isHeldHere = route.line.isOnSharedRelay
        state = Mutex(State(details: details, isHeldBefore: isHeld, isHeldHere: isHeldHere.value))
        change { _ in }
        let updates = isHeldHere.updates
        let following = Task { [weak self] in
            for await isHeld in updates { self?.setHeldHere(isHeld) }
        }
        state.withLock { $0.following = following }
    }

    deinit {
        state.withLock { $0.following }?.cancel()
    }

    func offer(_ details: Data, isHeld: Bool) {
        change { ($0.details, $0.isHeldBefore) = (details, isHeld) }
    }

    func setWatched(_ isWatched: Bool) {
        state.withLock { state in
            guard state.isWatched != isWatched else { return }
            state.isWatched = isWatched
            state.isWaiting = true
            state.pace = AskPace(askedAt: .now)
        }
    }

    func skip() {
        state.withLock { $0.isWaiting = true }
    }

    func send(_ datagram: Data) {
        guard state.withLock({ $0.isWatched && !$0.isHeld }) else { return }
        try? route.line.channel.sendDatagram(Track.addressed(datagram, to: route.slot))
    }

    func send(picture: Data, isWhole: Bool) {
        switch step(isWhole: isWhole) {
        case .drop: break
        case .ask: ask()
        case .send(let number):
            let channel = route.line.channel
            let addressed = Track.addressed(picture, to: route.slot)
            Task {
                let limit = Self.patience + (channel.load?.roundTrip ?? .zero)
                let hasArrived = (try? await channel.sendFrame(addressed, within: limit)) ?? false
                if settle(number, hasArrived: hasArrived) { ask() }
            }
        }
    }

    private func step(isWhole: Bool) -> Step {
        state.withLock { state in
            guard state.isWatched, !state.isHeld else { return .drop }
            guard state.inFlight < Self.inFlight, isWhole || !state.isWaiting else {
                state.isWaiting = true
                return state.pace.allows(at: .now) ? .ask : .drop
            }
            state.inFlight += 1
            state.sent += 1
            if isWhole { (state.isWaiting, state.lastWhole) = (false, state.sent) }
            return .send(state.sent)
        }
    }

    private func settle(_ number: UInt64, hasArrived: Bool) -> Bool {
        state.withLock { state in
            state.inFlight -= 1
            guard !hasArrived, number >= state.lastWhole else { return false }
            state.isWaiting = true
            return state.isWatched && state.pace.allows(at: .now)
        }
    }

    private func setHeldHere(_ isHeld: Bool) {
        guard state.withLock({ $0.isHeldHere != isHeld }) else { return }
        change { state in
            state.isHeldHere = isHeld
            state.isWaiting = true
        }
    }

    private func change(_ body: (inout State) -> Void) {
        state.withLock { state in
            body(&state)
            route.post(.offered(details: state.details, held: state.isHeld))
        }
    }
}
