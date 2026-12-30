import BurrowCore
import BurrowSync
import Foundation
import Synchronization

package final class RecordReader: Sendable {
    private let engine = Mutex<SyncEngine?>(nil)

    package init() {}

    func attach(_ engine: SyncEngine) {
        self.engine.withLock { $0 = engine }
    }

    func perDevice(_ kind: KindDescriptor, in scope: LogScope, of person: PersonID) async -> [DeviceID: Data] {
        guard let engine = engine.withLock({ $0 }), case .record(let rule, _) = kind.category,
              case .perDevice(let values) = try? await engine.records(of: kind.name, rule: rule, in: scope, of: person)
        else { return [:] }
        return values
    }
}

package final class ListReader: Sendable {
    private let learn = Mutex<(@Sendable (SignedDeviceList) async -> Void)?>(nil)

    package init() {}

    package func attach(_ learn: @escaping @Sendable (SignedDeviceList) async -> Void) {
        self.learn.withLock { $0 = learn }
    }

    func offer(_ list: SignedDeviceList) async {
        await learn.withLock { $0 }?(list)
    }
}

package protocol FriendCircle: Sendable {
    func friends() -> Set<PersonID>
    func acquaintances() -> Set<PersonID>
    func refuses(_ person: PersonID) -> Bool
}

package final class CircleReader: Sendable {
    private let circle = Mutex<(any FriendCircle)?>(nil)

    package init() {}

    package func attach(_ circle: any FriendCircle) {
        self.circle.withLock { $0 = circle }
    }

    package var friends: Set<PersonID> { circle.withLock { $0 }?.friends() ?? [] }

    package var acquaintances: Set<PersonID> { circle.withLock { $0 }?.acquaintances() ?? [] }

    package func refuses(_ person: PersonID) -> Bool { circle.withLock { $0 }?.refuses(person) ?? false }
}

package protocol GroupRoster: Sendable {
    func groups() -> [GroupID]
    func groups(sharedWith person: PersonID) -> [GroupID]
    func rosters(sharedWith person: PersonID) -> [GroupID]
    func members(of group: GroupID) -> [PersonID]
    func authors(of group: GroupID) -> [PersonID]
    func former(of group: GroupID) -> [PersonID: LogCut]
    func limited(in group: GroupID) -> [PersonID: (cut: LogCut, posts: Bool)]
    func moved(from group: GroupID) -> [PersonID]
    func basis(of group: GroupID) -> Digest?
    func windows(of person: PersonID, in group: GroupID) -> ReaderWindows?
    func rosterWindows(of person: PersonID, in group: GroupID) -> ReaderWindows?
    func named() -> [GroupID: Set<PersonID>]
}

package final class RosterReader: Sendable {
    private let roster = Mutex<(any GroupRoster)?>(nil)

    package init() {}

    package func attach(_ roster: any GroupRoster) {
        self.roster.withLock { $0 = roster }
    }

    var current: (any GroupRoster)? { roster.withLock { $0 } }
}

