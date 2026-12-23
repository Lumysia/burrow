import BurrowCore
import BurrowNetwork
import Foundation
import Synchronization

package protocol GroupFinding: Sendable {
    func publishing() async -> [Data]
    func lookups(for person: PersonID) async -> [Data]
    func watch() async -> AsyncStream<Void>
}

package actor FriendAddresses: AddressBook {
    static let republish: Duration = .seconds(45 * 60)
    static let firstRetry: Duration = .seconds(5)
    static let pointerAge: UInt64 = 2 * 86_400_000
    static let pointersPerLink = 24

    let me: PeerDevice
    let boards: any FindingBoards
    let now: @Sendable () -> UInt64
    let trusted: Duration
    let lan: (any LocalNetwork)?
    private let keptAddresses: KeptAddresses?
    private var circle: Circle?
    private var groups: (any GroupFinding)?
    private var groupWatcher: Task<Void, Never>?
    private var groupSecrets: Set<Data> = []
    private var listener: Task<Void, Never>?
    private var known: [PeerDevice: Known] = [:]
    private var held: [Data: BoardPointer] = [:]
    private var kept: [PersonID?: [BoardPointer]] = [:]
    private var findingWatcher: Task<Void, Never>?
    private var publisher: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    private var current: DeviceAddress?
    private var source: (any AddressSource)?
    package nonisolated let learned: AsyncStream<PeerDevice>
    private let announceLearned: AsyncStream<PeerDevice>.Continuation

    struct Known {
        let address: DeviceAddress
        let sequence: Int64
        let learned: ContinuousClock.Instant?
    }

    package init(me: PeerDevice, boards: any FindingBoards, lan: (any LocalNetwork)? = nil, keeping keptAddresses: KeptAddresses? = nil, trusted: Duration = .seconds(300), now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.boards = boards
        self.lan = lan
        self.trusted = trusted
        self.keptAddresses = keptAddresses
        known = keptAddresses?.all().mapValues { Known(address: $0.address, sequence: $0.sequence, learned: nil) } ?? [:]
        self.now = now
        (learned, announceLearned) = AsyncStream.makeStream()
    }

    package func attach(_ circle: Circle) async {
        self.circle = circle
        let changes = await circle.watch()
        let findings = await circle.watchFindings()
        watcher = Task { [weak self] in
            for await _ in changes { await self?.publishAgain() }
        }
        findingWatcher = Task { [weak self] in
            for await _ in findings { await self?.readKept() }
        }
        if let found = lan?.found() {
            listener = Task { [weak self] in
                for await entry in found { await self?.heard(entry) }
            }
        }
    }

    package func attach(groups: any GroupFinding) async {
        self.groups = groups
        let changes = await groups.watch()
        groupWatcher = Task { [weak self] in
            for await _ in changes { await self?.groupsChanged() }
        }
    }

    private func groupsChanged() async {
        if Set(await groups?.publishing() ?? []) != groupSecrets { await publishAgain() }
    }

    private func heard(_ entry: LocalEntry) async {
        guard let locator = Base32.decode(entry.name), locator.count == 32 else { return }
        await take([BoardPointer(locator: locator, sequence: Int64(now()), value: entry.value)], from: nil)
    }

    package func publish(from source: any AddressSource) {
        self.source = source
        publisher?.cancel()
        publisher = Task { [weak self] in
            var address = source.address
            var putting: Task<Void, Never>?
            while !Task.isCancelled {
                if address.isDialable {
                    putting?.cancel()
                    putting = Task { [address] in await self?.publishUntilStored(address) }
                }
                address = await source.addressChanged(from: address, within: Self.republish)
            }
            putting?.cancel()
        }
    }

    package func close() {
        announceLearned.finish()
        publisher?.cancel()
        watcher?.cancel()
        findingWatcher?.cancel()
        listener?.cancel()
        groupWatcher?.cancel()
        publisher = nil
        watcher = nil
        findingWatcher = nil
        listener = nil
        groupWatcher = nil
    }

    package var thisAddress: DeviceAddress? { current }

    package func reachableAddress() async -> DeviceAddress? {
        await source?.reachable()
    }

    package nonisolated func addresses(of peer: PeerDevice) -> AsyncStream<DeviceAddress> {
        let (found, tell) = AsyncStream<DeviceAddress>.makeStream()
        Task {
            await lookUp(peer, telling: tell)
            tell.finish()
        }
        return found
    }

    private func lookUp(_ peer: PeerDevice, telling tell: AsyncStream<DeviceAddress>.Continuation) async {
        var told: DeviceAddress?
        func tellNewest() {
            guard let address = known[peer]?.address, address != told else { return }
            told = address
            tell.yield(address)
        }
        tellNewest()
        if let learned = known[peer]?.learned, ContinuousClock.now - learned < trusted { return }
        guard let circle else { return }
        let reach = await circle.reach(peer.person)
        if known[peer] == nil, let address = reach.addresses[peer.device] { learn(address, for: peer, sequence: 0, asked: peer) }
        tellNewest()
        let today = FindingSlot.day(at: now())
        let groupSlots = (await groups?.lookups(for: peer.person) ?? []).flatMap { secret in [today, today - 1].map { FindingSlot.group(secret, device: peer.device, day: $0) } }
        for await _ in read(slots(for: peer, reach) + groupSlots, for: peer) { tellNewest() }
    }

    private func read(_ slots: [FindingSlot], for peer: PeerDevice) -> AsyncStream<Void> {
        let (answers, answered) = AsyncStream<Void>.makeStream()
        Task { [boards] in
            await withTaskGroup(of: Void.self) { group in
                for slot in slots {
                    group.addTask {
                        for await records in boards.answers(slot.board) {
                            await self.take(records, at: slot, for: peer)
                            answered.yield()
                        }
                    }
                }
            }
            answered.finish()
        }
        return answers
    }

    private func take(_ records: [BoardRecord], at slot: FindingSlot, for peer: PeerDevice) {
        for record in records {
            guard let card = slot.open(record.value), card.device.person == peer.person else { continue }
            learn(card.address, for: card.device, sequence: record.sequence, asked: peer)
        }
    }

    package func cachedAddress(of peer: PeerDevice) -> DeviceAddress? {
        known[peer]?.address
    }

    package func learn(_ address: DeviceAddress, for peer: PeerDevice, sequence: Int64, asked: PeerDevice? = nil) {
        if let entry = known[peer], entry.sequence > sequence { return }
        let changed = known[peer]?.address != address
        known[peer] = Known(address: address, sequence: sequence, learned: .now)
        keptAddresses?.keep(address, of: peer, sequence: sequence)
        if changed, peer != asked { announceLearned.yield(peer) }
    }

    package func card(at slots: [FindingSlot]) async -> AddressCard? {
        for slot in slots {
            for record in await boards.get(slot.board) {
                guard let card = slot.open(record.value) else { continue }
                learn(card.address, for: card.device, sequence: record.sequence)
                return card
            }
        }
        return nil
    }

    package func publishAgain() async {
        if let current { await publish(current) }
    }

    private func publishUntilStored(_ address: DeviceAddress) async {
        var wait = Self.firstRetry
        while await !publish(address), !Task.isCancelled {
            try? await Task.sleep(for: wait)
            wait = min(wait * 2, Self.republish)
        }
    }

    @discardableResult
    private func publish(_ address: DeviceAddress) async -> Bool {
        current = address
        let sequence = Int64(now())
        var local: [LocalEntry] = []
        let stored = await withTaskGroup(of: Bool.self) { group in
            for (slot, salt) in await ownSlots() {
                guard let value = slot.seal(AddressCard(device: me, address: address, salt: salt)) else { continue }
                if salt == nil { held[slot.locator] = BoardPointer(locator: slot.locator, sequence: sequence, value: value) }
                if slot.isFinding { local.append(LocalEntry(name: Base32.encode(slot.locator), value: value)) }
                let boards = boards
                group.addTask { (try? await boards.put(value, sequence: sequence, at: slot.board)) != nil }
            }
            var stored = true
            for await taken in group { stored = stored && taken }
            return stored
        }
        await lan?.announce(local)
        await retire(groupSecrets.subtracting(await groups?.publishing() ?? []), sequence: sequence + 1)
        return stored
    }

    private func retire(_ secrets: Set<Data>, sequence: Int64) async {
        groupSecrets.subtract(secrets)
        let today = FindingSlot.day(at: now())
        let card = AddressCard(device: me, address: DeviceAddress(endpoint: Data(), relays: [], direct: []), salt: nil)
        for secret in secrets {
            for day in [today, today - 1] {
                guard let noise = FindingSlot(secret: Randomness.bytes(32)).seal(card) else { continue }
                try? await boards.put(noise, sequence: sequence, at: FindingSlot.group(secret, device: me.device, day: day).board)
            }
        }
    }

    private func ownSlots() async -> [(FindingSlot, Data?)] {
        guard let circle else { return [] }
        let state = circle.state
        let day = FindingSlot.day(at: now())
        var slots: [(FindingSlot, Data?)] = []
        if let finding = state.finding { slots.append((.finding(finding, device: me.device, day: day), nil)) }
        for ask in state.bonds.values.flatMap(\.asks.values) {
            slots.append((.reply(ask.reply, device: me.device, day: day), nil))
        }
        for invite in circle.openInvites() {
            slots.append((.door(Ticket(id: invite.id, secret: invite.terms.secret), day: day), nil))
        }
        if let recovery = await circle.people.recoverySecret() {
            slots.append((.recovery(recovery, day: day), nil))
        }
        let published = await groups?.publishing() ?? []
        groupSecrets.formUnion(published)
        slots += published.map { (.group($0, device: me.device, day: day), nil) }
        if state.findableByCode, let salt = state.codeSalt, let code = circle.code() {
            slots.append((.code(code, day: day), salt))
        }
        return slots
    }

    private func slots(for peer: PeerDevice, _ reach: Reach) -> [FindingSlot] {
        let today = FindingSlot.day(at: now())
        return [today, today - 1].flatMap { day in
            reach.findings.map { FindingSlot.finding($0, device: peer.device, day: day) }
                + reach.replies.map { FindingSlot.reply($0, device: peer.device, day: day) }
                + reach.ways.compactMap { way -> FindingSlot? in
                    switch way {
                    case .invite(let ticket): .door(ticket, day: day)
                    case .code(let salt): .code(FriendCode(person: peer.person, salt: salt), day: day)
                    case .restore: nil
                    }
                }
        }
    }

    package func pointers() -> [BoardPointer] {
        let oldest = Int64(now()) - Int64(Self.pointerAge)
        held = held.filter { $0.value.sequence > oldest }
        return Array(held.values.sorted { $0.sequence > $1.sequence }.prefix(Self.pointersPerLink))
    }

    package func take(_ pointers: [BoardPointer], from sender: PersonID?) async {
        kept[sender] = Array(((sender == nil ? kept[sender] ?? [] : []) + pointers.prefix(Self.pointersPerLink)).suffix(Self.pointersPerLink))
        await readKept()
    }

    private func readKept() async {
        guard let circle else { return }
        let wanted = await wantedSlots(circle)
        let friends = circle.state.friends.union([me.person])
        for (sender, pointers) in kept {
            if let sender, !friends.contains(sender) {
                kept[sender] = nil
            } else {
                kept[sender] = unread(pointers, wanted)
            }
        }
    }

    private func wantedSlots(_ circle: Circle) async -> [Data: (FindingSlot, PeerDevice)] {
        let today = FindingSlot.day(at: now())
        var wanted: [Data: (FindingSlot, PeerDevice)] = [:]
        for person in circle.state.friends.union([me.person]) {
            guard let finding = await circle.finding(of: person) else { continue }
            for device in (try? circle.people.book.listing(of: person))?.devices ?? [] where device.id != me.device {
                for day in [today, today - 1] {
                    let slot = FindingSlot.finding(finding, device: device.id, day: day)
                    wanted[slot.locator] = (slot, PeerDevice(person: person, device: device.id))
                }
            }
        }
        return wanted
    }

    private func unread(_ pointers: [BoardPointer], _ wanted: [Data: (FindingSlot, PeerDevice)]) -> [BoardPointer] {
        pointers.filter { pointer in
            guard let (slot, peer) = wanted[pointer.locator] else { return true }
            guard let card = slot.open(pointer.value), card.device == peer else { return false }
            learn(card.address, for: peer, sequence: pointer.sequence)
            if (held[pointer.locator]?.sequence ?? .min) < pointer.sequence { held[pointer.locator] = pointer }
            return false
        }
    }
}
