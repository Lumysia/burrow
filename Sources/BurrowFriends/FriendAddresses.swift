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
    static let cardsAtOnce = 8

    let me: PeerDevice
    let boards: any FindingBoards
    let now: @Sendable () -> UInt64
    let trusted: Duration
    let headStart: Duration
    let lan: (any LocalNetwork)?
    private let keptAddresses: KeptAddresses?
    private var circle: Circle?
    private var groups: (any GroupFinding)?
    private var groupWatcher: Task<Void, Never>?
    private var groupSecrets: Set<Data> = []
    private var listener: Task<Void, Never>?
    private var known: [PeerDevice: Known] = [:]
    private var held: [Data: BoardPointer] = [:]
    private var kept: [PersonID: [BoardPointer]] = [:]
    private var sighted: [LocalEntry] = []
    private var nearby: [PeerDevice: DeviceAddress] = [:]
    private var findingWatcher: Task<Void, Never>?
    private var publisher: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    private var current: DeviceAddress?
    private var lastSequence: Int64 = 0
    private var source: (any AddressSource)?
    package nonisolated let learned: AsyncStream<PeerDevice>
    private let announceLearned: AsyncStream<PeerDevice>.Continuation

    struct Known {
        let address: DeviceAddress
        let sequence: Int64
        let learned: ContinuousClock.Instant?
    }

    package init(me: PeerDevice, boards: any FindingBoards, lan: (any LocalNetwork)? = nil, keeping keptAddresses: KeptAddresses? = nil, trusted: Duration = .seconds(300), headStart: Duration = .seconds(2), now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.boards = boards
        self.lan = lan
        self.trusted = trusted
        self.headStart = headStart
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
            for await _ in findings {
                await self?.readKept()
                await self?.readSighted()
            }
        }
        if let sightings = await lan?.sightings() {
            listener = Task { [weak self] in
                for await entries in sightings { await self?.heard(entries) }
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

    private func heard(_ entries: [LocalEntry]) async {
        sighted = entries
        await readSighted()
    }

    private func readSighted() async {
        guard let circle else { return }
        let entries = sighted
        let wanted = entries.isEmpty ? [:] : await wantedSlots(circle)
        var reached: [PeerDevice: DeviceAddress] = [:]
        for entry in entries {
            guard let locator = Base32.decode(entry.name), let (slot, peer) = wanted[locator],
                  let card = slot.open(entry.value), card.device == peer
            else { continue }
            if card.address.isDialable, known[peer]?.address != card.address {
                accept(BoardPointer(locator: locator, sequence: Int64(now()), value: entry.value), card, for: peer, asked: peer)
            }
            if let route = await lan?.route(to: entry.name) {
                reached[peer] = DeviceAddress(endpoint: card.address.endpoint, relays: [], direct: [route])
            } else if card.address.isDialable {
                reached[peer] = card.address
            }
        }
        guard entries == sighted else { return }
        let before = nearby
        nearby = reached
        for (peer, address) in reached where before[peer] != address {
            Trace(.link).note("nearby \(peer.logCode): in reach")
            announceLearned.yield(peer)
        }
    }

    @discardableResult
    private func accept(_ pointer: BoardPointer, _ card: AddressCard, for peer: PeerDevice, asked: PeerDevice? = nil) -> Bool {
        guard learn(card.address, for: peer, sequence: pointer.sequence, asked: asked) else { return false }
        if (held[pointer.locator]?.sequence ?? .min) < pointer.sequence { held[pointer.locator] = pointer }
        return true
    }

    package func publish(from source: any AddressSource) {
        self.source = source
        let address = source.address
        if address.isDialable { current = address }
        publisher?.cancel()
        publisher = Task { [weak self] in
            var address = source.address
            var putting: Task<Void, Never>?
            while !Task.isCancelled {
                putting?.cancel()
                putting = Task { [address] in await self?.publishUntilStored(address) }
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
        let looking = Task {
            await lookUp(peer, telling: tell)
            tell.finish()
        }
        tell.onTermination = { _ in looking.cancel() }
        return found
    }

    private func lookUp(_ peer: PeerDevice, telling tell: AsyncStream<DeviceAddress>.Continuation) async {
        var told: Set<DeviceAddress> = []
        func say(_ address: DeviceAddress?) {
            if let address, told.insert(address).inserted { tell.yield(address) }
        }
        say(nearby[peer])
        say(known[peer]?.address)
        if let learned = known[peer]?.learned, ContinuousClock.now - learned < trusted {
            try? await Task.sleep(for: headStart)
            guard !Task.isCancelled else { return }
        }
        guard let circle else { return }
        let reach = await circle.reach(peer.person)
        if known[peer] == nil, let address = reach.addresses[peer.device] { learn(address, for: peer, sequence: 0, asked: peer) }
        say(known[peer]?.address)
        let today = FindingSlot.day(at: now())
        let groupSlots = (await groups?.lookups(for: peer.person) ?? []).flatMap { secret in [today, today - 1].map { FindingSlot.group(secret, device: peer.device, day: $0) } }
        for await found in read(slots(for: peer, reach) + groupSlots, for: peer) { found.forEach(say) }
    }

    private func read(_ slots: [FindingSlot], for peer: PeerDevice) -> AsyncStream<[DeviceAddress]> {
        let (answers, answered) = AsyncStream<[DeviceAddress]>.makeStream()
        let reading = Task { [boards] in
            await withTaskGroup(of: Void.self) { group in
                for slot in slots {
                    group.addTask {
                        for await answer in boards.answers(slot.board) {
                            answered.yield(await self.take(answer.records, at: slot, for: peer))
                        }
                    }
                }
            }
            answered.finish()
        }
        answered.onTermination = { _ in reading.cancel() }
        return answers
    }

    private func take(_ records: [BoardRecord], at slot: FindingSlot, for peer: PeerDevice) -> [DeviceAddress] {
        records.compactMap { record in
            guard let card = slot.open(record.value), card.device.person == peer.person,
                  learn(card.address, for: card.device, sequence: record.sequence, asked: peer), card.device == peer
            else { return nil }
            return card.address
        }
    }

    package func cachedAddress(of peer: PeerDevice) -> DeviceAddress? {
        known[peer]?.address
    }

    func nearbyAddress(of peer: PeerDevice) -> DeviceAddress? {
        nearby[peer]
    }

    @discardableResult
    package func learn(_ address: DeviceAddress, for peer: PeerDevice, sequence: Int64, asked: PeerDevice? = nil) -> Bool {
        guard sequence <= Int64(now() + FindingSlot.dayMilliseconds) else { return false }
        if let entry = known[peer], entry.sequence > sequence { return true }
        let changed = known[peer]?.address != address
        known[peer] = Known(address: address, sequence: sequence, learned: .now)
        keptAddresses?.keep(address, of: peer, sequence: sequence)
        if changed, peer != asked { announceLearned.yield(peer) }
        return true
    }

    package func cards(at slots: [FindingSlot], where wanted: @Sendable (AddressCard) -> Bool = { _ in true }) async -> [AddressCard] {
        await search(slots, where: wanted).cards
    }

    package func search(_ slots: [FindingSlot], where wanted: @Sendable (AddressCard) -> Bool) async -> (cards: [AddressCard], silences: Set<BoardSilence>) {
        let readings = await withTaskGroup(of: (Int, BoardReading).self) { [boards] group in
            for (place, slot) in slots.enumerated() { group.addTask { (place, await boards.read(slot.board)) } }
            return await group.reduce(into: Array(repeating: BoardReading(records: []), count: slots.count)) { $0[$1.0] = $1.1 }
        }
        var cards: [AddressCard] = []
        for (slot, reading) in zip(slots, readings) {
            for record in reading.records {
                guard let card = slot.open(record.value), wanted(card), learn(card.address, for: card.device, sequence: record.sequence) else { continue }
                if !cards.contains(where: { $0.device == card.device }) { cards.append(card) }
            }
        }
        return (Array(cards.prefix(Self.cardsAtOnce)), Set(readings.flatMap(\.silences)))
    }

    package func publishAgain() async {
        if let address = current ?? source?.address { await publish(address) }
    }

    private func publishUntilStored(_ address: DeviceAddress) async {
        var wait = Self.firstRetry
        while !Task.isCancelled, await !publish(address) {
            try? await Task.sleep(for: wait)
            wait = min(wait * 2, Self.republish)
        }
    }

    @discardableResult
    private func publish(_ address: DeviceAddress) async -> Bool {
        let sequence = nextSequence()
        let cards = await ownSlots().compactMap { slot, salt in
            slot.seal(AddressCard(device: me, address: address, salt: salt)).map { (slot: slot, value: $0, isPassedOn: salt == nil) }
        }
        await lan?.announce(cards.filter(\.slot.isFinding).map { LocalEntry(name: Base32.encode($0.slot.locator), value: $0.value) }, answeringAt: source?.localPort)
        guard address.isDialable else { return true }
        current = address
        let stored = await withTaskGroup(of: Bool.self) { group in
            for (slot, value, isPassedOn) in cards {
                if isPassedOn { held[slot.locator] = BoardPointer(locator: slot.locator, sequence: sequence, value: value) }
                let boards = boards
                group.addTask { (try? await boards.put(value, sequence: sequence, at: slot.board)) != nil }
            }
            var stored = true
            for await taken in group { stored = stored && taken }
            return stored
        }
        await retire(groupSecrets.subtracting(await groups?.publishing() ?? []))
        return stored
    }

    private func nextSequence() -> Int64 {
        lastSequence = max(Int64(now()), lastSequence + 1)
        return lastSequence
    }

    private func retire(_ secrets: Set<Data>) async {
        guard !secrets.isEmpty else { return }
        groupSecrets.subtract(secrets)
        let sequence = nextSequence()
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
        let place = FindingSlot.place(of: me.device, among: ((try? circle.people.book.listing(of: me.person))?.devices ?? []).map(\.id))
        var slots: [(FindingSlot, Data?)] = []
        if let finding = state.finding { slots.append((.finding(finding, device: me.device, day: day), nil)) }
        for ask in state.bonds.values.flatMap(\.asks.values) {
            slots.append((.reply(ask.reply, device: me.device, day: day), nil))
        }
        for invite in circle.openInvites() {
            slots.append((.door(Ticket(id: invite.id, secret: invite.terms.secret), day: day, place: place), nil))
        }
        if let recovery = await circle.people.recoverySecret() {
            slots.append((.recovery(recovery, day: day), nil))
        }
        let published = await groups?.publishing() ?? []
        groupSecrets.formUnion(published)
        slots += published.map { (.group($0, device: me.device, day: day), nil) }
        if state.findableByCode, let salt = state.codeSalt, let code = circle.code() {
            slots.append((.code(code, day: day, place: place), salt))
        }
        return slots
    }

    private func slots(for peer: PeerDevice, _ reach: Reach) -> [FindingSlot] {
        let today = FindingSlot.day(at: now())
        return [today, today - 1].flatMap { day in
            reach.findings.map { FindingSlot.finding($0, device: peer.device, day: day) }
                + reach.replies.map { FindingSlot.reply($0, device: peer.device, day: day) }
                + reach.ways.flatMap { way -> [FindingSlot] in
                    switch way {
                    case .invite(let ticket): FindingSlot.doors(ticket, day: day)
                    case .code(let salt): FindingSlot.codes(FriendCode(person: peer.person, salt: salt), day: day)
                    case .restore: []
                    }
                }
        }
    }

    package func pointers() -> [BoardPointer] {
        let oldest = Int64(now()) - Int64(Self.pointerAge)
        held = held.filter { $0.value.sequence > oldest }
        return Array(held.values.sorted { $0.sequence > $1.sequence }.prefix(Self.pointersPerLink))
    }

    package func take(_ pointers: [BoardPointer], from sender: PersonID) async {
        kept[sender] = Array(pointers.prefix(Self.pointersPerLink))
        await readKept()
    }

    private func readKept() async {
        guard let circle else { return }
        let wanted = await wantedSlots(circle)
        let friends = circle.state.friends.union([me.person])
        for (sender, pointers) in kept {
            if !friends.contains(sender) {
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
            accept(pointer, card, for: peer)
            return false
        }
    }
}
