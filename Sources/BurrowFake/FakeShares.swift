import BurrowCore
import Foundation
import Synchronization

final class FakeShares: Sendable {
    private struct State {
        var present: [PeerDevice: Newest<[GameShare]>] = [:]
        var games: [PeerDevice: FakeShareLine] = [:]
        var watches: [FakeWatchedShare] = []
    }

    private let state = Mutex(State())

    func shares(for peer: PeerDevice) -> AsyncStream<[GameShare]> {
        state.withLock { state in
            let shown = state.present[peer] ?? Newest([])
            state.present[peer] = shown
            show(state)
            return shown.updates
        }
    }

    func share(_ details: Data, as peer: PeerDevice) throws(BurrowError) -> FakeShareLine {
        guard details.count <= Limits.shareDetailsBytes else { throw .tooLarge(limit: Limits.shareDetailsBytes) }
        end(peer)
        let line = FakeShareLine(peer: peer, details: details, shares: self)
        state.withLock { state in
            state.games[peer] = line
            show(state)
        }
        return line
    }

    func watch(_ sharer: PeerDevice, as peer: PeerDevice) -> FakeWatchedShare {
        let watch = FakeWatchedShare(viewer: peer, sharer: sharer, shares: self)
        for old in state.withLock({ $0.watches.filter { $0.viewer == peer && $0.sharer == sharer } }) { stop(old) }
        state.withLock { state in
            state.watches.append(watch)
            show(state)
            state.games[sharer]?.wish.yield(.wholePicture)
        }
        return watch
    }

    func leave(_ peer: PeerDevice) {
        end(peer)
        for watch in state.withLock({ $0.watches.filter { $0.viewer == peer } }) { stop(watch) }
        state.withLock { $0.present.removeValue(forKey: peer) }?.finish(with: [])
    }

    fileprivate func end(_ peer: PeerDevice) {
        guard let game = state.withLock({ $0.games.removeValue(forKey: peer) }) else { return }
        for watch in state.withLock({ $0.watches.filter { $0.sharer == peer } }) { stop(watch) }
        game.finish()
        state.withLock { show($0) }
    }

    fileprivate func stop(_ watch: FakeWatchedShare) {
        watch.finish()
        state.withLock { state in
            state.watches.removeAll { $0 === watch }
            show(state)
        }
    }

    fileprivate func watches(of peer: PeerDevice) -> [FakeWatchedShare] {
        state.withLock { $0.watches.filter { $0.sharer == peer } }
    }

    fileprivate func game(of peer: PeerDevice) -> FakeShareLine? {
        state.withLock { $0.games[peer] }
    }

    fileprivate func showViewers() {
        state.withLock { show($0) }
    }

    private func show(_ state: State) {
        let games = state.games.values.sorted { $0.peer.device < $1.peer.device }
        for (peer, shown) in state.present {
            shown.show(games.filter { $0.peer != peer }.map { GameShare(from: $0.peer, details: $0.details, needsDirectPath: false) })
        }
        for game in games {
            game.watching.show(state.watches.filter { $0.sharer == game.peer }.map { ShareViewer(peer: $0.viewer, hasPad: $0.pad.value) })
        }
    }
}

final class FakeShareLine: ShareLine {
    let peer: PeerDevice
    let details: Data
    let watching = Newest<[ShareViewer]>([])
    let wishes: AsyncStream<ShareWish>
    let inputs: AsyncStream<PadInput>
    let wish: AsyncStream<ShareWish>.Continuation
    let input: AsyncStream<PadInput>.Continuation
    private let shares: FakeShares

    init(peer: PeerDevice, details: Data, shares: FakeShares) {
        self.peer = peer
        self.details = details
        self.shares = shares
        (wishes, wish) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
        (inputs, input) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    var viewers: AsyncStream<[ShareViewer]> { watching.updates }

    func send(_ picture: GamePicture) {
        for watch in shares.watches(of: peer) { watch.picture.yield(picture) }
    }

    func send(_ sound: GameSound) {
        for watch in shares.watches(of: peer) { watch.sound.yield(sound) }
    }

    func setPad(_ viewer: PeerDevice, _ hasPad: Bool) {
        for watch in shares.watches(of: peer) where watch.viewer == viewer && watch.pad.value != hasPad {
            watch.pad.show(hasPad)
            if !hasPad { input.yield(PadInput(from: viewer, state: nil)) }
        }
        shares.showViewers()
    }

    func stop() {
        shares.end(peer)
    }

    func finish() {
        watching.finish(with: [])
        wish.finish()
        input.finish()
    }
}

final class FakeWatchedShare: WatchedShare {
    let viewer: PeerDevice
    let sharer: PeerDevice
    let pad = Newest(false)
    let pictures: AsyncStream<GamePicture>
    let sounds: AsyncStream<GameSound>
    let picture: AsyncStream<GamePicture>.Continuation
    let sound: AsyncStream<GameSound>.Continuation
    private let shares: FakeShares

    init(viewer: PeerDevice, sharer: PeerDevice, shares: FakeShares) {
        self.viewer = viewer
        self.sharer = sharer
        self.shares = shares
        (pictures, picture) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(32))
        (sounds, sound) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    var hasPad: AsyncStream<Bool> { pad.updates }

    func sendInput(_ state: Data) {
        guard pad.value, state.count <= Limits.padStateBytes else { return }
        shares.game(of: sharer)?.input.yield(PadInput(from: viewer, state: state))
    }

    func askForWholePicture() {
        shares.game(of: sharer)?.wish.yield(.wholePicture)
    }

    func stop() {
        shares.stop(self)
    }

    func finish() {
        pad.finish(with: false)
        picture.finish()
        sound.finish()
    }
}
