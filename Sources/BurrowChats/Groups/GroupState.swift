import BurrowCore
import BurrowSync
import Foundation

struct GrantID: Hashable, Sendable {
    let change: Int
    let seat: Int
}

struct Place: Hashable, Comparable, Sendable {
    let depth: Int
    let id: Digest
    let seat: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
        if lhs.id != rhs.id { return lhs.id.bytes.lexicographicallyPrecedes(rhs.id.bytes) }
        return lhs.seat < rhs.seat
    }
}

struct Grant: Hashable, Sendable {
    let id: GrantID
    let place: Place
    let person: PersonID
    let role: GroupRole
    let joins: Set<GrantID>
}

struct Seat: Hashable, Sendable {
    var grants: [Grant]
    var via: Int?

    var primary: Grant {
        grants.min { $0.role != $1.role ? $0.role > $1.role : $0.place < $1.place }!
    }

    var role: GroupRole { primary.role }
    var joins: Set<GrantID> { grants.reduce(into: []) { $0.formUnion($1.joins) } }
}

package struct GroupState: Hashable, Sendable {
    var seats: [PersonID: Seat] = [:]
    var moved: [PersonID: PersonID] = [:]
    package var name = ""
    package var avatar: FileRef?
    package var created = false

    package var members: [PersonID: GroupRole] { seats.mapValues(\.role) }

    func role(of person: PersonID) -> GroupRole? { seats[person]?.role }

    func manages(_ manager: PersonID, _ person: PersonID) -> Bool {
        guard manager != person, let above = seats[manager]?.primary, above.role == .admin, let below = seats[person]?.primary else { return false }
        return below.role < .admin || above.place < below.place
    }

    func allows(_ change: LoggedChange, in group: GroupID) -> Bool {
        if case .create(_, _, let members) = change.operation, let create = change.operation {
            return change.node.parents.isEmpty && change.dot.sequence == 1 && GroupGraph.groupID(creator: PeerDevice(person: change.author, device: change.dot.device), create) == group
                && members.count < Limits.groupMembers && Set(members.map(\.person)).union([change.author]).count == members.count + 1
        }
        guard created, !change.node.parents.isEmpty, let role = role(of: change.author) else { return false }
        switch change.node.step {
        case .move(let new, _):
            return isOpen(new)
        case .operation(let operation):
            switch operation {
            case .create: return false
            case .add(let seat, _): return isOpen(seat.person) && seats.count < Limits.groupMembers && (role == .admin || (role == .inviter && seat.role <= .member))
            case .remove(let person, _): return manages(change.author, person)
            case .role(let person, let new, _): return self.role(of: person).map { $0 != new } ?? false && (manages(change.author, person) || (person == change.author && role == .admin))
            case .rename, .avatar: return role == .admin
            case .leave, .merge: return true
            }
        }
    }

    private func isOpen(_ person: PersonID) -> Bool { seats[person] == nil && moved[person] == nil }

    mutating func apply(_ change: LoggedChange, at index: Int, _ place: Place) {
        switch change.node.step {
        case .move(let new, _):
            guard var seat = seats.removeValue(forKey: change.author) else { return }
            seat.via = index
            seats[new] = seat
            moved[change.author] = new
        case .operation(let operation):
            for grant in GroupRuling.grants(by: change, at: index, place, target: Self.target(of: operation).flatMap { seats[$0] }) {
                seats[grant.person] = Seat(grants: [grant], via: nil)
            }
            switch operation {
            case .create(_, let name, _): (created, self.name) = (true, name)
            case .remove(let person, _): seats[person] = nil
            case .leave: seats[change.author] = nil
            case .rename(let name): self.name = name
            case .avatar(let avatar): self.avatar = avatar
            case .add, .role, .merge: break
            }
        }
    }

    static func target(of operation: GroupOperation) -> PersonID? {
        switch operation {
        case .remove(let person, _), .role(let person, _, _): person
        default: nil
        }
    }
}
