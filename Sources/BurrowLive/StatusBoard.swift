import BurrowCore
import BurrowFriends
import Foundation

package actor StatusBoard {
    package static let itemsPerDevice = 256
    package static let bytesPerDevice = 256 * 1024

    struct Mine {
        let value: Data
        let readers: Readers
        let lifetime: Duration
        let expires: ContinuousClock.Instant
        let renews: Bool
        var sent: ContinuousClock.Instant
    }

    struct Theirs {
        let value: Data
        let expires: ContinuousClock.Instant
        let updated: Date
    }

    let me: PeerDevice
    private let network: any Network
    private let circle: Circle
    private var mine: [StatusSlot: Mine] = [:]
    private var theirs: [PeerDevice: [StatusSlot: Theirs]] = [:]
    private var links: [PeerDevice: any Link] = [:]
    private var outlets: [PeerDevice: StatusOutlet] = [:]
    private var inlets: [PeerDevice: any Channel] = [:]
    private var hidden = false
    private var friends: Set<PersonID> = []
    private var watchers: [UUID: AsyncStream<StatusChange>.Continuation] = [:]
    private var tasks: [Task<Void, Never>] = []
    private var timer: Task<Void, Never>?

    package init(me: PeerDevice, network: any Network, circle: Circle) {
        self.me = me
        self.network = network
        self.circle = circle
    }

    package func start() async {
        let links = network.links
        let changes = await circle.watch()
        friends = circle.state.friends
        tasks = [
            Task { [weak self] in
                for await link in links { await self?.adopt(link) }
            },
            Task { [weak self] in
                for await persons in changes { await self?.friendsChanged(persons) }
            },
        ]
    }

    package func close() async {
        for task in tasks { task.cancel() }
        tasks = []
        timer?.cancel()
        for outlet in outlets.values { await outlet.close() }
        for inlet in inlets.values { await inlet.close() }
        outlets = [:]
        inlets = [:]
        for watcher in watchers.values { watcher.finish() }
        watchers = [:]
    }

    package func watch() -> AsyncStream<StatusChange> {
        let (stream, continuation) = AsyncStream<StatusChange>.makeStream()
        let id = UUID()
        watchers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unwatch(id) } }
        return stream
    }

    private func unwatch(_ id: UUID) {
        watchers[id] = nil
    }

    package func publish(_ value: Data?, at slot: StatusSlot, readers: Readers, lifetime: Duration, renews: Bool = false) async {
        let now = ContinuousClock.now
        let previous = mine[slot]
        if let value {
            mine[slot] = Mine(value: value, readers: readers, lifetime: lifetime, expires: now + lifetime, renews: renews, sent: now)
        } else {
            mine[slot] = nil
        }
        let item = StatusItem(kind: slot.kind, key: slot.key, value: value, ttl: value == nil ? .zero : lifetime)
        for (peer, outlet) in outlets where reads(peer, readers) || previous.map({ reads(peer, $0.readers) }) == true {
            outlet.send(item)
        }
        rearm()
        announce(StatusChange(kinds: [slot.kind], devices: [me]))
    }

    package func setHidden(_ hidden: Bool) async {
        guard hidden != self.hidden else { return }
        self.hidden = hidden
        if hidden {
            for (peer, outlet) in outlets where peer.person != me.person {
                outlets[peer] = nil
                await outlet.close()
            }
        } else {
            for peer in links.keys where peer.person != me.person { await openOutlet(to: peer) }
        }
    }

    package func entries(of kind: KindName) -> [StatusEntry<Data>] {
        let now = ContinuousClock.now
        let own = mine.compactMap { slot, entry in
            slot.kind == kind && entry.expires > now ? StatusEntry(peer: me, key: slot.key, value: entry.value, updated: Date()) : nil
        }
        let others = theirs.filter { admits($0.key) }.flatMap { peer, slots in
            slots.compactMap { slot, entry in
                slot.kind == kind && entry.expires > now ? StatusEntry(peer: peer, key: slot.key, value: entry.value, updated: entry.updated) : nil
            }
        }
        return own + others
    }

    package func value(at slot: StatusSlot, from peer: PeerDevice) -> (value: Data, updated: Date)? {
        guard admits(peer), let entry = theirs[peer]?[slot], entry.expires > .now else { return nil }
        return (entry.value, entry.updated)
    }

    package func devices(of person: PersonID) -> Set<PeerDevice> {
        admits(person) ? Set(theirs.keys.filter { $0.person == person }) : []
    }

    private func reads(_ peer: PeerDevice, _ readers: Readers) -> Bool {
        if peer.person == me.person { return true }
        return readers == .ownAndFriends && !hidden && circle.state.friends.contains(peer.person)
    }

    private func admits(_ peer: PeerDevice) -> Bool {
        admits(peer.person)
    }

    private func admits(_ person: PersonID) -> Bool {
        person == me.person || circle.state.friends.contains(person)
    }

    private func adopt(_ link: any Link) async {
        let peer = link.peer
        let previous = links.updateValue(link, forKey: peer)
        let incoming = link.incoming
        Task { [weak self] in
            for await channel in incoming { await self?.serve(channel, on: link) }
            await self?.unlinked(link)
        }
        if previous != nil, let outlet = outlets.removeValue(forKey: peer) { await outlet.close() }
        await openOutlet(to: peer)
    }

    private func unlinked(_ link: any Link) async {
        let peer = link.peer
        guard let current = links[peer], current as AnyObject === link as AnyObject else { return }
        links[peer] = nil
        if let outlet = outlets.removeValue(forKey: peer) { await outlet.close() }
        await drop(peer)
    }

    private func openOutlet(to peer: PeerDevice) async {
        guard outlets[peer] == nil, admits(peer), peer.person == me.person || !hidden, let link = links[peer],
              let channel = try? await link.open(StatusItem.channel)
        else { return }
        guard outlets[peer] == nil, links[peer] as AnyObject === link as AnyObject else { return await channel.close() }
        let outlet = StatusOutlet(channel)
        outlets[peer] = outlet
        let now = ContinuousClock.now
        for (slot, entry) in mine where entry.expires > now && reads(peer, entry.readers) {
            outlet.send(StatusItem(kind: slot.kind, key: slot.key, value: entry.value, ttl: entry.expires - now))
        }
    }

    private func serve(_ channel: any Channel, on link: any Link) async {
        let peer = channel.peer
        guard channel.name == StatusItem.channel, links[peer] as AnyObject === link as AnyObject else { return await channel.close() }
        if let previous = inlets.updateValue(channel, forKey: peer) { await previous.close() }
        do {
            for try await bytes in channel.messages {
                guard let item = try? Wire.decode(StatusItem.self, from: bytes, limit: StatusItem.maximumBytes) else { break }
                take(item, from: peer)
            }
        } catch {}
        await channel.close()
        guard inlets[peer] as AnyObject === channel as AnyObject else { return }
        inlets[peer] = nil
        await drop(peer)
    }

    private func take(_ item: StatusItem, from peer: PeerDevice) {
        var slots = theirs[peer] ?? [:]
        if let value = item.value, item.ttl > 0 {
            guard slots[item.slot] != nil || slots.count < Self.itemsPerDevice,
                  slots.values.reduce(value.count) { $0 + $1.value.count } <= Self.bytesPerDevice
            else { return }
            slots[item.slot] = Theirs(value: value, expires: .now + item.lifetime, updated: Date())
        } else {
            guard slots.removeValue(forKey: item.slot) != nil else { return }
        }
        theirs[peer] = slots.isEmpty ? nil : slots
        rearm()
        announce(StatusChange(kinds: [item.slot.kind], devices: [peer]))
    }

    private func drop(_ peer: PeerDevice) async {
        guard let slots = theirs.removeValue(forKey: peer) else { return }
        announce(StatusChange(kinds: Set(slots.keys.map(\.kind)), devices: [peer]))
    }

    private func friendsChanged(_ persons: Set<PersonID>) async {
        let now = circle.state.friends
        let before = friends
        friends = now
        for person in persons where person != me.person {
            let peers = Set(links.keys.filter { $0.person == person })
            if now.contains(person) {
                for peer in peers { await openOutlet(to: peer) }
                let known = theirs.filter { $0.key.person == person }
                if !known.isEmpty { announce(StatusChange(kinds: Set(known.values.flatMap { $0.keys.map(\.kind) }), devices: Set(known.keys))) }
                continue
            }
            guard before.contains(person) else { continue }
            for peer in peers {
                if let outlet = outlets.removeValue(forKey: peer) { await outlet.close() }
                if let inlet = inlets.removeValue(forKey: peer) { await inlet.close() }
                await drop(peer)
            }
        }
    }

    private func announce(_ change: StatusChange) {
        for watcher in watchers.values { watcher.yield(change) }
    }

    private func rearm() {
        timer?.cancel()
        let deadlines = theirs.values.flatMap { $0.values.map(\.expires) }
            + mine.values.map { $0.renews ? $0.sent + $0.lifetime / 2 : $0.expires }
        guard let next = deadlines.min() else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(until: next, clock: .continuous)
            guard !Task.isCancelled else { return }
            await self?.tick()
        }
    }

    private func tick() async {
        let now = ContinuousClock.now
        var kinds: Set<KindName> = []
        var devices: Set<PeerDevice> = []
        for (peer, slots) in theirs {
            let kept = slots.filter { $0.value.expires > now }
            guard kept.count != slots.count else { continue }
            kinds.formUnion(slots.keys.filter { kept[$0] == nil }.map(\.kind))
            devices.insert(peer)
            theirs[peer] = kept.isEmpty ? nil : kept
        }
        for (slot, entry) in mine {
            if entry.renews, now >= entry.sent + entry.lifetime / 2 {
                await publish(entry.value, at: slot, readers: entry.readers, lifetime: entry.lifetime, renews: true)
            } else if !entry.renews, entry.expires <= now {
                mine[slot] = nil
                kinds.insert(slot.kind)
                devices.insert(me)
            }
        }
        rearm()
        if !kinds.isEmpty { announce(StatusChange(kinds: kinds, devices: devices)) }
    }
}

final class StatusOutlet: Sendable {
    private let channel: any Channel
    private let queue: AsyncStream<StatusItem>.Continuation
    private let drain: Task<Void, Never>

    init(_ channel: any Channel) {
        self.channel = channel
        let (items, queue) = AsyncStream<StatusItem>.makeStream()
        self.queue = queue
        drain = Task {
            for await item in items {
                guard let bytes = try? Wire.encode(item), (try? await channel.send(bytes)) != nil else { break }
            }
        }
    }

    func send(_ item: StatusItem) {
        queue.yield(item)
    }

    func close() async {
        queue.finish()
        drain.cancel()
        await channel.close()
    }
}
