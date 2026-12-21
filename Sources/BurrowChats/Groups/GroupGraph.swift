import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation

package struct GroupSeat: Hashable, Sendable, Codable {
    package let person: PersonID
    package let role: GroupRole
    package let list: SignedDeviceList
}

package enum GroupOperation: Hashable, Sendable, Codable {
    case create(salt: Data, name: String, members: [GroupSeat])
    case add(seat: GroupSeat, positions: [Dot])
    case remove(person: PersonID, positions: [Dot])
    case role(person: PersonID, role: GroupRole)
    case rename(String)
    case avatar(FileRef?)
    case merge
}

package struct GroupChange: Hashable, Sendable, Codable {
    package let parents: [Digest]
    package let operation: GroupOperation
}

package struct GroupInvite: Hashable, Sendable, Codable {
    package let group: GroupID
    package let creator: SignedDeviceList?
}

enum GroupStep: Hashable, Sendable, Codable {
    case operation(GroupOperation)
    case move(to: PersonID, list: SignedDeviceList)
}

struct GroupNode: Hashable, Sendable, Codable {
    let parents: [Digest]
    let step: GroupStep

    init(parents: [Digest], step: GroupStep) {
        self.parents = parents
        self.step = step
    }

    init(_ change: GroupChange) {
        self.init(parents: change.parents, step: .operation(change.operation))
    }
}

struct LoggedChange: Sendable {
    let id: Digest
    let author: PersonID
    let dot: Dot
    let node: GroupNode

    var operation: GroupOperation? {
        guard case .operation(let operation) = node.step else { return nil }
        return operation
    }
}

package struct GroupState: Hashable, Sendable {
    package var members: [PersonID: GroupRole] = [:]
    package var cuts: [PersonID: [Dot]] = [:]
    package var moved: [PersonID: PersonID] = [:]
    package var name = ""
    package var avatar: FileRef?
    package var created = false
}

struct GroupGraph: Sendable {
    let group: GroupID
    private(set) var changes: [Digest: LoggedChange] = [:]
    private var depths: [Digest: Int] = [:]
    private var validity: [Digest: Bool] = [:]

    init(group: GroupID) {
        self.group = group
    }

    static func id(of dot: Dot) -> Digest {
        Suite.one.digest(.groupChange, (try? Wire.encode(dot)) ?? Data())
    }

    static func groupID(creator: PersonID, salt: Data) -> GroupID? {
        try? GroupID(bytes: Suite.one.digest(.groupID, creator.bytes, salt).bytes)
    }

    var creator: PersonID? {
        changes.values.first { change in
            guard change.node.parents.isEmpty, case .create(let salt, _, _) = change.operation else { return false }
            return Self.groupID(creator: change.author, salt: salt) == group
        }?.author
    }

    mutating func insert(_ change: LoggedChange) {
        guard changes[change.id] == nil else { return }
        changes[change.id] = change
        depths = [:]
        validity = [:]
    }

    var complete: [Digest] {
        mutatingCopy { graph in graph.changes.keys.filter { graph.depth($0) != nil } }
    }

    var heads: [Digest] {
        let ids = Set(complete)
        let parents = Set(ids.flatMap { changes[$0]?.node.parents ?? [] })
        return ids.subtracting(parents).sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
    }

    var state: GroupState { mutatingCopy { $0.state(of: Set($0.complete)) } }

    func state(at basis: Digest) -> GroupState? {
        mutatingCopy { graph in
            guard graph.depth(basis) != nil else { return nil }
            return graph.state(of: graph.ancestors(of: basis).union([basis]))
        }
    }

    private func mutatingCopy<T>(_ body: (inout GroupGraph) -> T) -> T {
        var copy = self
        return body(&copy)
    }

    private mutating func depth(_ id: Digest) -> Int? {
        if let known = depths[id] { return known }
        guard let change = changes[id] else { return nil }
        var deepest = 0
        for parent in change.node.parents {
            guard let parentDepth = depth(parent) else { return nil }
            deepest = max(deepest, parentDepth + 1)
        }
        depths[id] = deepest
        return deepest
    }

    private func ancestors(of id: Digest) -> Set<Digest> {
        var seen = Set<Digest>()
        var stack = changes[id]?.node.parents ?? []
        while let next = stack.popLast() {
            guard seen.insert(next).inserted else { continue }
            stack.append(contentsOf: changes[next]?.node.parents ?? [])
        }
        return seen
    }

    private mutating func ordered(_ ids: Set<Digest>) -> [Digest] {
        ids.sorted { lhs, rhs in
            let (left, right) = (depth(lhs) ?? 0, depth(rhs) ?? 0)
            return left != right ? left < right : lhs.bytes.lexicographicallyPrecedes(rhs.bytes)
        }
    }

    private mutating func state(of ids: Set<Digest>) -> GroupState {
        var state = GroupState()
        for change in applied(ids) { Self.apply(change, to: &state) }
        return state
    }

