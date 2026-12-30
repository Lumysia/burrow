import BurrowCore
import Foundation
import Synchronization

final class SharedGame: ShareLine {
    static let release: Duration = .milliseconds(150)
    static let betweenWholes: Duration = .milliseconds(250)

    private struct Pad {
        var last: UInt32 = 0
        var heardAt = ContinuousClock.now
        var isReleased = true
    }

    private struct State {
        var viewers: [PeerDevice] = []
        var pads: [PeerDevice: Pad] = [:]
        var routes: [PeerDevice: ShareRoute] = [:]
        var outlets: [ObjectIdentifier: ShareOutlet] = [:]
        var number: UInt32 = 0
        var rate = ShareRate()
        var lastWhole: ContinuousClock.Instant?
        var nextWhole: Task<Void, Never>?
        var releasing: Task<Void, Never>?
        var isEnded = false
    }

    private let details: Data
    private let watching = Newest<[ShareViewer]>([])
    let wishes: AsyncStream<ShareWish>
    let inputs: AsyncStream<PadInput>
    private let wish: AsyncStream<ShareWish>.Continuation
    private let input: AsyncStream<PadInput>.Continuation
    private let state = Mutex(State())
    private let onStop: @Sendable (SharedGame) -> Void

    init(details: Data, onStop: @escaping @Sendable (SharedGame) -> Void) {
        self.details = details
        self.onStop = onStop
        (wishes, wish) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
        (inputs, input) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
        wish.yield(.bitrate(ShareRate.start))
    }

    var viewers: AsyncStream<[ShareViewer]> { watching.updates }

    func send(_ picture: GamePicture) {
        guard (1...PictureFrame.payloadLimit).contains(picture.bytes.count) else {
            for outlet in state.withLock({ Array($0.outlets.values) }) { outlet.skip() }
            return lost()
        }
        let (number, outlets, bits) = state.withLock { state in
            state.number &+= 1
            let bits = state.viewers.isEmpty ? nil : state.rate.sent(picture.bytes.count, at: .now)
            return (state.number, state.viewers.isEmpty ? [] : Array(state.outlets.values), bits)
        }
        guard !outlets.isEmpty else { return }
        let frame = PictureFrame(number: number, picture: picture).bytes
        for outlet in outlets { outlet.send(picture: frame, isWhole: picture.isWhole) }
        if let bits { wish.yield(.bitrate(bits)) }
    }

    func send(_ sound: GameSound) {
        guard sound.bytes.count <= Limits.soundBytes else { return }
        let datagram = sound.datagram
        for outlet in state.withLock({ Array($0.outlets.values) }) { outlet.send(datagram) }
    }

    func setPad(_ viewer: PeerDevice, _ hasPad: Bool) {
        state.withLock { state in
            guard !state.isEnded, state.viewers.contains(viewer), (state.pads[viewer] != nil) != hasPad else { return }
            if hasPad { state.pads[viewer] = Pad() } else { takePad(from: viewer, &state) }
            state.routes[viewer]?.post(.pad(hasPad))
            show(state)
            if state.releasing == nil { state.releasing = releaseWhenSilent() }
        }
    }

    func stop() {
        end()
        onStop(self)
    }

    func end() {
        state.withLock { state in
            guard !state.isEnded else { return }
            state.isEnded = true
            state.releasing?.cancel()
            state.nextWhole?.cancel()
            for viewer in state.viewers { takePad(from: viewer, &state) }
            for outlet in state.outlets.values { outlet.route.post(.ended) }
            state.outlets = [:]
        }
        watching.finish(with: [])
        wish.finish()
        input.finish()
    }

    func reach(_ routes: [PeerDevice: ShareRoute], present: Set<PeerDevice>) {
        state.withLock { state in
            guard !state.isEnded else { return }
            state.routes = routes
            let lines = Dictionary(routes.values.map { (ObjectIdentifier($0.line), $0) }) { first, _ in first }
            state.outlets = state.outlets.filter { lines[$0.key] != nil }
            for (line, route) in lines where state.outlets[line] == nil {
                state.outlets[line] = ShareOutlet(route, details: details, isHeld: false) { [weak self] in self?.lost() }
            }
            for viewer in state.viewers where !present.contains(viewer) { takePad(from: viewer, &state) }
            state.viewers.removeAll { !present.contains($0) }
            show(state)
        }
    }

    func take(_ note: ShareNote, from peer: PeerDevice) {
        switch note {
        case .watch(let isWatching): watch(peer, isWatching)
        case .refresh: if state.withLock({ $0.viewers.contains(peer) }) { lost() }
        case .offered, .ended, .pad: break
        }
    }

    func take(_ states: PadStates, from peer: PeerDevice) {
        state.withLock { state in
            guard !state.isEnded, var pad = state.pads[peer], states.number > pad.last else { return }
            let new = Int(min(states.number - pad.last, UInt32(states.newestFirst.count)))
            pad = Pad(last: states.number, isReleased: false)
            state.pads[peer] = pad
            for bytes in states.newestFirst.prefix(new).reversed() { input.yield(PadInput(from: peer, state: bytes)) }
        }
    }

    private func watch(_ peer: PeerDevice, _ isWatching: Bool) {
        state.withLock { state in
            guard !state.isEnded else { return }
            if isWatching {
                if !state.viewers.contains(peer) { state.viewers.append(peer) }
                if state.pads[peer] != nil {
                    state.pads[peer]?.last = 0
                    state.routes[peer]?.post(.pad(true))
                }
            } else {
                takePad(from: peer, &state)
                state.viewers.removeAll { $0 == peer }
            }
            show(state)
            if isWatching { wishWhole(&state) }
        }
    }

    private func lost() {
        state.withLock { state in
            guard !state.isEnded else { return }
            if let bits = state.rate.lost(at: .now) { wish.yield(.bitrate(bits)) }
            guard let last = state.lastWhole, last.duration(to: .now) < Self.betweenWholes else { return wishWhole(&state) }
            guard state.nextWhole == nil else { return }
            state.nextWhole = Task { [weak self] in
                guard (try? await Task.sleep(until: last + Self.betweenWholes)) != nil else { return }
                self?.state.withLock { self?.wishWhole(&$0) }
            }
        }
    }

    private func wishWhole(_ state: inout State) {
        guard !state.isEnded else { return }
        state.nextWhole?.cancel()
        state.nextWhole = nil
        state.lastWhole = .now
        wish.yield(.wholePicture)
    }

    private func takePad(from viewer: PeerDevice, _ state: inout State) {
        guard let pad = state.pads.removeValue(forKey: viewer), !pad.isReleased else { return }
        input.yield(PadInput(from: viewer, state: nil))
    }

    private func releaseWhenSilent() -> Task<Void, Never> {
        Task { [weak self] in
            while (try? await Task.sleep(for: Self.release / 3)) != nil { self?.releaseSilent() }
        }
    }

    private func releaseSilent() {
        state.withLock { state in
            for (viewer, pad) in state.pads where !pad.isReleased && pad.heardAt.duration(to: .now) > Self.release {
                state.pads[viewer]?.isReleased = true
                input.yield(PadInput(from: viewer, state: nil))
            }
        }
    }

    private func show(_ state: State) {
        let lines = Set(state.viewers.compactMap { state.routes[$0].map { ObjectIdentifier($0.line) } })
        for (line, outlet) in state.outlets { outlet.setWatched(lines.contains(line)) }
        watching.show(state.viewers.map { ShareViewer(peer: $0, hasPad: state.pads[$0] != nil) })
    }
}