package struct PeopleMembership: Membership {
    package let me: PeerDevice
    let book: DeviceBook
    let ends: EndBook
    let opening: OpeningKeys
    let records: RecordReader
    let now: @Sendable () -> UInt64
    package let circle = CircleReader()
    package let roster = RosterReader()
    package let learner = ListReader()

    package init(me: PeerDevice, book: DeviceBook, ends: EndBook, opening: OpeningKeys, records: RecordReader, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.book = book
        self.ends = ends
        self.opening = opening
        self.records = records
        self.now = now
    }

    package func scopes() async -> [LogScope] {
        [.own(me.person)] + pairs + Self.scopes(of: roster.current?.groups() ?? [])
    }

    package func scopes(sharedWith person: PersonID) async -> [LogScope] {
        if person == me.person { return await scopes() }
        let pair = circle.friends.contains(person) ? [LogScope(.pair(person), me: me.person)] : []
        let groups = roster.current?.groups(sharedWith: person) ?? []
        let rosters = (roster.current?.rosters(sharedWith: person) ?? []).filter { !groups.contains($0) }
        return pair + Self.scopes(of: groups) + rosters.sorted().map(LogScope.roster)
    }

    static func scopes(of groups: [GroupID]) -> [LogScope] {
        groups.sorted().flatMap { [LogScope.roster($0), .group($0)] }
    }

    package func windows(of person: PersonID, in scope: LogScope) async -> ReaderWindows? {
        switch scope {
        case .group(let group): roster.current?.windows(of: person, in: group)
        case .roster(let group): roster.current?.rosterWindows(of: person, in: group)
        case .own, .pair: nil
        }
    }

    package var groupPeople: Set<PersonID> {
        (roster.current?.named() ?? [:]).values.reduce(into: Set()) { $0.formUnion($1) }.subtracting([me.person])
    }

    package func rosters(naming person: PersonID) -> [LogScope] {
        let shared = roster.current?.groups(sharedWith: person) ?? []
        let past = (roster.current?.named() ?? [:]).filter { $0.value.contains(person) && !shared.contains($0.key) }.keys.sorted()
        return (shared + past).map(LogScope.roster)
    }

    package func scopes(for readers: Readers) async -> [LogScope] {
        switch readers {
        case .own: [.own(me.person)]
        case .ownAndFriends: [.own(me.person)] + pairs
        case .ownFriendsAndGroups: [.own(me.person)] + pairs + (roster.current?.groups() ?? []).sorted().map(LogScope.roster)
        }
    }

    private var pairs: [LogScope] {
        circle.friends.sorted().map { LogScope(.pair($0), me: me.person) }
    }

    package func devices(in scope: LogScope) async -> [ScopeDevice] {
        let people: [PersonID] = switch scope {
        case .own(let person): [person]
        case .pair(let first, let second): [first, second]
        case .group(let group): roster.current?.members(of: group) ?? []
        case .roster(let group): roster.current?.authors(of: group) ?? []
        }
        return anchored(known(people, in: scope) + movedMembers(in: scope), in: scope) + formerMembers(in: scope)
    }

    private func anchored(_ devices: [ScopeDevice], in scope: LogScope) -> [ScopeDevice] {
        guard case .group(let group) = scope, let limited = roster.current?.limited(in: group), !limited.isEmpty else { return devices }
        return devices.map { device in
            guard let limit = limited[device.peer.person], let anchor = limit.cut.anchor(of: device.peer.device, isStrict: !limit.posts) else { return device }
            return ScopeDevice(peer: device.peer, verifyingKey: device.verifyingKey, standing: device.standing, anchor: anchor)
        }
    }

    package func owner(of device: DeviceID) async -> PersonID? {
        try? book.owner(of: device)
    }

    private func movedMembers(in scope: LogScope) -> [ScopeDevice] {
        let group: GroupID
        switch scope {
        case .group(let id), .roster(let id): group = id
        case .own, .pair: return []
        }
        return known(roster.current?.moved(from: group) ?? [], in: scope).map { device in
            device.isActive ? ScopeDevice(peer: device.peer, verifyingKey: device.verifyingKey, standing: .removed(through: nil)) : device
        }
    }

    private func formerMembers(in scope: LogScope) -> [ScopeDevice] {
        guard case .group(let group) = scope else { return [] }
        return (roster.current?.former(of: group) ?? [:]).sorted { $0.key < $1.key }.flatMap { person, cut in
            ((try? book.devices(of: person)) ?? []).map { known in
                ScopeDevice(peer: PeerDevice(person: person, device: known.device.id), verifyingKey: known.device.verifyingKey, standing: cut.standing(of: known.device.id))
            }
        }
    }

    private func known(_ people: [PersonID], in scope: LogScope) -> [ScopeDevice] {
        people.flatMap { person in
            ((try? book.devices(of: person)) ?? []).compactMap { known -> ScopeDevice? in
                let peer = PeerDevice(person: person, device: known.device.id)
                guard !known.isListed else { return ScopeDevice(peer: peer, verifyingKey: known.device.verifyingKey) }
                guard let standing = try? ends.standing(of: known.device.id, in: scope) else { return nil }
                return ScopeDevice(peer: peer, verifyingKey: known.device.verifyingKey, standing: standing)
            }
        }
    }

    private var otherPeople: Set<PersonID> {
        circle.friends.union((roster.current?.groups() ?? []).flatMap { roster.current?.members(of: $0) ?? [] }).subtracting([me.person])
    }

    var acquaintances: Set<PersonID> {
        let roster = roster.current
        return (roster?.groups() ?? []).reduce(into: circle.acquaintances.union([me.person])) { people, group in
            people.formUnion(roster?.members(of: group) ?? [])
            people.formUnion(roster?.former(of: group).keys.map { $0 } ?? [])
            people.formUnion(roster?.moved(from: group) ?? [])
        }
    }

    package func lists() async -> [HeldList] {
        otherPeople.sorted().compactMap { person in
            guard let list = try? book.current(of: person), let bytes = try? Wire.encode(list) else { return nil }
            return HeldList(id: list.digest, bytes: bytes)
        }
    }

    package func take(list bytes: Data) async {
        guard let list = SignedDeviceList.decode(bytes), let person = list.verified()?.person, person != me.person, !circle.refuses(person) else { return }
        await learner.offer(list)
    }

    package func basis(of scope: LogScope) async -> Digest? {
        switch scope {
        case .group(let group), .roster(let group): roster.current?.basis(of: group)
        case .own, .pair: try? book.current(of: me.person)?.digest
        }
    }

    package func record(_ kind: KindDescriptor, of device: PeerDevice) async -> Data? {
        guard case .record(_, let readers) = kind.category, (try? book.listing(of: device.person)?.device(device.device)) != nil else { return nil }
        for scope in scopes(of: device.person, for: readers) {
            if let value = await records.perDevice(kind, in: scope, of: device.person)[device.device] { return value }
        }
        return nil
    }

    private func scopes(of person: PersonID, for readers: Readers) -> [LogScope] {
        if person == me.person { return [.own(me.person)] }
        let pair = readers >= .ownAndFriends && circle.friends.contains(person) ? [LogScope(.pair(person), me: me.person)] : []
        let rosters = readers >= .ownFriendsAndGroups ? roster.current?.groups(sharedWith: person) ?? [] : []
        return pair + rosters.map(LogScope.roster)
    }

    package func sealingKey(of device: PeerDevice) async -> SealingKey? {
        guard let bytes = await record(PeopleKinds.receivingKey, of: device),
              let receiving = try? Wire.decode(ReceivingKey.self, from: bytes, limit: PeopleKinds.receivingKey.maximumBytes),
              receiving.isSealable(at: now())
        else { return nil }
        return receiving.key
    }

    package func openingKey(for id: Digest) async throws(BurrowError) -> OpeningKey? {
        try opening.key(for: id)
    }
}