    func windows(of person: PersonID) -> ReaderWindows {
        mutatingCopy { graph in
            let applied = graph.applied(Set(graph.complete))
            var names: Set<PersonID> = [person]
            for change in applied.reversed() {
                if case .move(let new, _) = change.node.step, names.contains(new) { names.insert(change.author) }
            }
            var periods: [ReaderWindows.Period] = []
            var open: [DeviceID: UInt64]?
            for change in applied {
                switch change.operation {
                case .create(_, _, let members) where names.contains(change.author) || members.contains(where: { names.contains($0.person) }):
                    open = [:]
                case .add(let seat, let positions) where names.contains(seat.person):
                    open = Self.positions(positions)
                case .remove(let removed, let positions) where names.contains(removed):
                    if let from = open { periods.append(.init(from: from, through: Self.positions(positions))) }
                    open = nil
                default:
                    break
                }
            }
            if let open { periods.append(.init(from: open, through: nil)) }
            return ReaderWindows(periods: periods)
        }
    }

    func membershipChanges(outside basis: Digest?) -> [LoggedChange] {
        mutatingCopy { graph in
            let past = basis.flatMap { graph.depth($0) == nil ? nil : graph.ancestors(of: $0).union([$0]) } ?? []
            return graph.applied(Set(graph.complete)).filter { change in
                switch change.operation {
                case .create, .add, .remove: !past.contains(change.id)
                default: false
                }
            }
        }
    }

    static func positions(_ dots: [Dot]) -> [DeviceID: UInt64] {
        Dictionary(dots.map { ($0.device, $0.sequence) }, uniquingKeysWith: max)
    }

    private mutating func applied(_ ids: Set<Digest>) -> [LoggedChange] {
        var result: [LoggedChange] = []
        let order = ordered(ids)
        let removals = order.filter { id in
            guard case .remove = changes[id]?.operation else { return false }
            return isValid(id)
        }
        var running = GroupState()
        for id in order where isValid(id) {
            guard let change = changes[id] else { continue }
            if case .remove = change.operation {} else if removals.contains(where: { removal in
                guard case .remove(let person, _) = changes[removal]?.operation, person == change.author else { return false }
                return !ancestors(of: id).contains(removal) && !ancestors(of: removal).contains(id)
            }) { continue }
            if case .add(let seat, _) = change.operation, running.members[seat.person] == nil, running.members.count >= Limits.groupMembers { continue }
            Self.apply(change, to: &running)
            result.append(change)
        }
        return result
    }

    private mutating func isValid(_ id: Digest) -> Bool {
        if let known = validity[id] { return known }
        guard let change = changes[id] else { return false }
        let before = change.node.parents.isEmpty ? GroupState() : state(of: ancestors(of: id))
        let valid = Self.allows(change, in: before, group: group)
        validity[id] = valid
        return valid
    }

    static func allows(_ change: LoggedChange, in state: GroupState, group: GroupID) -> Bool {
        let role = state.members[change.author]
        switch change.node.step {
        case .move(let new, _):
            return state.created && role != nil && state.members[new] == nil && !change.node.parents.isEmpty
        case .operation(let operation):
            return allows(operation, by: change, role: role, in: state, group: group)
        }
    }

    private static func allows(_ operation: GroupOperation, by change: LoggedChange, role: GroupRole?, in state: GroupState, group: GroupID) -> Bool {
        switch operation {
        case .create(let salt, _, let members):
            return change.node.parents.isEmpty && !state.created && groupID(creator: change.author, salt: salt) == group
                && members.count < Limits.groupMembers && members.allSatisfy(seated)
        case .add(let seat, _):
            guard state.created, state.members[seat.person] == nil, state.members.count < Limits.groupMembers, seated(seat), let role else { return false }
            return role == .admin || (role == .inviter && seat.role <= .member)
        case .remove(let person, _):
            return state.created && state.members[person] != nil && (role == .admin || person == change.author)
        case .role(let person, _):
            return state.created && state.members[person] != nil && role == .admin
        case .rename, .avatar:
            return state.created && role == .admin
        case .merge:
            return state.created && role != nil
        }
    }

    static func seated(_ seat: GroupSeat) -> Bool {
        seat.list.verified()?.person == seat.person
    }

    static func apply(_ change: LoggedChange, to state: inout GroupState) {
        guard let operation = change.operation else {
            guard case .move(let new, _) = change.node.step, let role = state.members.removeValue(forKey: change.author) else { return }
            state.members[new] = role
            state.moved[change.author] = new
            return
        }
        switch operation {
        case .create(_, let name, let members):
            state.created = true
            state.name = name
            for seat in members { state.members[seat.person] = seat.role }
            state.members[change.author] = .admin
        case .add(let seat, _):
            state.members[seat.person] = seat.role
            state.cuts[seat.person] = nil
        case .remove(let person, let positions):
            state.members[person] = nil
            state.cuts[person] = positions
        case .role(let person, let role):
            state.members[person] = role
        case .rename(let name):
            state.name = name
        case .avatar(let avatar):
            state.avatar = avatar
        case .merge:
            break
        }
    }
}
