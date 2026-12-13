import BurrowCore
import BurrowSync
import Foundation

package actor People {
    package let me: PeerDevice
    let signer: SigningKey
    var root: RootKey?
    package nonisolated let book: DeviceBook
    let ends: EndBook
    let opening: OpeningKeys
    let engine: SyncEngine
    let membership: PeopleMembership
    let hub: EventHub
    package let devices: DeviceList
    let now: @Sendable () -> UInt64
    private var watchers: [Task<Void, Never>] = []

    package init(me: PeerDevice, signer: SigningKey, root: RootKey?, book: DeviceBook, ends: EndBook, opening: OpeningKeys, engine: SyncEngine, membership: PeopleMembership, hub: EventHub, devices: DeviceList, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.signer = signer
        self.root = root
        self.book = book
        self.ends = ends
        self.opening = opening
        self.engine = engine
        self.membership = membership
        self.hub = hub
        self.devices = devices
        self.now = now
        membership.records.attach(engine)
    }

    package func start() async throws(BurrowError) {
        try await engine.register(PeopleKinds.all)
        let messages = await engine.messages()
        let labels = engine.changes(of: PeopleKinds.deviceLabel.name)
        watchers = [
            Task { [weak self] in
                for await message in messages { await self?.take(message) }
            },
            Task { [weak self] in
                for await _ in labels { await self?.showDevices() }
            },
        ]
        try await upkeep()
        await showDevices()
    }

    package func close() {
        for watcher in watchers { watcher.cancel() }
        watchers = []
    }

    package func upkeep() async throws(BurrowError) {
        let time = now()
        if let fresh = try opening.renew(at: time) {
            try await engine.apply(.setOwn(try encoded(fresh)), to: PeopleKinds.receivingKey.name)
        }
        try opening.forgetOld(at: time)
    }

    package var isKeeper: Bool { root != nil }

    package func admits(_ peer: PeerDevice, signer key: VerifyingKey, credential: Data) async -> Bool {
        if let offered = SignedDeviceList.decode(credential), offered.verified()?.person == peer.person {
            _ = try? await learn(offered)
        }
        return (try? book.listing(of: peer.person)?.device(peer.device)?.verifyingKey) == key
    }

    @discardableResult
    package func learn(_ list: SignedDeviceList) async throws(BurrowError) -> Learned {
        let learned = try book.learn(list)
        switch learned {
        case .rejected, .unchanged:
            break
        case .conflicting(let person):
            hub.publish(.identityConflict(person))
        case .updated(let listing):
            try await freezeRemoved(of: listing.person)
            if listing.person == me.person { await showDevices() }
            await engine.membershipChanged()
        }
        return learned
    }

    package func add(_ device: ListedDevice) async throws(BurrowError) {
        let current = try keeperList()
        guard current.listing.device(device.id) == nil else { return }
        guard current.listing.devices.count < Limits.devices else { throw .full }
        try await sign(keeper: current.listing.keeper, devices: current.listing.devices + [device], after: current.signed)
    }

    package func remove(_ device: DeviceID) async throws(BurrowError) {
        let current = try keeperList()
        guard current.listing.device(device) != nil else { throw .notFound }
        guard device != current.listing.keeper else { throw .notAllowed }
        try await sign(keeper: current.listing.keeper, devices: current.listing.devices.filter { $0.id != device }, after: current.signed)
    }

    package func rename(_ device: DeviceID, to name: String, color: String?) async throws(BurrowError) {
        guard try book.listing(of: me.person)?.device(device) != nil else { throw .notFound }
        try await engine.apply(.set(key: device.bytes, value: try encoded(DeviceLabel(name: name, color: color))), to: PeopleKinds.deviceLabel.name)
        await showDevices()
    }

    private func keeperList() throws(BurrowError) -> (signed: SignedDeviceList, listing: DeviceListing) {
        guard root != nil, let signed = try book.current(of: me.person), let listing = signed.listing, listing.keeper == me.device else { throw .notAllowed }
        guard try !book.isConflicting(me.person) else { throw .notAllowed }
        return (signed, listing)
    }

    private func sign(keeper: DeviceID, devices: [ListedDevice], after current: SignedDeviceList) async throws(BurrowError) {
        guard let root else { throw .notAllowed }
        let next = try root.list(after: current, keeper: keeper, devices: devices, at: now())
        try await publish(next)
        switch try await learn(next) {
        case .updated, .unchanged: break
        case .rejected, .conflicting: throw .invalid
        }
        hub.publish(.devicesChanged)
    }

    package func publish(_ list: SignedDeviceList) async throws(BurrowError) {
        for scope in await membership.scopes() {
            try await post(PeopleKinds.deviceList, list, in: scope)
        }
    }

    private func freezeRemoved(of person: PersonID) async throws(BurrowError) {
        let removed = try book.devices(of: person).filter { !$0.isListed }.map(\.device.id)
        guard !removed.isEmpty else { return }
        let scopes = await membership.scopes(sharedWith: person)
        for device in removed {
            let positions = try await engine.positions(of: device)
            for scope in scopes {
                let before = try ends.end(device, in: scope).freeze
                try ends.freeze(device, in: scope, at: positions[scope] ?? 0)
                if before == nil, person == me.person, isKeeper {
                    try await post(PeopleKinds.deviceEnd, DeviceEnd(person: person, device: device, through: positions[scope] ?? 0), in: scope)
                }
                try await claimHeld(device, of: person, in: scope)
            }
        }
    }

    private func take(_ message: LoggedMessage) async {
        let kind = message.payload.kind
        if kind == PeopleKinds.deviceList.name {
            if let list = try? Wire.decode(SignedDeviceList.self, from: message.payload.bytes, limit: SignedDeviceList.maximumBytes) {
                _ = try? await learn(list)
            }
            return
        }
        guard kind == PeopleKinds.deviceEnd.name || kind == PeopleKinds.deviceHeld.name,
              let end = try? Wire.decode(DeviceEnd.self, from: message.payload.bytes, limit: PeopleKinds.deviceEnd.maximumBytes)
        else { return }
        if kind == PeopleKinds.deviceEnd.name {
            await takeEnd(end, message)
        } else {
            await takeHeld(end, message)
        }
    }

    private func takeEnd(_ end: DeviceEnd, _ message: LoggedMessage) async {
        guard let basis = message.basis,
              let listing = try? book.listing(of: end.person, withID: basis),
              listing.keeper == message.dot.device, listing.device(end.device) == nil,
              (try? book.devices(of: end.person).contains { $0.device.id == end.device }) == true,
              (try? ends.raiseNote(end.device, in: message.scope, to: end.through)) == true
        else { return }
        try? await claimHeld(end.device, of: end.person, in: message.scope)
        await engine.membershipChanged()
    }

    private func claimHeld(_ device: DeviceID, of person: PersonID, in scope: LogScope) async throws(BurrowError) {
        guard let claimed = try ends.claim(device, in: scope) else { return }
        try await post(PeopleKinds.deviceHeld, DeviceEnd(person: person, device: device, through: claimed), in: scope)
    }

    private func takeHeld(_ held: DeviceEnd, _ message: LoggedMessage) async {
        guard held.person == me.person, isKeeper,
              let current = try? ends.end(held.device, in: message.scope), held.through > max(current.note ?? 0, current.freeze ?? 0),
              await membership.devices(in: message.scope).contains(where: { $0.peer.device == message.dot.device && $0.isActive })
        else { return }
        try? await post(PeopleKinds.deviceEnd, held, in: message.scope)
    }

    private func post(_ kind: KindDescriptor, _ value: some Encodable, in scope: LogScope) async throws(BurrowError) {
        guard case .message(let version) = kind.category else { return }
        _ = try await engine.append(AppPayload(kind: kind.name, version: version, bytes: try encoded(value)), to: scope)
    }

    package func showDevices() async {
        guard let listing = try? book.listing(of: me.person) else { return }
        let labels: [Data: Data]
        if case .latest(let values) = try? await engine.state(of: PeopleKinds.deviceLabel.name) { labels = values } else { labels = [:] }
        let rows = listing.devices.map { device in
            let label = labels[device.id.bytes].flatMap { try? Wire.decode(DeviceLabel.self, from: $0, limit: PeopleKinds.deviceLabel.maximumBytes) }
            return Device(id: device.id, name: label?.name ?? "", color: label?.color, isThisDevice: device.id == me.device, isKeeper: device.id == listing.keeper)
        }
        let list = devices
        await MainActor.run { list.update(rows) }
        hub.publish(.devicesChanged)
    }

    private func encoded(_ value: some Encodable) throws(BurrowError) -> Data {
        guard let bytes = try? Wire.encode(value) else { throw .invalid }
        return bytes
    }
}
