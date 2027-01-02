import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation
import Synchronization

package struct CircleState: Hashable, Sendable {
    package var bonds: [PersonID: Bond] = [:]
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

    package func stage(of person: PersonID) -> FriendStage? { bonds[person]?.stage }

    package var friends: Set<PersonID> {
        Set(bonds.compactMap { $0.value.stage == .friend && !blocked.contains($0.key) ? $0.key : nil })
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

    package func acquaintances() -> Set<PersonID> {
        let state = current
        return state.blocked.union(state.bonds.keys)
    }

    package func refuses(_ person: PersonID) -> Bool { current.blocked.contains(person) }
}

package actor Circle {
    package let me: PeerDevice
    let people: People
    let engine: SyncEngine
    let membership: PeopleMembership
    let hub: EventHub
    package let directory: FriendDirectory
    package nonisolated let snapshot = CircleSnapshot()
    let now: @Sendable () -> UInt64
    private var watchers: [Task<Void, Never>] = []
    private var refreshing: Task<Void, Never>?
    private var showing: Task<Void, Never>?
    private var watching: [UUID: AsyncStream<Set<PersonID>>.Continuation] = [:]
    private var findingWatching: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var changing = false
    private var turns: [CheckedContinuation<Void, Never>] = []
    private var ownDevices: Set<DeviceID> = []

    package init(people: People, engine: SyncEngine, membership: PeopleMembership, hub: EventHub, directory: FriendDirectory, now: @escaping @Sendable () -> UInt64) {
        me = membership.me
        self.people = people
        self.engine = engine
        self.membership = membership
        self.hub = hub
        self.directory = directory
        self.now = now
        membership.circle.attach(snapshot)
    }

    package func start() async throws(BurrowError) {
        try await engine.register(FriendKinds.all)
        let streams = FriendKinds.all.map { engine.changes(of: $0.name) }
        let findings = engine.changes(ofOthers: FriendKinds.finding.name)
        let profiles = engine.changes(ofOthers: PeopleKinds.profile.name)
        let events = hub.subscribe()
        watchers = streams.map { stream in
            Task { [weak self] in
                for await _ in stream {
                    await self?.refresh()
                    await self?.followMoves()
                }
            }
        } + [
            Task { [weak self] in
                for await _ in findings { await self?.findingChanged() }
            },
            Task { [weak self] in
                for await person in profiles { await self?.show([person]) }
            },
            Task { [weak self] in
                for await event in events {
                    switch event {
                    case .identityChanged(let person):
                        try? await self?.follow(person)
                        await self?.show([person])
                    case .identityConflict(let person): await self?.show([person])
                    case .devicesChanged: await self?.checkOwnDevices()
                    case .groupChanged: await self?.showGroupPeople()
                    default: break
                    }
                }
            },
        ]
        await refresh()
        await showGroupPeople()
        try await takeOwnMove()
        await followMoves()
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
        for continuation in findingWatching.values { continuation.finish() }
        findingWatching = [:]
    }

    package func watchFindings() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        findingWatching[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unwatchFindings(id) } }
        return stream
    }

    private func unwatchFindings(_ id: UUID) {
        findingWatching[id] = nil
    }

    private func findingChanged() {
        for continuation in findingWatching.values { continuation.yield() }
    }

    func changingBonds<T>(_ body: () async throws(BurrowError) -> T) async throws(BurrowError) -> T {
        if changing {
            await withCheckedContinuation { turns.append($0) }
        } else {
            changing = true
        }
        defer {
            if turns.isEmpty { changing = false } else { turns.removeFirst().resume() }
        }
        return try await body()
    }

    package func watch() -> AsyncStream<Set<PersonID>> {
        let (stream, continuation) = AsyncStream<Set<PersonID>>.makeStream()
        let id = UUID()
        watching[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unwatch(id) } }
        return stream
    }

    private func unwatch(_ id: UUID) {
        watching[id] = nil
    }

    package func rotateFinding() async throws(BurrowError) {
        try await engine.apply(.set(key: Data(), value: Randomness.bytes(32)), to: FriendKinds.finding.name)
        await refresh()
    }

    package func finding(of person: PersonID) async -> Data? {
        if person == me.person { return snapshot.current.finding }
        guard snapshot.current.friends.contains(person) else { return nil }
        return await friendSecrets(FriendKinds.finding, of: person).first
    }

    package func recovery(of person: PersonID) async -> Data? {
        if person == me.person { return await secret(FriendKinds.recovery, in: .own(person), of: person) }
        guard snapshot.current.friends.contains(person) else { return nil }
        return await friendSecrets(FriendKinds.recovery, of: person).first
    }

    func friendSecrets(_ kind: KindDescriptor, of person: PersonID) async -> [Data] {
        var places = [(LogScope(.pair(person), me: me.person), person)]
        if let old = try? people.book.confirmedMove(to: person) { places.append((LogScope(.pair(old), me: me.person), old)) }
        if let myOld = try? people.book.confirmedMove(to: me.person) { places.append((LogScope(.pair(person), me: myOld), person)) }
        var secrets: [Data] = []
        for (scope, owner) in places {
            if let secret = await secret(kind, in: scope, of: owner), !secrets.contains(secret) { secrets.append(secret) }
        }
        return secrets
    }

    func secret(_ kind: KindDescriptor, in scope: LogScope, of person: PersonID) async -> Data? {
        guard case .latest(let values) = try? await engine.records(of: kind.name, rule: .latestPerKey, in: scope, of: person),
              let secret = values[Data()], secret.count == 32
        else { return nil }
        return secret
    }

    package nonisolated func restoreProof(_ secret: Data, for person: PersonID) -> Data {
        Suite.one.digest(.restoreProof, secret, person.bytes).bytes
    }

    private nonisolated func listedOwnDevices() -> Set<DeviceID> {
        Set(((try? people.book.listing(of: me.person))?.devices ?? []).map(\.id))
    }

    private func checkOwnDevices() async {
        let now = listedOwnDevices()
        guard now != ownDevices else { return }
        let left = !ownDevices.subtracting(now).isEmpty
        ownDevices = now
        for continuation in watching.values { continuation.yield([]) }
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
        let touched = Set(old.bonds.keys).union(new.bonds.keys).union(old.blocked).union(new.blocked)
            .union(old.muted.symmetricDifference(new.muted)).union(Set(old.nicknames.keys).union(new.nicknames.keys))
        await show(touched)
        for person in touched { announce(person, from: old, to: new) }
        let moved = Set(touched.filter { old.bonds[$0] != new.bonds[$0] || old.blocked.contains($0) != new.blocked.contains($0) })
        for continuation in watching.values { continuation.yield(moved) }
        if old.friends.subtracting(new.friends).contains(where: { (try? people.book.moved($0))?.confirmed != true }) {
            try? await engine.apply(.set(key: Data(), value: Randomness.bytes(32)), to: FriendKinds.finding.name)
            await reload()
        }
    }

    private func announce(_ person: PersonID, from old: CircleState, to new: CircleState) {
        let before = old.relation(of: person)
        let after = new.relation(of: person)
        guard before != after else { return }
        switch after {
        case .requestReceived:
            if let profile = new.bonds[person]?.profile { hub.publish(.friendRequestReceived(Introduction(person: person, profile: profile))) }
        case .friend:
            hub.publish(.friendAccepted(person))
        default:
            if before == .friend { hub.publish(.friendRemoved(person)) }
        }
    }

    private func read() async throws(BurrowError) -> CircleState {
        var state = CircleState()
        let engine = engine
        state.bonds = try await bonds { (kind) throws(BurrowError) in try await engine.state(of: kind.name) }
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
        let previous = showing
        let next = Task {
            await previous?.value
            await updateRows(of: persons)
        }
        showing = next
        await next.value
    }

    private func updateRows(of persons: Set<PersonID>) async {
        let state = snapshot.current
        var rows: [Person] = []
        let undelivered = Set(state.bonds.filter(\.value.tellable).keys)
        var gone: [PersonID] = []
        for person in persons where person != me.person {
            let relation = state.relation(of: person)
            let profile = await profile(of: person, in: state)
            guard relation != .none || profile != nil else {
                gone.append(person)
                continue
            }
            let identity = (try? await people.identity(of: person)) ?? .trusted
            rows.append(Person(id: person, profile: profile ?? Profile(name: ""), relation: relation, nickname: state.nicknames[person], isMuted: state.muted.contains(person), identity: identity))
        }
        let directory = directory
        await MainActor.run {
            for person in gone { directory.forget(person) }
            for row in rows {
                var row = row
                if row.relation != .none, let shown = directory.person(row.id) { row.presence = shown.presence }
                directory.update(row, isUndelivered: undelivered.contains(row.id))
            }
        }
    }

    private func showGroupPeople() async {
        await show(membership.groupPeople)
    }

    func profile(of person: PersonID, in state: CircleState) async -> Profile? {
        let relation = state.relation(of: person)
        if relation == .friend, let profile = await pairProfile(of: person) { return profile }
        if let profile = await groupProfile(of: person) { return profile }
        guard relation != .none else { return nil }
        if let profile = await pairProfile(of: person) { return profile }
        return state.bonds[person]?.profile
    }

    func pairProfile(of person: PersonID) async -> Profile? {
        await PeopleKinds.profile(of: person, in: LogScope(.pair(person), me: me.person), from: engine)
    }

    private func groupProfile(of person: PersonID) async -> Profile? {
        for roster in membership.rosters(naming: person) {
            if let profile = await PeopleKinds.profile(of: person, in: roster, from: engine), !profile.name.isEmpty { return profile }
        }
        return nil
    }

    func myProfile() async -> Profile {
        PeopleKinds.ownProfile(in: try? await engine.state(of: PeopleKinds.profile.name))
    }

    package func setBlocked(_ blocked: Bool, _ person: PersonID) async throws(BurrowError) {
        guard person != me.person else { throw .invalid }
        if blocked { try await choose(.block, for: person) }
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
        try await engine.apply(.set(key: FriendSetting.findableByCode.key, value: try Wire.encode(findable)), to: FriendKinds.settings.name)
        await refresh()
    }

    package nonisolated func code() -> FriendCode? {
        snapshot.current.codeSalt.map { FriendCode(person: me.person, salt: $0) }
    }

    package func resetCode() async throws(BurrowError) -> FriendCode {
        let salt = Randomness.bytes(FriendCode.saltBytes)
        try await engine.apply(.set(key: FriendSetting.codeSalt.key, value: try Wire.encode(salt)), to: FriendKinds.settings.name)
        await refresh()
        return FriendCode(person: me.person, salt: salt)
    }

    package func makeInvite(uses: Int?, validFor: Duration) async throws(BurrowError) -> (Ticket, InviteTerms) {
        guard uses.map({ $0 > 0 && $0 <= Int(UInt32.max) }) ?? true, validFor > .zero else { throw .invalid }
        let ticket = Ticket.random()
        let terms = InviteTerms(secret: ticket.secret, uses: uses.map { UInt32($0) }, expires: now() + UInt64(validFor / .milliseconds(1)))
        try await engine.apply(.set(key: ticket.id, value: try Wire.encode(terms)), to: FriendKinds.invite.name)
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
        try await engine.apply(.insert(try Wire.encode(InviteUse(invite: invite, person: person))), to: FriendKinds.inviteUse.name)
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
}
