import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation
import Synchronization

package struct CircleState: Hashable, Sendable {
    package var friendships: [PersonID: Friendship] = [:]
    package var notes: [PersonID: FriendNote] = [:]
    package var blocked: Set<PersonID> = []
    package var muted: Set<PersonID> = []
    package var nicknames: [PersonID: String] = [:]
    package var findableByCode = true
    package var codeSalt: Data?
    package var finding: Data?
    package var recovery: Data?
    package var invites: [Data: InviteTerms] = [:]
    package var inviteUses: Set<InviteUse> = []
    package var revoked: Set<Data> = []

    package func stage(of person: PersonID) -> FriendStage? { friendships[person]?.stage }

    package var friends: Set<PersonID> {
        Set(friendships.compactMap { $0.value.stage == .friend && !blocked.contains($0.key) ? $0.key : nil })
    }

    package func relation(of person: PersonID) -> Relation {
        if blocked.contains(person) { return .blocked }
        return switch stage(of: person) {
        case .received: .requestReceived
        case .sent: .requestSent
        case .friend: .friend
        case .ended, nil: .none
        }
    }

    func uses(of invite: Data) -> Set<PersonID> {
        Set(inviteUses.filter { $0.invite == invite }.map(\.person))
    }
}

package final class CircleSnapshot: FriendCircle {
    private let state = Mutex(CircleState())

    package var current: CircleState { state.withLock { $0 } }

    func replace(_ new: CircleState) -> CircleState {
        state.withLock { state in
            defer { state = new }
            return state
        }
    }

    package func friends() -> Set<PersonID> { current.friends }

    package func refuses(_ person: PersonID) -> Bool { current.blocked.contains(person) }
}

