import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation

struct GroupGraph: Sendable {
    struct Admitted: Sendable {
        let change: LoggedChange
        let place: Place
        let past: Past
        let seat: Seat?
        let target: Seat?
        let isValid: Bool
        let after: GroupState
    }

    let group: GroupID
    private(set) var ruling = GroupRuling()
    private(set) var nodes: [Admitted] = []
    private(set) var named: Set<PersonID> = []
    private var indices: [Digest: Int] = [:]
    private var waiting: [Digest: [LoggedChange]] = [:]
    private var arrived: [Digest: Dot] = [:]

    init(group: GroupID) {
        self.group = group
    }

    static func id(of dot: Dot, _ node: GroupNode) -> Digest {
        Suite.one.digest(.groupChange, (try? Wire.encode(dot)) ?? Data(), (try? Wire.encode(node)) ?? Data())
    }

    static func groupID(creator: PeerDevice, _ create: GroupOperation) -> GroupID? {
        guard let bytes = try? Wire.encode(create) else { return nil }
        return try? GroupID(bytes: Suite.one.digest(.groupID, creator.person.bytes, creator.device.bytes, bytes).bytes)
    }

    var state: GroupState { ruling.state }

    var creator: PersonID? {
        ruling.order.first { nodes[$0].change.node.parents.isEmpty }.map { nodes[$0].change.author }
    }

    var heads: [Digest] {
        var covered = Past()
        var heads: [Digest] = []
        for index in ruling.order.reversed() {
            if !covered.contains(index) { heads.append(nodes[index].change.id) }
            covered.formUnion(nodes[index].past)
        }
        return heads.sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
    }

    func knows(_ id: Digest) -> Bool { indices[id] != nil }

    func place(of id: Digest) -> Dot? { arrived[id] }

    func missing(from heads: [Digest]) -> [Digest] {
        Set(waiting.keys).union(heads).filter { arrived[$0] == nil }.sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
    }

    func counts(_ id: Digest) -> Bool { indices[id].map(ruling.counted.contains) ?? false }

    func adder(of person: PersonID) -> PersonID? {
        ruling.order.last { index in
            guard ruling.counted.contains(index) else { return false }
            return switch nodes[index].change.operation {
            case .create(_, _, let seats): seats.contains { $0.person == person }
            case .add(let seat, _): seat.person == person
            default: false
            }
        }.map { nodes[$0].change.author }
    }

    func state(at basis: Digest) -> GroupState? {
        indices[basis].map { nodes[$0].after }
    }

    mutating func insert(_ changes: [LoggedChange]) {
        var arriving = Array(changes.reversed())
        let before = nodes.count
        for change in changes { arrived[change.id] = change.dot }
        while let next = arriving.popLast() {
            guard indices[next.id] == nil else { continue }
            if let missing = next.node.parents.first(where: { indices[$0] == nil }) {
                if waiting[missing]?.contains(where: { $0.id == next.id }) != true { waiting[missing, default: []].append(next) }
                continue
            }
            admit(next)
            arriving += waiting.removeValue(forKey: next.id) ?? []
        }
        if nodes.count > before { ruling = GroupRuling(Array(nodes.indices), in: nodes) }
    }

    private mutating func admit(_ change: LoggedChange) {
        let parents = Set(change.node.parents.compactMap { indices[$0] })
        var past = Past()
        for parent in parents { past.formUnion(nodes[parent].past) }
        let latest = parents.filter { !past.contains($0) }
        for parent in latest { past.insert(parent) }
        let view = latest.count > 1 ? GroupRuling(past.indices, in: nodes).state : latest.first.map { nodes[$0].after } ?? GroupState()
        let place = Place(depth: (parents.map { nodes[$0].place.depth }.max() ?? -1) + 1, id: change.id, seat: 0)
        let isValid = view.allows(change, in: group) && change.isSigned
        var after = view
        if isValid {
            after.apply(change, at: nodes.count, place)
            named.formUnion(change.named)
        }
        indices[change.id] = nodes.count
        nodes.append(Admitted(change: change, place: place, past: past, seat: view.seats[change.author], target: change.operation.flatMap(GroupState.target).flatMap { view.seats[$0] }, isValid: isValid, after: after))
    }

    private func sees(_ basis: Int, _ change: Int) -> Bool { basis == change || nodes[basis].past.contains(change) }

    func allowsPost(by person: PersonID, _ dot: Dot, at basis: Digest) -> Bool {
        guard let basis = indices[basis], let seat = nodes[basis].after.seats[person],
              seat.grants.contains(where: { $0.role >= .member && ruling.counted.contains($0.id.change) })
        else { return false }
        return ruling.limits.allSatisfy { limit in
            sees(basis, limit.change) || limit.allows(dot) || !ruling.names(after: limit.person).contains(person)
        }
    }

    private var absences: [(person: PersonID, limit: GroupLimit)] {
        ruling.limits.filter(\.isOut).flatMap { limit in ruling.names(after: limit.person).map { ($0, limit) } }
            .filter { state.seats[$0.0] == nil && state.moved[$0.0] == nil }
    }

    var former: [PersonID: LogCut] {
        absences.reduce(into: [:]) { former, absence in former[absence.person, default: LogCut()].extend(through: absence.limit.positions, to: absence.limit.ends) }
    }

    func left(_ person: PersonID) -> HybridTime? {
        absences.filter { $0.person == person }.map { nodes[$0.limit.change].change.time }.max()
    }

    func windows(of person: PersonID) -> ReaderWindows {
        let joins = ruling.grants.filter { $0.joins == [$0.id] && ruling.names(after: $0.person).contains(person) }.sorted { $0.place < $1.place }
        return ReaderWindows(periods: joins.map { join in
            let from: [DeviceID: UInt64] = if case .add(_, let positions) = nodes[join.id.change].change.operation { GroupRuling.positions(positions) } else { [:] }
            guard let ends = ruling.joinEnds[join.id] else { return .init(from: from, through: nil) }
            var through: [DeviceID: UInt64] = [:]
            var closed = Set<Digest>()
            for end in ends {
                switch nodes[end].change.operation {
                case .remove(_, let positions):
                    through.merge(GroupRuling.positions(positions), uniquingKeysWith: max)
                case .leave(let positions, _):
                    through.merge(GroupRuling.positions(positions), uniquingKeysWith: max)
                    closed.formUnion(nodes.indices.filter { sees($0, end) }.map { nodes[$0].change.id })
                default:
                    break
                }
            }
            return .init(from: from, through: through, closed: closed)
        })
    }

    func rosterWindows(of person: PersonID) -> ReaderWindows? {
        let ends = absences.filter { $0.person == person }.map(\.limit.change)
        guard !ends.isEmpty else { return nil }
        let read = nodes.indices.filter { index in ends.contains { sees($0, index) } }.map { nodes[$0].change.dot }
        return ReaderWindows(periods: [.init(from: [:], through: Dictionary(read.map { ($0.device, $0.sequence) }, uniquingKeysWith: max))])
    }

    func membershipChanges(outside basis: Digest?) -> [LoggedChange] {
        let basis = basis.flatMap { indices[$0] }
        return ruling.order.filter { index in basis.map { !sees($0, index) } ?? true }.map { nodes[$0].change }.filter { change in
            switch change.operation {
            case .create, .add: true
            default: change.isDeparture
            }
        }
    }
}
