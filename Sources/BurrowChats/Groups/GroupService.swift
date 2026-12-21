import BurrowCore
import BurrowFriends
import BurrowPeople
import BurrowSync
import Foundation

package actor GroupService: GroupFinding {
    static let rotationStep: Duration = .seconds(5)

    let me: PeerDevice
    let engine: SyncEngine
    let people: People
    let files: FileService
    package nonisolated let book: GroupBook
    let membership: any Membership
    let hub: EventHub
    let directory: FriendDirectory
    private var watchers: [Task<Void, Never>] = []
    private var rotations: [GroupID: Task<Void, Never>] = [:]
    private var watching: [UUID: AsyncStream<Void>.Continuation] = [:]

    package init(me: PeerDevice, engine: SyncEngine, people: People, files: FileService, book: GroupBook, membership: any Membership, hub: EventHub, directory: FriendDirectory) {
        self.me = me
        self.engine = engine
        self.people = people
        self.files = files
        self.book = book
        self.membership = membership
        self.hub = hub
        self.directory = directory
    }

    package func start() async throws(BurrowError) {
        try await engine.register(GroupBook.kinds)
        let messages = await engine.messages()
        let muted = engine.changes(of: GroupBook.muted.name)
        watchers = [
            Task { [weak self] in
                for await message in messages {
                    if message.payload.kind == GroupBook.secret.name { await self?.notify() }
                    guard [GroupBook.change.name, GroupBook.invite.name, PeopleKinds.rootChange.name].contains(message.payload.kind) else { continue }
                    await self?.changed(message)
                }
            },
            Task { [weak self] in
                for await _ in muted { await self?.showAll() }
            },
        ]
        for group in book.groups() { await settled(group) }
        await engine.membershipChanged()
    }

    package func close() {
        for task in watchers + rotations.values { task.cancel() }
        watchers = []
        rotations = [:]
        for continuation in watching.values { continuation.finish() }
        watching = [:]
    }

    package func publishing() -> [Data] {
        book.groups().filter { book.current($0).members[me.person] != nil }.compactMap { book.secrets(of: $0).safe.first }
    }

    package func lookups(for person: PersonID) -> [Data] {
        book.groups(sharedWith: person).flatMap { book.secrets(of: $0).safe.prefix(2) }
    }

    package func watch() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        watching[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unwatch(id) } }
        return stream
    }

    private func unwatch(_ id: UUID) {
        watching[id] = nil
    }

    private func notify() {
        for continuation in watching.values { continuation.yield() }
    }

    private func rotate(_ group: GroupID) async {
        notify()
        guard rotations[group] == nil, book.current(group).members[me.person] != nil, let uncovered = book.secrets(of: group).uncovered else { return }
        let devices = await membership.devices(in: .group(group)).filter(\.isActive).map(\.peer.device).sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
        let rank = uncovered.dot.device == me.device ? 0 : (devices.firstIndex(of: me.device) ?? devices.count) + 1
        rotations[group] = Task { [weak self] in
            try? await Task.sleep(for: Self.rotationStep * rank)
            guard !Task.isCancelled else { return }
            await self?.rotationDue(group)
        }
    }

    private func rotationDue(_ group: GroupID) async {
        if book.current(group).members[me.person] != nil, book.secrets(of: group).uncovered != nil {
            try? await settle(group)
            _ = try? await engine.append(AppPayload(kind: GroupBook.secret.name, version: 1, bytes: Randomness.bytes(32)), to: .group(group))
        }
        rotations[group] = nil
        notify()
    }

    private func changed(_ message: LoggedMessage) async {
        let group: GroupID
        switch message.scope {
        case .roster(let id): group = id
        case _ where message.payload.kind == PeopleKinds.rootChange.name: return
        default:
            guard let invite = ChatKinds.decoded(GroupInvite.self, message.payload, GroupBook.invite) else { return }
            if let creator = invite.creator { _ = try? await people.learn(creator) }
            group = invite.group
        }
        await settled(group)
        await engine.membershipChanged()
        hub.publish(.groupChanged(group))
    }

    private func settled(_ group: GroupID) async {
        guard let graph = book.graph(group) else { return await show(group) }
        for change in graph.changes.values {
            switch change.node.step {
            case .operation(.create(_, _, let seats)): for seat in seats { _ = try? await people.learn(seat.list) }
            case .operation(.add(let seat, _)): _ = try? await people.learn(seat.list)
            case .move(_, let list): _ = try? await people.learn(list)
            default: break
            }
        }
        var gapStart: [DeviceID: UInt64] = [:]
        for period in graph.windows(of: me.person).periods {
            let ranges = period.from.compactMap { author, from -> (DeviceID, ClosedRange<UInt64>)? in
                let start = (gapStart[author] ?? 0) + 1
                return from >= start ? (author, start...from) : nil
            }
            if !ranges.isEmpty { await engine.skip(Dictionary(uniqueKeysWithValues: ranges), in: .group(group)) }
            gapStart = period.through ?? [:]
        }
        await show(group)
        await rotate(group)
    }

    private func showAll() async {
        for group in Set(book.groups()).union(await MainActor.run { Array(directory.groups.keys) }) { await show(group) }
    }

    private func show(_ group: GroupID) async {
        let state = book.current(group)
        if let avatar = state.avatar, state.members[me.person] != nil { try? await files.carry(avatar, in: .group(group)) }
        let muted: Bool
        if case .set(let elements) = try? await engine.state(of: GroupBook.muted.name) { muted = elements.contains(group.bytes) } else { muted = false }
        let row = ChatGroup(
            id: group,
            name: state.name,
            avatar: state.avatar,
            members: state.members.sorted { $0.key < $1.key }.map { GroupMember(person: $0.key, role: $0.value) },
            myRole: state.members[me.person],
            isMuted: muted
        )
        let directory = directory
        await MainActor.run { directory.update(row) }
    }

    func seat(_ member: GroupMember) async throws(BurrowError) -> GroupSeat {
        guard let list = try people.book.current(of: member.person), await membership.scopes(sharedWith: member.person).contains(LogScope(.pair(member.person), me: me.person)) else { throw .notAllowed }
        return GroupSeat(person: member.person, role: member.role, list: list)
    }

    package func create(name: String, members: [GroupMember]) async throws(BurrowError) -> GroupID {
        let others = members.filter { $0.person != me.person }
        guard others.count < Limits.groupMembers else { throw .tooLarge(limit: Limits.groupMembers) }
        var seats: [GroupSeat] = []
        for member in others { seats.append(try await seat(member)) }
        let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        guard let group = GroupGraph.groupID(creator: me.person, salt: salt) else { throw .invalid }
        let position = try await engine.contiguous(in: .roster(group)).first { $0.device == me.device }?.sequence ?? 0
        let changes = try Self.creation(salt: salt, name: name, seats: seats, after: Dot(device: me.device, sequence: position))
        try await write(changes, in: group, inviting: [me.person] + seats.map(\.person))
        return group
    }

    static func creation(salt: Data, name: String, seats: [GroupSeat], after position: Dot) throws(BurrowError) -> [GroupChange] {
        var carried = 0
        while carried < seats.count, (try? ChatKinds.payload(GroupBook.change, GroupChange(parents: [], operation: .create(salt: salt, name: name, members: Array(seats.prefix(carried + 1)))))) != nil {
            carried += 1
        }
        var changes = [GroupChange(parents: [], operation: .create(salt: salt, name: name, members: Array(seats.prefix(carried))))]
        for seat in seats.dropFirst(carried) {
            let previous = Dot(device: position.device, sequence: position.sequence + UInt64(changes.count))
            changes.append(GroupChange(parents: [GroupGraph.id(of: previous)], operation: .add(seat: seat, positions: [])))
        }
        return changes
    }

    package func add(_ person: PersonID, as role: GroupRole, to group: GroupID) async throws(BurrowError) {
        let seat = try await seat(GroupMember(person: person, role: role))
        let positions = try await engine.contiguous(in: .group(group))
        try await write(.add(seat: seat, positions: positions), in: group, inviting: [person])
    }

    package func remove(_ person: PersonID, from group: GroupID) async throws(BurrowError) {
        try await write(.remove(person: person, positions: try await engine.contiguous(in: .group(group))), in: group)
    }

    package func leave(_ group: GroupID) async throws(BurrowError) {
        try await remove(me.person, from: group)
    }

    package func setRole(_ role: GroupRole, of person: PersonID, in group: GroupID) async throws(BurrowError) {
        try await write(.role(person: person, role: role), in: group)
    }

    package func rename(_ group: GroupID, to name: String) async throws(BurrowError) {
        try await write(.rename(name), in: group)
    }

    package func setAvatar(_ avatar: FileRef?, of group: GroupID) async throws(BurrowError) {
        try await write(.avatar(avatar), in: group)
    }

    package func setMuted(_ muted: Bool, _ group: GroupID) async throws(BurrowError) {
        try await engine.apply(muted ? .insert(group.bytes) : .remove(group.bytes), to: GroupBook.muted.name)
        await show(group)
    }

    package func settle(_ group: GroupID) async throws(BurrowError) {
        guard let heads = book.graph(group)?.heads, heads.count > 1 else { return }
        try await write(.merge, in: group)
    }

    func role(in group: GroupID) -> GroupRole? {
        book.current(group).members[me.person]
    }

    private func write(_ operation: GroupOperation, in group: GroupID, inviting people: [PersonID] = []) async throws(BurrowError) {
        try await write([GroupChange(parents: book.graph(group)?.heads ?? [], operation: operation)], in: group, inviting: people)
    }

    private func write(_ changes: [GroupChange], in group: GroupID, inviting people: [PersonID]) async throws(BurrowError) {
        var state = book.current(group)
        for change in changes {
            let author = LoggedChange(id: GroupGraph.id(of: Dot(device: me.device, sequence: 0)), author: me.person, dot: Dot(device: me.device, sequence: 0), node: GroupNode(change))
            guard GroupGraph.allows(author, in: state, group: group) else { throw .notAllowed }
            GroupGraph.apply(author, to: &state)
        }
        var roster: [Post] = []
        for change in changes { roster.append(Post(try ChatKinds.payload(GroupBook.change, change), to: .roster(group))) }
        let invitations = try invites(to: group, for: people)
        let own = invitations.filter { $0.scope == .own(me.person) }
        _ = try await engine.commit(own + roster + invitations.filter { $0.scope != .own(me.person) })
        await settled(group)
        await engine.membershipChanged()
        hub.publish(.groupChanged(group))
    }

    private func invites(to group: GroupID, for invited: [PersonID]) throws(BurrowError) -> [Post] {
        guard !invited.isEmpty else { return [] }
        let creator = book.graph(group)?.creator ?? me.person
        let list = creator == me.person ? nil : try people.book.current(of: creator)
        guard creator == me.person || list != nil else { throw .notAllowed }
        let invite = try ChatKinds.payload(GroupBook.invite, GroupInvite(group: group, creator: list))
        return invited.map { Post(invite, to: $0 == me.person ? .own(me.person) : LogScope(.pair($0), me: me.person)) }
    }
}
