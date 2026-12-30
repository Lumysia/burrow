import BurrowCore
import BurrowSync
import Foundation

struct GroupLimit: Sendable {
    let change: Int
    let person: PersonID
    let isOut: Bool
    let points: [LogPoint]

    func allows(_ dot: Dot) -> Bool {
        points.contains { $0.device == dot.device && dot.sequence <= $0.sequence }
    }
}

struct GroupRuling: Sendable {
    private(set) var counted = Past()
    private(set) var order: [Int] = []
    private(set) var limits: [GroupLimit] = []
    private(set) var grants: [Grant] = []
    private(set) var joinEnds: [GrantID: [Int]] = [:]
    private var grantEnds: [GrantID: [Int]] = [:]
    private var moves: [PersonID: (index: Int, new: PersonID)] = [:]
    private var earlier: [PersonID: PersonID] = [:]
    private(set) var state = GroupState()

    static func grants(by change: LoggedChange, at index: Int, _ place: Place, target: Seat?) -> [Grant] {
        func grant(_ seat: Int, _ person: PersonID, _ role: GroupRole, joins: Set<GrantID>? = nil) -> Grant {
            let id = GrantID(change: index, seat: seat)
            return Grant(id: id, place: Place(depth: place.depth, id: place.id, seat: seat), person: person, role: role, joins: joins ?? [id])
        }
        switch change.operation {
        case .create(_, _, let members): return [grant(0, change.author, .admin)] + members.enumerated().map { grant($0.offset + 1, $0.element.person, $0.element.role) }
        case .add(let seat, _): return [grant(0, seat.person, seat.role)]
        case .role(let person, let role, _): return target.map { [grant(0, person, role, joins: $0.joins)] } ?? []
        default: return []
        }
    }

    static func positions(_ points: [LogPoint]) -> [DeviceID: UInt64] {
        Dictionary(points.map { ($0.device, $0.sequence) }, uniquingKeysWith: max)
    }

    init() {}

    init(_ indices: [Int], in nodes: [GroupGraph.Admitted]) {
        let valid = indices.filter { nodes[$0].isValid }.sorted { nodes[$0].place < nodes[$1].place }
        var rest: [Int] = []
        for index in valid {
            if case .leave = nodes[index].change.operation { count(index, nodes) } else { rest.append(index) }
        }
        let moving = rest.filter { nodes[$0].change.operation == nil }
        for index in moving where stands(index, nodes) { count(index, nodes) }
        let judged = rest.filter { nodes[$0].change.operation != nil }.map { (index: $0, key: Key(nodes[$0])) }.sorted { $0.key < $1.key }
        for (index, _) in judged where stands(index, nodes) { count(index, nodes) }
        order.sort { nodes[$0].place < nodes[$1].place }
        limits.sort { nodes[$0.change].place < nodes[$1.change].place }
        state = settled(nodes)
    }

    private struct Key: Comparable {
        let isAdmin: Bool
        let rank: Place?
        let stepsDown: Bool
        let place: Place

        init(_ node: GroupGraph.Admitted) {
            let primary = node.seat?.primary
            isAdmin = primary.map { $0.role == .admin } ?? true
            rank = primary?.place
            stepsDown = if case .role(node.change.author, _, _) = node.change.operation { true } else { false }
            place = node.place
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.isAdmin != rhs.isAdmin { return lhs.isAdmin }
            if lhs.rank != rhs.rank {
                guard let left = lhs.rank, let right = rhs.rank else { return lhs.rank == nil }
                return left < right
            }
            return lhs.stepsDown != rhs.stepsDown ? lhs.stepsDown : lhs.place < rhs.place
        }
    }

    private func isOver(_ ends: [Int]?, for index: Int, _ nodes: [GroupGraph.Admitted]) -> Bool {
        ends?.contains { !nodes[$0].past.contains(index) } ?? false
    }

