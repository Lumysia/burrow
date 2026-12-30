import BurrowCore
import Foundation
import Synchronization

final class ShareDesk: Sendable {
    private struct State {
        var present: Set<PeerDevice> = []
        var routes: [PeerDevice: ShareRoute] = [:]
        var offers: [GameShare] = []
        var watched: [PeerDevice: WatchedGame] = [:]
        var mine: SharedGame?
        var isClosed = false
    }

    static let patience: Duration = .seconds(30)

    private let patience: Duration
    private let blocks: @Sendable (PeerDevice) -> Bool
    private let offers = Newest<[GameShare]>([])
    private let state = Mutex(State())

    init(patience: Duration = patience, blocks: @escaping @Sendable (PeerDevice) -> Bool) {
        self.patience = patience
        self.blocks = blocks
    }

    var shares: AsyncStream<[GameShare]> { offers.updates }

    func share(_ details: Data) throws(BurrowError) -> SharedGame {
        guard details.count <= Limits.shareDetailsBytes else { throw .tooLarge(limit: Limits.shareDetailsBytes) }
        let game = SharedGame(details: details) { [weak self] game in
            self?.state.withLock { if $0.mine === game { $0.mine = nil } }
        }
        try state.withLock { state throws(BurrowError) in
            guard !state.isClosed else { throw .notAllowed }
            state.mine?.end()
            state.mine = game
            game.reach(state.routes, present: state.present)
        }
        return game
    }

    func watch(_ sharer: PeerDevice) -> WatchedGame {
        let game = WatchedGame(sharer, patience: patience) { [weak self] game in
            self?.state.withLock { if $0.watched[game.sharer] === game { $0.watched[game.sharer] = nil } }
        }
        state.withLock { state in
            guard !state.isClosed else { return game.end() }
            state.watched.updateValue(game, forKey: sharer)?.end()
            game.reach(state.routes[sharer])
        }
        return game
    }

    func update(present: [PeerDevice], routes: [PeerDevice: ShareRoute]) {
        state.withLock { state in
            guard !state.isClosed else { return }
            state.present = Set(present.filter { !blocks($0) })
            state.routes = routes.filter { state.present.contains($0.key) }
            state.offers.removeAll { !state.present.contains($0.from) }
            offers.show(state.offers)
            state.mine?.reach(state.routes, present: state.present)
            for (sharer, game) in state.watched { game.reach(state.routes[sharer]) }
        }
    }

    func forget(_ peer: PeerDevice) {
        state.withLock { state in
            state.routes[peer] = nil
            state.offers.removeAll { $0.from == peer }
            state.mine?.reach(state.routes, present: state.present)
        }
    }

    func take(_ note: ShareNote, from peer: PeerDevice) {
        state.withLock { state in
            guard !state.isClosed else { return }
            guard state.present.contains(peer), !blocks(peer) else {
                if case .ended = note { state.watched.removeValue(forKey: peer)?.end() }
                return
            }
            switch note {
            case .offered(let details, let isHeld):
                guard details.count <= Limits.shareDetailsBytes else { return }
                let share = GameShare(from: peer, details: details, needsDirectPath: isHeld)
                if let index = state.offers.firstIndex(where: { $0.from == peer }) { state.offers[index] = share } else { state.offers.append(share) }
                offers.show(state.offers)
                if !isHeld { state.watched[peer]?.offered() }
            case .ended:
                state.offers.removeAll { $0.from == peer }
                offers.show(state.offers)
                state.watched.removeValue(forKey: peer)?.end()
            case .watch(true) where state.mine == nil: state.routes[peer]?.post(.ended)
            case .watch, .refresh: state.mine?.take(note, from: peer)
            case .pad(let hasPad): state.watched[peer]?.setPad(hasPad)
            }
        }
    }

    func take(datagram: Data, from peer: PeerDevice) {
        switch Track(of: datagram) {
        case .sound: if let sound = GameSound(datagram: datagram) { state.withLock { $0.watched[peer] }?.take(sound) }
        case .input: if let states = PadStates(datagram: datagram) { state.withLock { $0.mine }?.take(states, from: peer) }
        case .voice, .picture, nil: break
        }
    }

    func take(picture: Data, from peer: PeerDevice) {
        guard let game = state.withLock({ $0.watched[peer] }), let frame = PictureFrame(picture) else { return }
        game.take(frame)
    }

    func finish() {
        let (mine, watched) = state.withLock { state in
            state.isClosed = true
            defer { (state.mine, state.watched) = (nil, [:]) }
            return (state.mine, state.watched.values)
        }
        mine?.end()
        for game in watched { game.end() }
        offers.finish(with: [])
    }
}
