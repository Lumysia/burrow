import BurrowCore
import BurrowSync
import Foundation

extension People {
    package func handOver(to target: DeviceID) async throws(BurrowError) {
        let current = try keeperList()
        guard target != me.device, current.listing.device(target) != nil else { throw .notFound }
        guard let root else { throw .notAllowed }
        guard let receiving = await membership.sealingKey(of: PeerDevice(person: me.person, device: target)) else { throw .unreachable }
        let next = try root.list(after: current.signed, keeper: target, devices: current.listing.devices, at: now())
        guard let sealed = try? receiving.seal(root.seed, for: .keeperHandover, authenticating: try Self.handoverData(next.digest, receiving.digest)) else { throw .invalid }
        try await publish(next)
        try await learn(next)
        try await post(PeopleKinds.keeperHandover, HandoverNote.offered(list: next.digest, recipient: receiving.digest, sealed: sealed), in: .own(me.person))
        hub.publish(.devicesChanged)
    }

    package func takeOver(with phrase: RecoveryPhrase) async throws(BurrowError) {
        let root = RootKey(phrase)
        guard root.person == me.person, let current = try book.current(of: me.person), let listing = current.listing else { throw .notAllowed }
        try keep(root)
        guard listing.keeper != me.device else { return try await publishCurrent() }
        try await sign(keeper: me.device, devices: listing.devices.filter { $0.id != listing.keeper }, after: current)
    }

    func takeHandover(_ note: HandoverNote, _ message: LoggedMessage) async {
        switch note {
        case .offered(let list, let recipient, let sealed):
            guard message.scope == .own(me.person), root == nil,
                  (try? book.listing(of: me.person, withID: list))?.keeper == me.device,
                  let opening = try? opening.key(for: recipient),
                  let data = try? Self.handoverData(list, recipient),
                  let seed = try? opening.open(sealed, for: .keeperHandover, authenticating: data),
                  let root = try? RootKey(seed: seed), root.person == me.person,
                  (try? keep(root)) != nil
            else { return }
            try? await publishCurrent()
            try? await post(PeopleKinds.keeperHandover, HandoverNote.received(list: list), in: .own(me.person))
            await showDevices()
        case .received(let list):
            guard root != nil, message.scope == .own(me.person),
                  let named = try? book.listing(of: me.person, withID: list), named.keeper == message.dot.device, named.keeper != me.device
            else { return }
            try? secrets.deleting(LocalPerson.rootSecret)
            root = nil
        }
    }

    func keep(_ root: RootKey) throws(BurrowError) {
        try secrets.writing(root.seed, as: LocalPerson.rootSecret)
        self.root = root
    }

    static func handoverData(_ list: Digest, _ recipient: Digest) throws(BurrowError) -> Data {
        guard let data = try? Wire.encode([list, recipient]) else { throw .invalid }
        return data
    }
}