    private func stands(_ index: Int, _ nodes: [GroupGraph.Admitted]) -> Bool {
        let node = nodes[index]
        guard let seat = node.seat else { return true }
        let isMove = node.change.operation == nil
        func holds(_ joins: Set<GrantID>) -> Bool {
            joins.contains { (isMove || counted.contains($0.change)) && !isOver(joinEnds[$0], for: index, nodes) }
        }
        guard holds(seat.joins), seat.via.map(counted.contains) ?? true, !isOver(moves[node.change.author].map { [$0.index] }, for: index, nodes) else { return false }
        let operation: GroupOperation
        switch node.change.node.step {
        case .move(let new, _): return moves[new] == nil
        case .operation(.merge): return true
        case .operation(let other): operation = other
        }
        let held = seat.primary
        guard counted.contains(held.id.change), holds(held.joins), !isOver(grantEnds[held.id], for: index, nodes) else { return false }
        guard let target = node.target, GroupState.target(of: operation) != node.change.author else { return true }
        return !grants.contains { grant in
            grant.role == .admin && grant.place < held.place && !target.grants.contains { $0.id == grant.id } && !target.joins.isDisjoint(with: grant.joins)
                && grantEnds[grant.id] == nil && grant.joins.contains(where: isLive)
        }
    }

    private func isLive(_ join: GrantID) -> Bool { counted.contains(join.change) && joinEnds[join] == nil }

    private mutating func count(_ index: Int, _ nodes: [GroupGraph.Admitted]) {
        let node = nodes[index]
        let author = node.change.author
        counted.insert(index)
        order.append(index)
        grants += Self.grants(by: node.change, at: index, node.place, target: node.target)
        switch node.change.node.step {
        case .move(let new, _):
            moves[author] = (index, new)
            earlier[new] = author
        case .operation(.remove(let person, let positions)):
            for join in node.target?.joins ?? [] { joinEnds[join, default: []].append(index) }
            limits.append(GroupLimit(change: index, person: person, isOut: true, points: positions))
        case .operation(.leave(_, let ends)):
            for join in node.seat?.joins ?? [] { joinEnds[join, default: []].append(index) }
            limits.append(GroupLimit(change: index, person: author, isOut: true, points: ends.map(LogPoint.init)))
        case .operation(.role(let person, let role, let positions)):
            for grant in node.target?.grants ?? [] { grantEnds[grant.id, default: []].append(index) }
            if role < .member { limits.append(GroupLimit(change: index, person: person, isOut: false, points: positions)) }
        default:
            break
        }
    }

    func names(after person: PersonID) -> [PersonID] {
        var names = [person]
        while let next = moves[names[names.count - 1]]?.new { names.append(next) }
        return names
    }

    func names(of person: PersonID) -> [PersonID] {
        var first = person
        while let earlier = earlier[first] { first = earlier }
        return names(after: first)
    }

    private func settled(_ nodes: [GroupGraph.Admitted]) -> GroupState {
        var state = GroupState()
        var seated = Set<GrantID>()
        var dropped = Set<GrantID>()
        for index in order {
            let node = nodes[index]
            for grant in Self.grants(by: node.change, at: index, node.place, target: node.target) where grant.joins == [grant.id] {
                if seated.count < Limits.groupMembers { seated.insert(grant.id) } else { dropped.insert(grant.id) }
            }
            switch node.change.operation {
            case .create(_, let name, _): (state.created, state.name) = (true, name)
            case .rename(let name): state.name = name
            case .avatar(let avatar): state.avatar = avatar
            case .remove: seated.subtract(node.target?.joins ?? [])
            case .leave: seated.subtract(node.seat?.joins ?? [])
            default: break
            }
        }
        state.moved = moves.mapValues(\.new)
        let arrivals = Dictionary(uniqueKeysWithValues: moves.values.map { ($0.new, $0.index) })
        for grant in grants.sorted(by: { $0.place < $1.place }) where grantEnds[grant.id] == nil && grant.joins.contains(where: { isLive($0) && !dropped.contains($0) }) {
            let person = names(after: grant.person).last ?? grant.person
            state.seats[person, default: Seat(grants: [], via: nil)].grants.append(grant)
            if grant.person != person { state.seats[person]?.via = arrivals[person] }
        }
        return state
    }
}
