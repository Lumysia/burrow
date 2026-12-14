import BurrowCore
import BurrowSync
import Foundation

package struct HeldMark: Hashable, Sendable, Codable {
    package let scope: LogScope
    package let author: DeviceID
    package let heldBy: HeldBy

    package init(scope: LogScope, author: DeviceID, heldBy: HeldBy) {
        self.scope = scope
        self.author = author
        self.heldBy = heldBy
    }
}

package enum CarrierKinds {
    package static let held = KindDescriptor(name: "burrow.held", category: .record(.maximum, .own), maximumBytes: 1024, retention: .forever)

    package static let all = [held]
}

struct HeldMarks: Sendable {
    let me: PeerDevice
    let engine: SyncEngine
    let membership: any Membership

    func mark(_ draft: ParcelDraft, heldBy holder: HeldBy) async {
        let mine = Set(await membership.devices(in: .own(me.person)).map(\.peer.device))
        guard case .maximum(let current) = try? await engine.state(of: CarrierKinds.held.name) else { return }
        for (scope, authors) in draft.through where scope != .own(me.person) {
            for (author, sequence) in authors where mine.contains(author) {
                guard let key = try? Wire.encode(HeldMark(scope: scope, author: author, heldBy: holder)),
                      sequence > current[key] ?? 0
                else { continue }
                try? await engine.apply(.raise(key: key, to: sequence), to: CarrierKinds.held.name)
            }
        }
    }
}
