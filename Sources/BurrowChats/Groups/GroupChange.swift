import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation

package struct GroupSeat: Hashable, Sendable, Codable {
    package let person: PersonID
    package let role: GroupRole
    package let list: SignedDeviceList

    var isSigned: Bool { list.verified()?.person == person }
}

package enum GroupOperation: Hashable, Sendable, Codable {
    case create(salt: Data, name: String, members: [GroupSeat])
    case add(seat: GroupSeat, positions: [LogPoint])
    case remove(person: PersonID, positions: [LogPoint])
    case leave(positions: [LogPoint], ends: [LogEnd])
    case role(person: PersonID, role: GroupRole, positions: [LogPoint])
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
    let time: HybridTime
    let node: GroupNode

    init(author: PersonID, dot: Dot, time: HybridTime, node: GroupNode) {
        id = GroupGraph.id(of: dot, node)
        self.author = author
        self.dot = dot
        self.time = time
        self.node = node
    }

    var operation: GroupOperation? {
        guard case .operation(let operation) = node.step else { return nil }
        return operation
    }

    var isSigned: Bool {
        switch operation {
        case .create(_, _, let seats): seats.allSatisfy(\.isSigned)
        case .add(let seat, _): seat.isSigned
        default: true
        }
    }

    var isDeparture: Bool {
        switch operation {
        case .remove, .leave: true
        default: false
        }
    }

    var lists: [SignedDeviceList] {
        switch node.step {
        case .operation(.create(_, _, let seats)): seats.map(\.list)
        case .operation(.add(let seat, _)): [seat.list]
        case .move(_, let list): [list]
        default: []
        }
    }

    var named: [PersonID] {
        switch node.step {
        case .operation(.create(_, _, let seats)): [author] + seats.map(\.person)
        case .operation(.add(let seat, _)): [seat.person]
        case .move(let new, _): [new]
        default: []
        }
    }
}
