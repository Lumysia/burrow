import Foundation
import Observation

public enum PersonName: Hashable, Sendable {
    case me
    case friend(String)
    case known(String)
    case stranger(shortCode: String)
}

@MainActor
@Observable
public final class DeviceList {
    public private(set) var all: [Device] = []
    public private(set) var requests: [DeviceRequest] = []
    public private(set) var forked: Set<DeviceID> = []

    package init() {}

    package func update(_ devices: [Device]) {
        all = devices.sorted { lhs, rhs in
            if lhs.isThisDevice != rhs.isThisDevice { return lhs.isThisDevice }
            if lhs.isKeeper != rhs.isKeeper { return lhs.isKeeper }
            return byName(lhs.name, lhs.id, rhs.name, rhs.id)
        }
    }

    package func update(requests: [DeviceRequest]) {
        guard requests != self.requests else { return }
        self.requests = requests
    }

    package func update(forked: Set<DeviceID>) {
        guard forked != self.forked else { return }
        self.forked = forked
    }

    public var thisDevice: Device? { all.first(where: \.isThisDevice) }

    public var keeper: Device? { all.first(where: \.isKeeper) }
}

@MainActor
@Observable
public final class FriendDirectory {
    public let me: PersonID
    public private(set) var people: [PersonID: Person] = [:]
    public private(set) var groups: [GroupID: ChatGroup] = [:]
    public private(set) var lastTried: [PersonID: Date] = [:]
    public private(set) var undelivered: Set<PersonID> = []

    package init(me: PersonID) {
        self.me = me
    }

    package func update(_ person: Person) {
        people[person.id] = person
    }

    package func forget(_ person: PersonID) {
        people[person] = nil
        lastTried[person] = nil
        undelivered.remove(person)
    }

    package func tried(_ person: PersonID, at time: Date?) {
        lastTried[person] = time
    }

    package func update(_ person: Person, isUndelivered: Bool) {
        update(person)
        if isUndelivered { undelivered.insert(person.id) } else { undelivered.remove(person.id) }
    }

    package func update(_ group: ChatGroup) {
        groups[group.id] = group
    }

    public func person(_ id: PersonID) -> Person? { people[id] }

    public func name(of id: PersonID) -> PersonName {
        if id == me { return .me }
        guard let person = people[id] else { return .stranger(shortCode: id.shortCode) }
        return person.relation == .friend ? .friend(person.displayName) : .known(person.displayName)
    }

    public var friends: [Person] {
        sorted(people.values.filter { $0.relation == .friend }) { lhs, rhs in
            lhs.presence.isOnline != rhs.presence.isOnline ? lhs.presence.isOnline : nil
        }
    }

    public var online: [Person] { friends.filter(\.presence.isOnline) }

    public var offline: [Person] { friends.filter { !$0.presence.isOnline } }

    public var requests: [Person] { sorted(people.values.filter { $0.relation == .requestReceived }) }

    public var sentRequests: [Person] { sorted(people.values.filter { $0.relation == .requestSent }) }

    public var blocked: [Person] { sorted(people.values.filter { $0.relation == .blocked }) }

    public var myGroups: [ChatGroup] {
        groups.values.filter { $0.myRole != nil }.sorted { byName($0.name, $0.id, $1.name, $1.id) }
    }

    public func isMuted(_ scope: Scope) -> Bool {
        switch scope {
        case .own: false
        case .pair(let person): people[person]?.isMuted ?? false
        case .group(let group): groups[group]?.isMuted ?? false
        }
    }

    private func sorted(_ people: some Sequence<Person>, first: (Person, Person) -> Bool? = { _, _ in nil }) -> [Person] {
        people.sorted { lhs, rhs in first(lhs, rhs) ?? byName(lhs.displayName, lhs.id, rhs.displayName, rhs.id) }
    }
}

func byName<ID: Comparable>(_ lhsName: String, _ lhsID: ID, _ rhsName: String, _ rhsID: ID) -> Bool {
    switch lhsName.localizedStandardCompare(rhsName) {
    case .orderedAscending: true
    case .orderedDescending: false
    case .orderedSame: lhsID < rhsID
    }
}
