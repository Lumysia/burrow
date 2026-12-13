import BurrowCore
import BurrowSync
import Foundation
import Synchronization

package final class RecordReader: Sendable {
    private let engine = Mutex<SyncEngine?>(nil)

    package init() {}

    func attach(_ engine: SyncEngine) {
        self.engine.withLock { $0 = engine }
    }

    func perDevice(_ kind: KindDescriptor, in scope: LogScope, of person: PersonID) async -> [DeviceID: Data] {
        guard let engine = engine.withLock({ $0 }), case .record(let rule, _) = kind.category,
              case .perDevice(let values) = try? await engine.records(of: kind.name, rule: rule, in: scope, of: person)
        else { return [:] }
        return values
    }
}

package struct PeopleMembership: Membership {
    let me: PeerDevice
    let book: DeviceBook
    let ends: EndBook
    let opening: OpeningKeys
    let records: RecordReader
    let now: @Sendable () -> UInt64

    package func scopes() async -> [LogScope] {
        [.own(me.person)]
    }

    package func scopes(sharedWith person: PersonID) async -> [LogScope] {
        person == me.person ? await scopes() : []
    }

    package func scopes(for readers: Readers) async -> [LogScope] {
        [.own(me.person)]
    }

    package func devices(in scope: LogScope) async -> [ScopeDevice] {
        let people: [PersonID] = switch scope {
        case .own(let person): [person]
        case .pair(let first, let second): [first, second]
        case .group: []
        }
        return people.flatMap { person in
            ((try? book.devices(of: person)) ?? []).compactMap { known -> ScopeDevice? in
                let peer = PeerDevice(person: person, device: known.device.id)
                guard !known.isListed else { return ScopeDevice(peer: peer, verifyingKey: known.device.verifyingKey) }
                guard let through = try? ends.through(known.device.id, in: scope) else { return nil }
                return ScopeDevice(peer: peer, verifyingKey: known.device.verifyingKey, standing: .removed(through: through))
            }
        }
    }

    package func basis(of scope: LogScope) async -> Digest? {
        try? book.current(of: me.person)?.digest
    }

    package func sealingKey(of device: PeerDevice) async -> SealingKey? {
        let scope = device.person == me.person ? LogScope.own(me.person) : LogScope(.pair(device.person), me: me.person)
        guard (try? book.listing(of: device.person)?.device(device.device)) != nil,
              let bytes = await records.perDevice(PeopleKinds.receivingKey, in: scope, of: device.person)[device.device],
              let receiving = try? Wire.decode(ReceivingKey.self, from: bytes, limit: PeopleKinds.receivingKey.maximumBytes),
              receiving.isSealable(at: now())
        else { return nil }
        return receiving.key
    }

    package func openingKey(for id: Digest) async -> OpeningKey? {
        try? opening.key(for: id)
    }
}
