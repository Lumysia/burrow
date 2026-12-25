import BurrowCore
import BurrowFriends
import BurrowPeople
import BurrowSync
import Foundation

package actor Presences {
    package static let lifetime: Duration = .seconds(90)
    package static let seenFlush: Duration = .seconds(60)
    package static let seenKept = 1000
    static let slot = StatusSlot(kind: LiveKinds.presence.name, key: "")

    let me: PeerDevice
    private let board: StatusBoard
    private let engine: SyncEngine
    private let circle: Circle
    private let hub: EventHub
    private let directory: FriendDirectory
    private let people: People
    private let now: @Sendable () -> UInt64
    private var status = PresenceStatus(payload: nil, room: nil)
    private var online: Set<PeerDevice> = []
    private var ownActivities: [DeviceID: Activity?] = [:]
    private var shown: [PersonID: Presence] = [:]
    private var seenHere: [PeerDevice: UInt64] = [:]
    private var seenElsewhere: [PeerDevice: UInt64] = [:]
    private var flush: Task<Void, Never>?
    private var tasks: [Task<Void, Never>] = []

    package init(me: PeerDevice, board: StatusBoard, engine: SyncEngine, circle: Circle, hub: EventHub, directory: FriendDirectory, people: People, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.board = board
        self.engine = engine
        self.circle = circle
        self.hub = hub
        self.directory = directory
        self.people = people
        self.now = now
    }

    package func start() async throws(BurrowError) {
        try await engine.register(LiveKinds.all)
        let settings = engine.changes(of: LiveKinds.settings.name)
        let seen = engine.changes(of: LiveKinds.lastSeen.name)
        let statuses = await board.watch()
        let friends = await circle.watch()
        tasks = [
            Task { [weak self] in
                for await state in settings { await self?.applySettings(state) }
            },
            Task { [weak self] in
                for await state in seen { await self?.applySeen(state) }
            },
            Task { [weak self] in
                for await change in statuses where change.kinds.contains(LiveKinds.presence.name) {
                    await self?.refresh(Set(change.devices.map(\.person)))
                }
            },
            Task { [weak self] in
                for await persons in friends { await self?.reshow(persons) }
            },
        ]
        await applySettings(try await engine.state(of: LiveKinds.settings.name))
        await applySeen(try await engine.state(of: LiveKinds.lastSeen.name))
        await publish()
        await reshow(circle.state.friends)
        await refresh([me.person])
    }

    package func close() async {
        for task in tasks { task.cancel() }
        tasks = []
        flush?.cancel()
        flush = nil
        let at = now()
        for device in online { seenHere[device] = at }
        await writeSeen()
    }

    package func setActivity(_ payload: Data?) async {
        status = PresenceStatus(payload: payload, room: status.room)
        await publish()
    }

    package func setRoom(_ ticket: RoomTicket?) async {
        status = PresenceStatus(payload: status.payload, room: ticket?.bytes)
        await publish()
    }

    package func setHidden(_ hidden: Bool) async throws(BurrowError) {
        try await engine.apply(.set(key: PresenceSetting.hidden.key, value: try Wire.encode(hidden)), to: LiveKinds.settings.name)
    }

    package func presence(of person: PersonID) -> Presence {
        shown[person] ?? .offline(lastSeen: lastSeen(of: person))
    }

    private func publish() async {
        guard let bytes = try? Wire.encode(status) else { return }
        await board.publish(bytes, at: Self.slot, readers: .ownAndFriends, lifetime: Self.lifetime, renews: true)
        await showOwnDevices()
    }

    private func applySettings(_ state: RecordState) async {
        guard case .latest(let values) = state else { return }
        let hidden = values[PresenceSetting.hidden.key].flatMap { try? Wire.decode(Bool.self, from: $0, limit: LiveKinds.settings.maximumBytes) } ?? false
        await board.setHidden(hidden)
    }

    private func applySeen(_ state: RecordState) async {
        guard case .perDevice(let values) = state else { return }
        var merged: [PeerDevice: UInt64] = [:]
        for (device, bytes) in values where device != me.device {
            for seen in (try? Wire.decode([SeenDevice].self, from: bytes, limit: LiveKinds.lastSeen.maximumBytes)) ?? [] {
                merged[seen.device] = max(merged[seen.device] ?? 0, seen.at)
            }
        }
        if let bytes = values[me.device] {
            for seen in (try? Wire.decode([SeenDevice].self, from: bytes, limit: LiveKinds.lastSeen.maximumBytes)) ?? [] where seen.device != me {
                seenHere[seen.device] = max(seenHere[seen.device] ?? 0, seen.at)
            }
        }
        if merged != seenElsewhere {
            seenElsewhere = merged
            await reshow(Set(merged.keys.map(\.person)))
        }
        await showOwnDevices()
    }

    private func refresh(_ persons: Set<PersonID>) async {
        var changed: [PersonID: Presence] = [:]
        for person in persons {
            let statuses = await liveStatuses(of: person)
            if person == me.person {
                ownActivities = Dictionary(uniqueKeysWithValues: statuses.map { ($0.device.device, $0.status.activity) })
                await showOwnDevices()
                continue
            }
            let presence = statuses.isEmpty ? Presence.offline(lastSeen: lastSeen(of: person)) : .online(Self.mostActive(statuses.map { ($0.status, $0.updated) }))
            if shown[person] != presence {
                shown[person] = presence
                changed[person] = presence
            }
        }
        await show(changed)
    }

    private func liveStatuses(of person: PersonID) async -> [(device: PeerDevice, status: PresenceStatus, updated: Date)] {
        var statuses: [(device: PeerDevice, status: PresenceStatus, updated: Date)] = []
        for device in await board.devices(of: person) where device != me {
            guard let (bytes, updated) = await board.value(at: Self.slot, from: device),
                  let status = try? Wire.decode(PresenceStatus.self, from: bytes, limit: LiveKinds.presence.maximumBytes)
            else { continue }
            statuses.append((device, status, updated))
        }
        let live = Set(statuses.map(\.device))
        let at = now()
        for device in online.filter({ $0.person == person }).subtracting(live) {
            online.remove(device)
            seenHere[device] = at
            scheduleFlush()
        }
        online.formUnion(live)
        return statuses
    }

    private func showOwnDevices() async {
        var rows: [DeviceID: Presence] = [me.device: .online(status.activity)]
        for device in Set(seenHere.keys).union(seenElsewhere.keys) where device.person == me.person && device != me {
            rows[device.device] = .offline(lastSeen: lastSeen(of: device))
        }
        for (device, activity) in ownActivities { rows[device] = .online(activity) }
        await people.show(rows)
    }

    static func mostActive(_ statuses: [(status: PresenceStatus, updated: Date)]) -> Activity? {
        statuses.filter { $0.status.activity != nil }.max { $0.updated < $1.updated }?.status.activity
    }

    private func reshow(_ persons: Set<PersonID>) async {
        var rows: [PersonID: Presence] = [:]
        for person in persons where person != me.person {
            let presence: Presence = online.contains(where: { $0.person == person }) ? (shown[person] ?? .online(nil)) : .offline(lastSeen: lastSeen(of: person))
            if shown[person] != presence { shown[person] = presence }
            rows[person] = presence
        }
        await show(rows, announcing: false)
    }

    private func show(_ presences: [PersonID: Presence], announcing: Bool = true) async {
        guard !presences.isEmpty else { return }
        let directory = directory
        await MainActor.run {
            for (person, presence) in presences {
                guard var row = directory.person(person), row.relation != .none, row.presence != presence else { continue }
                row.presence = presence
                directory.update(row)
            }
        }
        guard announcing else { return }
        for (person, presence) in presences { hub.publish(.presenceChanged(person, presence)) }
    }

    private func lastSeen(of device: PeerDevice) -> Date? {
        [seenHere[device], seenElsewhere[device]].compactMap(\.self).max().map(Date.init(milliseconds:))
    }

    private func lastSeen(of person: PersonID) -> Date? {
        let times = seenHere.filter { $0.key.person == person }.map(\.value) + seenElsewhere.filter { $0.key.person == person }.map(\.value)
        return times.max().map(Date.init(milliseconds:))
    }

    private func scheduleFlush() {
        guard flush == nil else { return }
        flush = Task { [weak self] in
            try? await Task.sleep(for: Self.seenFlush)
            guard !Task.isCancelled else { return }
            await self?.flushed()
        }
    }

    private func flushed() async {
        flush = nil
        await writeSeen()
    }

    private func writeSeen() async {
        let friends = circle.state.friends
        let kept = seenHere.filter { $0.key.person == me.person || friends.contains($0.key.person) }
            .sorted { $0.value > $1.value }.prefix(Self.seenKept)
        seenHere = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        let list = ([SeenDevice(device: me, at: now())] + kept.map { SeenDevice(device: $0.key, at: $0.value) }).sorted { ($0.device.person, $0.device.device) < ($1.device.person, $1.device.device) }
        guard let bytes = try? Wire.encode(list) else { return }
        try? await engine.apply(.setOwn(bytes), to: LiveKinds.lastSeen.name)
    }
}
