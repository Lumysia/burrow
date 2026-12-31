import BurrowCore
import BurrowSync
import Foundation

package actor People {
    package let me: PeerDevice
    package nonisolated let signer: SigningKey
    var root: RootKey?
    let secrets: any SecretStore
    package nonisolated let book: DeviceBook
    package nonisolated let ends: EndBook
    let opening: OpeningKeys
    let engine: SyncEngine
    let membership: PeopleMembership
    let hub: EventHub
    package let devices: DeviceList
    let now: @Sendable () -> UInt64
    private var watchers: [Task<Void, Never>] = []

    var pendingLinks: [Data: [CheckedContinuation<Bool, Never>]] = [:]
    var asked: [Data: DeviceID] = [:]
    var linkPeers: [PeerDevice: Digest] = [:]
    var listChanging = false
    var listTurns: [CheckedContinuation<Void, Never>] = []
    private(set) var leaveWait: Duration = .seconds(10)
    var presented: [PersonID: Digest] = [:]
    var reportedForks: Set<DeviceID> = []
    private var presences: [DeviceID: Presence] = [:]

    package init(person: LocalPerson, secrets: any SecretStore, book: DeviceBook, ends: EndBook, opening: OpeningKeys, engine: SyncEngine, membership: PeopleMembership, hub: EventHub, devices: DeviceList, now: @escaping @Sendable () -> UInt64) {
        me = person.peer
        signer = person.signer
        root = person.root
        self.secrets = secrets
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
        let forks = await engine.forks()
        let labels = engine.changes(of: PeopleKinds.deviceLabel.name)
        let profiles = engine.changes(of: PeopleKinds.profile.name)
        watchers = [
            Task { [weak self] in
                for await message in messages { await self?.take(message) }
            },
            Task { [weak self] in
                for await _ in forks { try? await self?.reportForks() }
            },
            Task { [weak self] in
                for await _ in labels { await self?.showDevices() }
            },
            Task { [hub, me] in
                for await _ in profiles { hub.publish(.profileChanged(me.person)) }
            },
        ]
        try await upkeep()
        try await publishCurrent()
        await showDevices()
    }

    package func close() {
        for watcher in watchers { watcher.cancel() }
        watchers = []
    }

    package func upkeep() async throws(BurrowError) {
        let time = now()
        if let fresh = try opening.renew(at: time) {
            try await engine.apply(.setOwn(try Wire.encode(fresh)), to: PeopleKinds.receivingKey.name)
        }
        try opening.forgetOld(at: time)
        try await offerPendingHandover()
        try await freezeRemoved(of: me.person)
        try await reportForks()
    }

    private func reportForks() async throws(BurrowError) {
        let forks = try await engine.forkedLogs().map(\.1)
        let own = try book.listing(of: me.person)?.devices.map(\.id) ?? []
        await MainActor.run { [devices] in devices.update(forked: Set(own).intersection(forks)) }
        for author in forks {
            guard !reportedForks.contains(author), let owner = try book.owner(of: author) else { continue }
            reportedForks.insert(author)
            hub.publish(.deviceForked(PeerDevice(person: owner, device: author)))
        }
    }

    package var isKeeper: Bool {
        root != nil && (try? book.listing(of: me.person)?.keeper) == me.device
    }

    package func admits(_ peer: PeerDevice, signer key: VerifyingKey, credential: Data) async -> Bool {
        if linkPeers[peer] == key.digest { return true }
        if membership.circle.refuses(peer.person) { return false }
        if let offered = SignedDeviceList.decode(credential), offered.verified()?.person == peer.person {
            presented[peer.person] = offered.digest
            let before = try? book.current(of: peer.person)
            if let learned = try? book.learn(offered) {
                if before == nil { await forgetStrangers() }
                Task { try? await self.settle(learned, after: before) }
            }
        }
        return (try? book.listing(of: peer.person)?.device(peer.device)?.verifyingKey) == key
    }

    func forgetStrangers() async {
        guard let authors = try? await engine.authors() else { return }
        try? book.forgetStrangers(except: membership.acquaintances, authors: authors)
        presented = presented.filter { (try? book.isKnown($0.key)) ?? true }
    }

    @discardableResult
    package func learn(_ list: SignedDeviceList) async throws(BurrowError) -> Learned {
        let before = list.verified().flatMap { try? book.current(of: $0.person) }
        let learned = try book.learn(list)
        try await settle(learned, after: before)
        return learned
    }

    private func settle(_ learned: Learned, after before: SignedDeviceList?) async throws(BurrowError) {
        switch learned {
        case .rejected, .unchanged:
            break
        case .conflicting(let person):
            hub.publish(.identityConflict(person))
        case .updated(let listing):
            if listing.person != me.person, let before, let previous = before.listing, previous.chain != listing.chain {
                for scope in await membership.scopes(sharedWith: listing.person) { try await post(PeopleKinds.deviceList, before, in: scope) }
            }
            try await freezeRemoved(of: listing.person)
            if listing.person == me.person {
                await showDevices()
                try await reportForks()
            }
            settleLinks()
            await engine.membershipChanged()
        case .recorded(let person):
            try await freezeRemoved(of: person)
            await engine.membershipChanged()
        }
    }

    package func add(_ device: ListedDevice) async throws(BurrowError) {
        try await changingList { () async throws(BurrowError) -> Void in
            let current = try keeperList()
            guard current.listing.device(device.id) == nil else { return }
            guard current.listing.devices.count < Limits.devices else { throw .full }
            try await sign(keeper: current.listing.keeper, devices: current.listing.devices + [device], after: current.signed)
        }
    }

    package func remove(_ device: DeviceID) async throws(BurrowError) {
        try await changingList { () async throws(BurrowError) -> Void in
            let current = try keeperList()
            guard current.listing.device(device) != nil else { throw .notFound }
            guard device != current.listing.keeper else { throw .notAllowed }
            try await sign(keeper: current.listing.keeper, devices: current.listing.devices.filter { $0.id != device }, after: current.signed)
        }
    }

    package func rename(_ device: DeviceID, to name: String, color: String?) async throws(BurrowError) {
        guard try book.listing(of: me.person)?.device(device) != nil else { throw .notFound }
        try await engine.apply(.set(key: device.bytes, value: try Wire.encode(DeviceLabel(name: name, color: color))), to: PeopleKinds.deviceLabel.name)
        await showDevices()
    }

    func changingList<T>(_ body: () async throws(BurrowError) -> T) async throws(BurrowError) -> T {
        if listChanging {
            await withCheckedContinuation { listTurns.append($0) }
        } else {
            listChanging = true
        }
        defer {
            if listTurns.isEmpty { listChanging = false } else { listTurns.removeFirst().resume() }
        }
        return try await body()
    }

    func keeperList() throws(BurrowError) -> (signed: SignedDeviceList, listing: DeviceListing) {
        guard root != nil, let signed = try book.current(of: me.person), let listing = signed.listing, listing.keeper == me.device else { throw .notAllowed }
        guard try !book.isConflicting(me.person) else { throw .notAllowed }
        return (signed, listing)
    }

    func sign(keeper: DeviceID, devices: [ListedDevice], after current: SignedDeviceList, by root: RootKey? = nil) async throws(BurrowError) {
        guard let root = root ?? self.root else { throw .notAllowed }
        let next = try root.list(after: current, keeper: keeper, devices: devices, at: now())
        try await publish(next)
        switch try await learn(next) {
        case .updated, .unchanged, .recorded: break
        case .rejected, .conflicting: throw .invalid
        }
        hub.publish(.devicesChanged)
    }

    package func publish(_ list: SignedDeviceList) async throws(BurrowError) {
        for scope in await membership.scopes() {
            try await post(PeopleKinds.deviceList, list, in: scope)
        }
        try book.setPublished(list.digest)
    }

    func publishCurrent() async throws(BurrowError) {
        guard isKeeper, let current = try book.current(of: me.person), try book.published() != current.digest else { return }
        try await publish(current)
    }

    func freezeRemoved(of person: PersonID) async throws(BurrowError) {
        let removed = try book.devices(of: person).filter { !$0.isListed }.map(\.device.id)
        guard !removed.isEmpty else { return }
        let scopes = await membership.scopes(sharedWith: person)
        for device in removed {
            let positions = try await engine.positions(of: device)
            for scope in scopes {
                let position = positions[scope] ?? 0
                if person == me.person, isKeeper, try ends.end(device, in: scope).freeze == nil {
                    try await postEnd(of: device, at: try await engine.ends(of: [device], in: scope).first, freezing: position, in: scope)
                } else {
                    try ends.freeze(device, in: scope, at: position)
                }
                try await claimHeld(device, of: person, in: scope)
            }
        }
    }

    private func postEnd(of device: DeviceID, at end: LogEnd?, freezing position: UInt64? = nil, in scope: LogScope) async throws(BurrowError) {
        let note = try payload(PeopleKinds.deviceEnd, DeviceEnd(person: me.person, device: device, end: end))
        _ = try await engine.commit([Post(note, to: scope)]) { db in
            if let position { try EndBook.freeze(device, in: scope, at: position, db) }
            try EndBook.raiseNote(device, in: scope, to: end, db)
        }
    }

    private func take(_ message: LoggedMessage) async {
        let payload = message.payload
        switch payload.kind {
        case PeopleKinds.deviceList.name:
            if let list = Self.decoded(SignedDeviceList.self, payload, PeopleKinds.deviceList) { _ = try? await learn(list) }
        case PeopleKinds.deviceEnd.name:
            if let end = Self.decoded(DeviceEnd.self, payload, PeopleKinds.deviceEnd) { await takeEnd(end, message) }
        case PeopleKinds.deviceHeld.name:
            if let held = Self.decoded(DeviceHeld.self, payload, PeopleKinds.deviceHeld) { await takeHeld(held, message) }
        case PeopleKinds.deviceRequest.name:
            if let note = Self.decoded(DeviceRequestNote.self, payload, PeopleKinds.deviceRequest) { await takeRequest(note, message) }
        case PeopleKinds.rootChange.name:
            if let change = Self.decoded(SignedRootChange.self, payload, PeopleKinds.rootChange) { await takeRootChange(change, message) }
        case PeopleKinds.keeperHandover.name:
            if let note = Self.decoded(HandoverNote.self, payload, PeopleKinds.keeperHandover) { await takeHandover(note, message) }
        default:
            break
        }
    }

    static func decoded<Value: Decodable>(_ type: Value.Type, _ payload: AppPayload, _ kind: KindDescriptor) -> Value? {
        try? Wire.decode(type, from: payload.bytes, limit: kind.maximumBytes)
    }

    private func takeEnd(_ end: DeviceEnd, _ message: LoggedMessage) async {
        guard let basis = message.basis,
              let listing = try? book.listing(of: end.person, withID: basis),
              listing.keeper == message.dot.device, listing.device(end.device) == nil,
              (try? book.devices(of: end.person).contains { $0.device.id == end.device }) == true,
              end.end.map({ $0.device == end.device }) ?? true,
              (try? ends.raiseNote(end.device, in: message.scope, to: end.end)) == true
        else { return }
        try? await claimHeld(end.device, of: end.person, in: message.scope)
        await engine.membershipChanged()
    }

    private func claimHeld(_ device: DeviceID, of person: PersonID, in scope: LogScope) async throws(BurrowError) {
        guard let claimed = try ends.claim(device, in: scope), let last = try await engine.entry(claimed, by: device, in: scope) else { return }
        let held = DeviceHeld(person: person, last: last)
        guard try Wire.encode(held).count <= PeopleKinds.deviceHeld.maximumBytes else { return }
        try await post(PeopleKinds.deviceHeld, held, in: scope)
    }

    private func takeHeld(_ held: DeviceHeld, _ message: LoggedMessage) async {
        guard held.person == me.person, isKeeper, let last = held.last.decoded(), last.scope == message.scope,
              let current = try? ends.end(last.author, in: message.scope), last.sequence > max(current.note?.sequence ?? 0, current.freeze ?? 0)
        else { return }
        let devices = await membership.devices(in: message.scope)
        guard devices.contains(where: { $0.peer.device == message.dot.device && $0.isActive }),
              let removed = devices.first(where: { $0.peer == PeerDevice(person: me.person, device: last.author) && !$0.isActive }), held.last.isSigned(by: removed.verifyingKey)
        else { return }
        let end = LogEnd(device: last.author, sequence: last.sequence, head: held.last.digest)
        guard (try? await postEnd(of: last.author, at: end, in: message.scope)) != nil else { return }
        await engine.membershipChanged()
    }

    func post(_ kind: KindDescriptor, _ value: some Encodable, in scope: LogScope) async throws(BurrowError) {
        _ = try await engine.append(try payload(kind, value), to: scope)
    }

    func payload(_ kind: KindDescriptor, _ value: some Encodable) throws(BurrowError) -> AppPayload {
        guard case .message(let version, _) = kind.category else { throw .invalid }
        return AppPayload(kind: kind.name, version: version, bytes: try Wire.encode(value))
    }

    package func waitForKeeperOnLeaving(for limit: Duration) {
        leaveWait = limit
    }

    package func show(_ presences: [DeviceID: Presence]) async {
        guard presences != self.presences else { return }
        self.presences = presences
        await showDevices()
    }

    package func showDevices() async {
        guard let listing = try? book.listing(of: me.person) else { return }
        let labels: [Data: Data]
        if case .latest(let values) = try? await engine.state(of: PeopleKinds.deviceLabel.name) { labels = values } else { labels = [:] }
        let rows = listing.devices.map { device in
            let label = labels[device.id.bytes].flatMap { try? Wire.decode(DeviceLabel.self, from: $0, limit: PeopleKinds.deviceLabel.maximumBytes) }
            return Device(id: device.id, name: label?.name ?? "", color: label?.color, isThisDevice: device.id == me.device, isKeeper: device.id == listing.keeper, presence: presences[device.id] ?? .offline(lastSeen: nil))
        }
        let requests = (try? pendingRequests()) ?? []
        await MainActor.run { [devices] in
            devices.update(rows)
            devices.update(requests: requests)
        }
        hub.publish(.devicesChanged)
    }
}
