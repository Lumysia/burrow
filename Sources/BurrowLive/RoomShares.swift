import BurrowCore
import Foundation
import Synchronization

final class RoomShares: Sendable {
    struct Guest {
        let device: PeerDevice
        let line: MediaLine
    }

    private struct Relayed {
        let line: MediaLine
        var details: Data
        var isHeld: Bool
        var order = PictureOrder()
        var pace = AskPace()
        var watching: Set<UInt16> = []
        var outlets: [UInt16: ShareOutlet] = [:]
    }

    private struct State {
        var guests: [UInt16: Guest] = [:]
        var desk: ShareDesk?
        var relayed: [UInt16: Relayed] = [:]
    }

    private let state = Mutex(State())

    func update(_ guests: [UInt16: Guest], host: ShareDesk?) {
        state.withLock { state in
            let isNewHost = state.desk !== host
            (state.guests, state.desk) = (guests, host)
            state.relayed = state.relayed.filter { guests[$0.key]?.line === $0.value.line }
            for slot in state.relayed.keys { spread(slot, &state) }
            let devices = guests.values.map(\.device)
            let routes = guests.values.map { ($0.device, ShareRoute(line: $0.line, slot: RoomFrame.host)) }
            host?.update(present: devices, routes: Dictionary(routes) { _, last in last })
            guard isNewHost else { return }
            for (slot, share) in state.relayed { tellHost(.offered(details: share.details, held: share.isHeld), from: slot, state) }
        }
    }

    func take(_ note: ShareNote, for target: UInt16, from slot: UInt16) {
        state.withLock { state in
            guard let guest = state.guests[slot] else { return }
            switch note {
            case .offered(let details, let isHeld):
                guard details.count <= Limits.shareDetailsBytes else { return }
                var share = state.relayed[slot] ?? Relayed(line: guest.line, details: details, isHeld: isHeld)
                (share.details, share.isHeld) = (details, isHeld)
                for outlet in share.outlets.values { outlet.offer(details, isHeld: isHeld) }
                state.relayed[slot] = share
                spread(slot, &state)
                tellHost(note, from: slot, state)
            case .ended:
                for outlet in state.relayed.removeValue(forKey: slot)?.outlets.values.map(\.self) ?? [] { outlet.route.post(.ended) }
                tellHost(note, from: slot, state)
            case .watch(let isWatching):
                if isWatching { state.relayed[target]?.watching.insert(slot) } else { state.relayed[target]?.watching.remove(slot) }
                state.relayed[target]?.outlets[slot]?.setWatched(isWatching)
                pass(note, to: target, from: slot, state)
            case .refresh, .pad: pass(note, to: target, from: slot, state)
            }
        }
    }

    func take(datagram: Data, from slot: UInt16) {
        let (outlets, desk, guest, target) = state.withLock { state in
            (state.relayed[slot]?.outlets.values.map(\.self) ?? [], state.desk, state.guests[slot], state.guests[Track.slot(of: datagram)])
        }
        guard let guest else { return }
        switch Track(of: datagram) {
        case .sound where datagram.count <= GameSound.headerBytes + Limits.soundBytes:
            for outlet in outlets { outlet.send(datagram) }
            desk?.take(datagram: datagram, from: guest.device)
        case .input where Track.slot(of: datagram) == RoomFrame.host: desk?.take(datagram: datagram, from: guest.device)
        case .input: try? target?.line.channel.sendDatagram(Track.addressed(datagram, to: slot))
        case .sound, .voice, .picture, nil: break
        }
    }

    func take(picture: Data, from slot: UInt16) {
        guard let frame = PictureFrame(picture) else { return }
        let (ready, outlets, desk, device) = state.withLock { state -> ([PictureFrame], [ShareOutlet], ShareDesk?, PeerDevice?) in
            guard var share = state.relayed[slot], let guest = state.guests[slot] else { return ([], [], nil, nil) }
            let (ready, isLost) = share.order.take(frame, at: .now)
            if isLost, !share.watching.isEmpty, share.pace.allows(at: .now) {
                for watcher in share.watching { guest.line.post(.share(slot: watcher, note: .refresh)) }
            }
            state.relayed[slot] = share
            return (ready, Array(share.outlets.values), state.desk, guest.device)
        }
        for frame in ready {
            let bytes = frame.bytes
            for outlet in outlets { outlet.send(picture: bytes, isWhole: frame.picture.isWhole) }
        }
        if let device { desk?.take(picture: picture, from: device) }
    }

    private func spread(_ slot: UInt16, _ state: inout State) {
        guard var share = state.relayed[slot] else { return }
        share.outlets = share.outlets.filter { state.guests[$0.key]?.line === $0.value.route.line }
        share.watching.formIntersection(share.outlets.keys)
        for (watcher, guest) in state.guests where watcher != slot && share.outlets[watcher] == nil {
            let line = share.line
            share.outlets[watcher] = ShareOutlet(ShareRoute(line: guest.line, slot: slot), details: share.details, isHeld: share.isHeld) {
                line.post(.share(slot: watcher, note: .refresh))
            }
        }
        state.relayed[slot] = share
    }

    private func pass(_ note: ShareNote, to target: UInt16, from slot: UInt16, _ state: borrowing State) {
        guard target != RoomFrame.host else { return tellHost(note, from: slot, state) }
        state.guests[target]?.line.post(.share(slot: slot, note: note))
    }

    private func tellHost(_ note: ShareNote, from slot: UInt16, _ state: borrowing State) {
        guard let device = state.guests[slot]?.device else { return }
        state.desk?.take(note, from: device)
    }
}