package actor Circle {
    package let me: PeerDevice
    let people: People
    let engine: SyncEngine
    let hub: EventHub
    package let directory: FriendDirectory
    package nonisolated let snapshot = CircleSnapshot()
    let now: @Sendable () -> UInt64
    private var watchers: [Task<Void, Never>] = []
    private var refreshing: Task<Void, Never>?
    private var watching: [UUID: AsyncStream<Set<PersonID>>.Continuation] = [:]
    private var ownDevices: Set<DeviceID> = []

    package init(people: People, engine: SyncEngine, membership: PeopleMembership, hub: EventHub, directory: FriendDirectory, now: @escaping @Sendable () -> UInt64) {
        me = membership.me
        self.people = people
        self.engine = engine
        self.hub = hub
        self.directory = directory
        self.now = now
        membership.circle.attach(snapshot)
    }

    package func start() async throws(BurrowError) {
        try await engine.register(FriendKinds.all)
        let streams = FriendKinds.all.map { engine.changes(of: $0.name) }
        let profiles = engine.changes(ofOthers: PeopleKinds.profile.name)
        let events = hub.subscribe()
        watchers = streams.map { stream in
            Task { [weak self] in
                for await _ in stream { await self?.refresh() }
            }
        } + [
            Task { [weak self] in
                for await person in profiles { await self?.show([person]) }
            },
            Task { [weak self] in
                for await event in events {
                    switch event {
                    case .identityChanged(let person):
                        await self?.follow(person)
                        await self?.show([person])
                    case .identityConflict(let person): await self?.show([person])
                    case .devicesChanged: await self?.checkOwnDevices()
                    default: break
                    }
                }
            },
        ]
        await refresh()
        try await takeOwnMove()
        if await people.isKeeper {
            if snapshot.current.codeSalt == nil { _ = try await resetCode() }
            if snapshot.current.finding == nil { try await rotateFinding() }
        }
        if let secret = await people.recoverySecret(), await recovery(of: me.person) != secret {
            try await engine.apply(.set(key: Data(), value: secret), to: FriendKinds.recovery.name)
        }
        ownDevices = listedOwnDevices()
    }

    package func close() {
        for watcher in watchers { watcher.cancel() }
        watchers = []
        for continuation in watching.values { continuation.finish() }
        watching = [:]
    }

    package func watch() -> AsyncStream<Set<PersonID>> {
        let (stream, continuation) = AsyncStream<Set<PersonID>>.makeStream()
        watching[UUID()] = continuation
        return stream
    }

    package func rotateFinding() async throws(BurrowError) {
        try await engine.apply(.set(key: Data(), value: Randomness.bytes(32)), to: FriendKinds.finding.name)
        await refresh()
    }

    package func finding(of person: PersonID) async -> Data? {
        if person == me.person { return snapshot.current.finding }
        guard snapshot.current.friends.contains(person) else { return nil }
        return await friendSecret(FriendKinds.finding, of: person)
    }

    package func recovery(of person: PersonID) async -> Data? {
        if person == me.person { return await secret(FriendKinds.recovery, in: .own(person), of: person) }
        guard snapshot.current.friends.contains(person) else { return nil }
        return await friendSecret(FriendKinds.recovery, of: person)
    }

    private func friendSecret(_ kind: KindDescriptor, of person: PersonID) async -> Data? {
        var places = [(LogScope(.pair(person), me: me.person), person)]
        if let old = try? people.book.confirmedMove(to: person) { places.append((LogScope(.pair(old), me: me.person), old)) }
        if let myOld = try? people.book.confirmedMove(to: me.person) { places.append((LogScope(.pair(person), me: myOld), person)) }
        for (scope, owner) in places {
            if let secret = await secret(kind, in: scope, of: owner) { return secret }
        }
        return nil
    }

    private func secret(_ kind: KindDescriptor, in scope: LogScope, of person: PersonID) async -> Data? {
        guard case .latest(let values) = try? await engine.records(of: kind.name, rule: .latestPerKey, in: scope, of: person),
              let secret = values[Data()], secret.count == 32
        else { return nil }
        return secret
    }

    package nonisolated func restoreProof(_ secret: Data, for person: PersonID) -> Data {
        Suite.one.digest(.restoreProof, secret, person.bytes).bytes
    }

    func follow(_ old: PersonID) async {
        guard let move = try? people.book.moved(old), move.confirmed, !move.contested, move.new != me.person,
              let friendship = snapshot.current.friendships[old], friendship.stage != .ended
        else { return }
        let state = snapshot.current
        try? await engine.apply(.raise(key: move.new.bytes, to: friendship.number), to: FriendKinds.friendship.name)
        if let nickname = state.nicknames[old] { try? await engine.apply(.set(key: move.new.bytes, value: Data(nickname.utf8)), to: FriendKinds.nickname.name) }
        if state.muted.contains(old) { try? await engine.apply(.insert(move.new.bytes), to: FriendKinds.muted.name) }
        if state.blocked.contains(old) { try? await engine.apply(.insert(move.new.bytes), to: FriendKinds.blocked.name) }
        try? await engine.apply(.raise(key: old.bytes, to: friendship.moved(to: .ended).number), to: FriendKinds.friendship.name)
        await refresh()
    }

    private func takeOwnMove() async throws(BurrowError) {
        guard let old = try people.book.confirmedMove(to: me.person) else { return }
        let marker = old.bytes
        if case .latest(let values) = try await engine.state(of: FriendKinds.settings.name), values[FriendSetting.movedFrom.key] == marker { return }
        for kind in FriendKinds.moved {
            guard case .record(let rule, _) = kind.category else { continue }
            switch try await engine.records(of: kind.name, rule: rule, in: .own(old), of: old) {
            case .latest(let values):
                for (key, value) in values where !(kind == FriendKinds.settings && key == FriendSetting.movedFrom.key) {
                    try await engine.apply(.set(key: key, value: value), to: kind.name)
                }
            case .set(let values):
                for value in values { try await engine.apply(.insert(value), to: kind.name) }
            case .maximum(let values):
                for (key, value) in values { try await engine.apply(.raise(key: key, to: value), to: kind.name) }
            case .perDevice:
                break
            }
        }
        try await engine.apply(.set(key: FriendSetting.movedFrom.key, value: marker), to: FriendKinds.settings.name)
        await refresh()
    }

    private nonisolated func listedOwnDevices() -> Set<DeviceID> {
        Set(((try? people.book.listing(of: me.person))?.devices ?? []).map(\.id))
    }

    private func checkOwnDevices() async {
        let now = listedOwnDevices()
        let left = !ownDevices.subtracting(now).isEmpty
        ownDevices = now
        if left { try? await rotateFinding() }
    }

    package nonisolated var state: CircleState { snapshot.current }

    package func refresh() async {
        let previous = refreshing
        let next = Task {
            await previous?.value
            await reload()
        }
        refreshing = next
        await next.value
    }

    private func reload() async {
        guard let new = try? await read() else { return }
        let old = snapshot.replace(new)
        guard old != new else { return }
        if old.friends != new.friends { await engine.membershipChanged() }
        let touched = Set(old.friendships.keys).union(new.friendships.keys).union(old.blocked).union(new.blocked)
            .union(old.muted.symmetricDifference(new.muted)).union(Set(old.nicknames.keys).union(new.nicknames.keys)).union(old.notes.keys).union(new.notes.keys)
        await show(touched)
        for person in touched { announce(person, from: old, to: new) }
        let moved = Set(touched.filter { old.friendships[$0] != new.friendships[$0] || old.notes[$0] != new.notes[$0] || old.blocked.contains($0) != new.blocked.contains($0) })
        for continuation in watching.values { continuation.yield(moved) }
    }

    private func announce(_ person: PersonID, from old: CircleState, to new: CircleState) {
        let before = old.relation(of: person)
        let after = new.relation(of: person)
        guard before != after else { return }
        switch after {
        case .requestReceived:
            if let note = new.notes[person] { hub.publish(.friendRequestReceived(Introduction(person: person, profile: note.profile))) }
        case .friend:
            hub.publish(.friendAccepted(person))
        default:
            if before == .friend { hub.publish(.friendRemoved(person)) }
        }
    }

    private func read() async throws(BurrowError) -> CircleState {
        var state = CircleState()
        if case .maximum(let values) = try await engine.state(of: FriendKinds.friendship.name) {
            for (key, number) in values {
                if let person = try? PersonID(bytes: key), let friendship = Friendship(number: number) { state.friendships[person] = friendship }
            }
        }
        if case .latest(let values) = try await engine.state(of: FriendKinds.note.name) {
            for (key, value) in values {
                if let person = try? PersonID(bytes: key), let note = Self.decoded(FriendNote.self, value, FriendKinds.note) { state.notes[person] = note }
            }
        }
        state.blocked = try await people(in: FriendKinds.blocked)
        state.muted = try await people(in: FriendKinds.muted)
        if case .latest(let values) = try await engine.state(of: FriendKinds.nickname.name) {
            for (key, value) in values {
                if let person = try? PersonID(bytes: key), let name = String(data: value, encoding: .utf8) { state.nicknames[person] = name }
            }
        }
        if case .latest(let values) = try await engine.state(of: FriendKinds.settings.name),
           let findable = values[FriendSetting.findableByCode.key].flatMap({ Self.decoded(Bool.self, $0, FriendKinds.settings) }) {
            state.findableByCode = findable
        }
        if case .latest(let values) = try await engine.state(of: FriendKinds.settings.name),
           let salt = values[FriendSetting.codeSalt.key].flatMap({ Self.decoded(Data.self, $0, FriendKinds.settings) }), salt.count == FriendCode.saltBytes {
            state.codeSalt = salt
        }
        if case .latest(let values) = try await engine.state(of: FriendKinds.finding.name), let secret = values[Data()], secret.count == 32 {
            state.finding = secret
        }
        if case .latest(let values) = try await engine.state(of: FriendKinds.recovery.name), let secret = values[Data()], secret.count == 32 {
            state.recovery = secret
        }
        if case .latest(let values) = try await engine.state(of: FriendKinds.invite.name) {
            for (key, value) in values {
                if let terms = Self.decoded(InviteTerms.self, value, FriendKinds.invite) { state.invites[key] = terms }
            }
        }
        if case .set(let values) = try await engine.state(of: FriendKinds.inviteUse.name) {
            state.inviteUses = Set(values.compactMap { Self.decoded(InviteUse.self, $0, FriendKinds.inviteUse) })
        }
        if case .set(let values) = try await engine.state(of: FriendKinds.inviteRevoked.name) {
            state.revoked = values
        }
        return state
    }

    private func people(in kind: KindDescriptor) async throws(BurrowError) -> Set<PersonID> {
        guard case .set(let values) = try await engine.state(of: kind.name) else { return [] }
        return Set(values.compactMap { try? PersonID(bytes: $0) })
    }

    package func show(_ persons: Set<PersonID>) async {
        let state = snapshot.current
        var rows: [Person] = []
        var gone: [PersonID] = []
        for person in persons where person != me.person {
            let relation = state.relation(of: person)
            guard relation != .none else {
                gone.append(person)
                continue
            }
            let identity = (try? await people.identity(of: person)) ?? .trusted
            rows.append(Person(id: person, profile: await profile(of: person, in: state), relation: relation, nickname: state.nicknames[person], isMuted: state.muted.contains(person), identity: identity))
        }
        let directory = directory
        await MainActor.run {
            for person in gone { directory.forget(person) }
            for row in rows {
                var row = row
                if let shown = directory.person(row.id) { row.presence = shown.presence }
                directory.update(row)
            }
        }
    }

    func profile(of person: PersonID, in state: CircleState) async -> Profile {
        let pair = LogScope(.pair(person), me: me.person)
        if case .latest(let values) = try? await engine.records(of: PeopleKinds.profile.name, rule: .latestPerKey, in: pair, of: person),
           let profile = values[Data()].flatMap({ Self.decoded(Profile.self, $0, PeopleKinds.profile) }) {
            return profile
        }
        return state.notes[person]?.profile ?? Profile(name: "")
    }

    func myProfile() async -> Profile {
        if case .latest(let values) = try? await engine.state(of: PeopleKinds.profile.name),
           let profile = values[Data()].flatMap({ Self.decoded(Profile.self, $0, PeopleKinds.profile) }) {
            return profile
        }
        return Profile(name: "")
    }

    package func move(_ person: PersonID, to stage: FriendStage, note: FriendNote?) async throws(BurrowError) {
        let current = snapshot.current.friendships[person] ?? Friendship(epoch: 0, stage: .ended)
        let next = current.moved(to: stage)
        let moves = next > current && current.stage != stage
        try await setNote(note?.owed(at: moves ? next : current), for: person)
        if moves { try await engine.apply(.raise(key: person.bytes, to: next.number), to: FriendKinds.friendship.name) }
        await refresh()
        if moves, current.stage == .friend, stage == .ended { try await rotateFinding() }
    }

    package func setNote(_ note: FriendNote?, for person: PersonID) async throws(BurrowError) {
        guard snapshot.current.notes[person] != note else { return }
        try await engine.apply(.set(key: person.bytes, value: try note.map { (note) throws(BurrowError) in try Self.encoded(note) }), to: FriendKinds.note.name)
        await refresh()
    }

    package nonisolated func owes(_ person: PersonID) -> FriendNote? {
        let state = snapshot.current
        guard let note = state.notes[person], note.friendship == state.friendships[person]?.number else { return nil }
        return note
    }

    package func settle(_ person: PersonID, heard: Bool) async {
        guard let note = owes(person) else { return }
        try? await setNote(heard ? note.heard(true) : nil, for: person)
    }

    package func answer(_ person: PersonID, with stage: FriendStage) async throws(BurrowError) {
        let state = snapshot.current
        let owed: FriendNote?
        switch (state.stage(of: person), stage) {
        case (.received, .friend), (.received, .ended), (.sent, .ended):
            if let note = state.notes[person] {
                owed = note.heard(false)
            } else {
                owed = FriendNote(profile: await profile(of: person, in: state), route: nil)
            }
        case (.friend, .ended):
            let route = await finding(of: person).map(Route.finding)
            owed = FriendNote(profile: await profile(of: person, in: state), route: route, device: state.notes[person]?.device)
        default:
            throw .notFound
        }
        try await move(person, to: stage, note: owed)
    }

    package func setBlocked(_ blocked: Bool, _ person: PersonID) async throws(BurrowError) {
        guard person != me.person else { throw .invalid }
        if blocked, let stage = snapshot.current.stage(of: person), stage != .ended {
            try await move(person, to: .ended, note: nil)
        }
        try await engine.apply(blocked ? .insert(person.bytes) : .remove(person.bytes), to: FriendKinds.blocked.name)
        await refresh()
    }

    package func setMuted(_ muted: Bool, _ person: PersonID) async throws(BurrowError) {
        try await engine.apply(muted ? .insert(person.bytes) : .remove(person.bytes), to: FriendKinds.muted.name)
        await refresh()
    }

    package func setNickname(_ nickname: String?, for person: PersonID) async throws(BurrowError) {
        let value = nickname.flatMap { $0.isEmpty ? nil : Data($0.utf8) }
        if let value, value.count > FriendKinds.nickname.maximumBytes { throw .tooLarge(limit: FriendKinds.nickname.maximumBytes) }
        try await engine.apply(.set(key: person.bytes, value: value), to: FriendKinds.nickname.name)
        await refresh()
    }

    package func setFindableByCode(_ findable: Bool) async throws(BurrowError) {
        try await engine.apply(.set(key: FriendSetting.findableByCode.key, value: try Self.encoded(findable)), to: FriendKinds.settings.name)
        await refresh()
    }

    package nonisolated func code() -> FriendCode? {
        snapshot.current.codeSalt.map { FriendCode(person: me.person, salt: $0) }
    }

    package func resetCode() async throws(BurrowError) -> FriendCode {
        let salt = Randomness.bytes(FriendCode.saltBytes)
        try await engine.apply(.set(key: FriendSetting.codeSalt.key, value: try Self.encoded(salt)), to: FriendKinds.settings.name)
        await refresh()
        return FriendCode(person: me.person, salt: salt)
    }

    package func makeInvite(uses: Int?, validFor: Duration) async throws(BurrowError) -> (Ticket, InviteTerms) {
        guard uses.map({ $0 > 0 && $0 <= Int(UInt32.max) }) ?? true, validFor > .zero else { throw .invalid }
        let ticket = Ticket.random()
        let terms = InviteTerms(secret: ticket.secret, uses: uses.map { UInt32($0) }, expires: now() + UInt64(validFor / .milliseconds(1)))
        try await engine.apply(.set(key: ticket.id, value: try Self.encoded(terms)), to: FriendKinds.invite.name)
        await refresh()
        return (ticket, terms)
    }

    package func revokeInvite(_ id: Data) async throws(BurrowError) {
        guard snapshot.current.invites[id] != nil else { throw .notFound }
        try await engine.apply(.insert(id), to: FriendKinds.inviteRevoked.name)
        await refresh()
    }

    package nonisolated func openInvites() -> [(id: Data, terms: InviteTerms, usesLeft: Int?)] {
        let state = snapshot.current
        return state.invites.compactMap { id, terms in
            guard !state.revoked.contains(id), terms.expires > now() else { return nil }
            let left = terms.uses.map { max(0, Int($0) - state.uses(of: id).count) }
            return left == 0 ? nil : (id, terms, left)
        }.sorted { $0.terms.expires < $1.terms.expires }
    }

    package func use(_ invite: Data, by person: PersonID) async throws(BurrowError) {
        try await engine.apply(.insert(try Self.encoded(InviteUse(invite: invite, person: person))), to: FriendKinds.inviteUse.name)
    }

    package nonisolated func admits(_ way: Way?, from person: PersonID) -> Bool {
        let state = snapshot.current
        switch way {
        case .invite(let ticket):
            guard let terms = state.invites[ticket.id], terms.secret == ticket.secret, !state.revoked.contains(ticket.id), terms.expires > now() else { return false }
            guard let uses = terms.uses else { return true }
            return state.uses(of: ticket.id).subtracting([person]).count < Int(uses)
        case .code(let salt):
            return state.findableByCode && salt == state.codeSalt
        case .restore(let proof):
            return state.recovery.map { restoreProof($0, for: person) == proof } ?? false
        case nil:
            return false
        }
    }

    static func decoded<Value: Decodable>(_ type: Value.Type, _ bytes: Data, _ kind: KindDescriptor) -> Value? {
        try? Wire.decode(type, from: bytes, limit: kind.maximumBytes)
    }

    static func encoded(_ value: some Encodable) throws(BurrowError) -> Data {
        guard let bytes = try? Wire.encode(value) else { throw .invalid }
        return bytes
    }
}
