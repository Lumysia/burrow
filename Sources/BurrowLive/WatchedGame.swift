import BurrowCore
import Foundation
import Synchronization

final class WatchedGame: WatchedShare {
    private struct State {
        var route: ShareRoute?
        var order = PictureOrder()
        var pace = AskPace()
        var inputs: UInt32 = 0
        var recent: [Data] = []
        var away: Task<Void, Never>?
    }

    let sharer: PeerDevice
    private let patience: Duration
    let pictures: AsyncStream<GamePicture>
    let sounds: AsyncStream<GameSound>
    private let pad = Newest(false)
    private let picture: AsyncStream<GamePicture>.Continuation
    private let sound: AsyncStream<GameSound>.Continuation
    private let state = Mutex(State())
    private let onStop: @Sendable (WatchedGame) -> Void

    init(_ sharer: PeerDevice, patience: Duration, onStop: @escaping @Sendable (WatchedGame) -> Void) {
        self.sharer = sharer
        self.patience = patience
        self.onStop = onStop
        (pictures, picture) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(32))
        (sounds, sound) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    var hasPad: AsyncStream<Bool> { pad.updates }

    func sendInput(_ bytes: Data) {
        guard pad.value, bytes.count <= Limits.padStateBytes else { return }
        state.withLock { state in
            state.inputs &+= 1
            state.recent = [bytes] + state.recent.prefix(PadStates.count - 1)
            guard let route = state.route else { return }
            try? route.line.channel.sendDatagram(PadStates(number: state.inputs, newestFirst: state.recent).datagram(to: route.slot))
        }
    }

    func askForWholePicture() {
        state.withLock { ask(&$0) }
    }

    func stop() {
        state.withLock { $0.route }?.post(.watch(false))
        onStop(self)
        end()
    }

    func end() {
        state.withLock { state in
            state.route = nil
            state.away?.cancel()
        }
        pad.finish(with: false)
        picture.finish()
        sound.finish()
    }

    func reach(_ route: ShareRoute?) {
        state.withLock { state in
            let isNew = route.map { $0.line !== state.route?.line || $0.slot != state.route?.slot } ?? false
            state.route = route
            if isNew { route?.post(.watch(true)) }
            guard route == nil else {
                state.away?.cancel()
                state.away = nil
                return
            }
            if state.away == nil { state.away = endWhenAway() }
        }
    }

    private func endWhenAway() -> Task<Void, Never> {
        Task { [weak self, patience] in
            guard (try? await Task.sleep(for: patience)) != nil else { return }
            self?.stop()
        }
    }

    func offered() {
        state.withLock { $0.route }?.post(.watch(true))
    }

    func setPad(_ hasPad: Bool) {
        pad.show(hasPad)
    }

    func take(_ new: GameSound) {
        sound.yield(new)
    }

    func take(_ frame: PictureFrame) {
        state.withLock { state in
            let (ready, isLost) = state.order.take(frame, at: .now)
            var isBehind = isLost
            for frame in ready {
                guard case .dropped = picture.yield(frame.picture) else { continue }
                state.order.lose()
                isBehind = true
            }
            if isBehind { ask(&state) }
        }
    }

    private func ask(_ state: inout State) {
        guard state.pace.allows(at: .now) else { return }
        state.route?.post(.refresh)
    }
}
