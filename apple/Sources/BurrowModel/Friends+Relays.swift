import Foundation
import BurrowKit

public enum RelayAdded: Equatable, Sendable {
    case added
    case notAnAddress
    case already
    case unreachable(String)
}

extension Friends {
    public func addRelay(_ text: String, _ kind: Relays.Kind, anyway: Bool = false) async -> RelayAdded {
        guard let url = Relays.address(text, kind) else { return .notAnAddress }
        if relays.contains(url, kind) { return .already }
        if !anyway, let burrow {
            let probe = switch kind {
            case .relay: await burrow.probeRelay(url: url)
            case .board: await burrow.probeBoard(url: url)
            case .pkarr: await burrow.probePkarrRelay(url: url)
            }
            if !probe.reached { return .unreachable(probe.note) }
        }
        relays.set(relays.list(kind) + [url], kind)
        await applyRelays()
        return .added
    }

    public func removeRelay(_ url: String, _ kind: Relays.Kind) async {
        guard relays.canRemove(kind) else { return }
        relays.set(relays.list(kind).filter { !Relays.same($0, url) }, kind)
        await applyRelays()
    }

    public func restoreRelays(_ kind: Relays.Kind) async {
        relays.set(relays.defaults(kind), kind)
        await applyRelays()
    }

    private func applyRelays() async {
        guard let burrow else { return }
        await work { try await burrow.setNetwork(relays: self.relays.list(.relay), nostr: self.relays.list(.board), pkarr: self.relays.list(.pkarr)) }
    }
}
