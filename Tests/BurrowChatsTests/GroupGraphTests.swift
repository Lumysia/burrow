import BurrowCore
@testable import BurrowChats
@testable import BurrowPeople
@testable import BurrowSync
import Foundation
import Testing

@Suite(.timeLimit(.minutes(2)))
struct GroupGraphTests {
    struct Crew {
        struct Member {
            let peer: PeerDevice
            let list: SignedDeviceList
        }

        static let salt = Data(repeating: 7, count: 16)

        let members: [Member]
        let group: GroupID
        private(set) var written: [LoggedChange] = []

        init(_ count: Int, roles: [GroupRole]) throws {
            members = try (0..<count).map { _ in
                let created = try LocalPerson.create(at: 1_700_000_000_000)
                return Member(peer: created.person.peer, list: created.list)
            }
            let create = GroupOperation.create(salt: Self.salt, name: "Hike", members: zip(members.dropFirst(), roles).map { GroupSeat(person: $0.peer.person, role: $1, list: $0.list) })
            group = try #require(GroupGraph.groupID(creator: members[0].peer, create))
            write(0, create, after: [])
        }

        func person(_ index: Int) -> PersonID { members[index].peer.person }

        func seat(_ index: Int, _ role: GroupRole) -> GroupSeat {
            GroupSeat(person: person(index), role: role, list: members[index].list)
        }

        func dot(_ index: Int, _ sequence: UInt64) -> Dot { Dot(device: members[index].peer.device, sequence: sequence) }

        func point(_ index: Int, _ sequence: UInt64) -> LogPoint { LogPoint(device: members[index].peer.device, sequence: sequence) }

        @discardableResult
        mutating func write(_ author: Int, _ operation: GroupOperation, after parents: [Digest]) -> Digest {
            write(author, GroupNode(GroupChange(parents: parents, operation: operation)))
        }

        @discardableResult
        mutating func write(_ author: Int, _ node: GroupNode, at sequence: UInt64? = nil) -> Digest {
            let device = members[author].peer.device
            let dot = Dot(device: device, sequence: sequence ?? UInt64(written.filter { $0.dot.device == device }.count) + 1)
            let time = HybridTime(milliseconds: UInt64(written.count), counter: 0, device: device)
            written.append(LoggedChange(author: members[author].peer.person, dot: dot, time: time, node: node))
            return written[written.count - 1].id
        }

        func graph(_ changes: [LoggedChange]? = nil) -> GroupGraph {
            var graph = GroupGraph(group: group)
            for change in changes ?? written { graph.insert([change]) }
            return graph
        }

        func roles(_ graph: GroupGraph) -> [Int: GroupRole] {
            Dictionary(uniqueKeysWithValues: members.indices.compactMap { index in graph.state.members[person(index)].map { (index, $0) } })
        }
    }

    struct Outcome: Equatable {
        struct Held: Equatable {
            let place: Place
            let person: PersonID
            let role: GroupRole
            let joins: Set<Digest>
        }

        let name: String
        let avatar: FileRef?
        let moved: [PersonID: PersonID]
        let seats: [PersonID: [Held]]
        let arrivals: [PersonID: Digest]

        init(_ graph: GroupGraph) {
            func id(_ index: Int) -> Digest { graph.nodes[index].change.id }
            let state = graph.state
            (name, avatar, moved) = (state.name, state.avatar, state.moved)
            seats = state.seats.mapValues { seat in seat.grants.map { Held(place: $0.place, person: $0.person, role: $0.role, joins: Set($0.joins.map { id($0.change) })) } }
            arrivals = state.seats.compactMapValues { $0.via.map(id) }
        }
    }

    @Test func anAdminWhoWasDemotedCannotUseTheirOldPlaceInTheHistory() throws {
        var crew = try Crew(3, roles: [.admin, .member])
        let start = crew.written[0].id
        crew.write(0, .role(person: crew.person(1), role: .member, positions: []), after: [start])
        let rename = crew.write(1, .rename("mine"), after: [start])
        crew.write(1, .role(person: crew.person(1), role: .admin, positions: []), after: [rename])
        crew.write(1, .remove(person: crew.person(2), positions: []), after: [rename])
        let graph = crew.graph()
        #expect(crew.roles(graph) == [0: .admin, 1: .member, 2: .member])
        #expect(graph.state.name == "Hike")
        #expect(graph.heads == [crew.written[1].id])
    }

    @Test func anAdminWhoWasRemovedRemovesNobodyFromTheirOldPlaceInTheHistory() throws {
        var crew = try Crew(4, roles: [.admin, .admin, .member])
        let start = crew.written[0].id
        crew.write(2, .remove(person: crew.person(3), positions: []), after: [start])
        crew.write(0, .remove(person: crew.person(1), positions: []), after: [start])
        for victim in [0, 2, 3] { crew.write(1, .remove(person: crew.person(victim), positions: []), after: [start]) }
        #expect(crew.roles(crew.graph()) == [0: .admin, 2: .admin])
    }

    @Test func ofTwoAdminsRemovingEachOtherTheOneWhoWasAdminFirstStays() throws {
        var crew = try Crew(3, roles: [.member, .admin])
        let start = crew.written[0].id
        let promoted = crew.write(0, .role(person: crew.person(1), role: .admin, positions: []), after: [start])
        crew.write(1, .remove(person: crew.person(2), positions: []), after: [promoted])
        crew.write(2, .remove(person: crew.person(1), positions: []), after: [promoted])
        #expect(crew.roles(crew.graph()) == [0: .admin, 2: .admin])
    }

    @Test func anAdminManagesOnlyThoseWhoBecameAdminLater() throws {
        var crew = try Crew(3, roles: [.member, .admin])
        let promoted = crew.write(0, .role(person: crew.person(1), role: .admin, positions: []), after: [crew.written[0].id])
        let state = crew.graph().state
        #expect(state.manages(crew.person(0), crew.person(1)) && state.manages(crew.person(2), crew.person(1)))
        #expect(!state.manages(crew.person(1), crew.person(2)) && !state.manages(crew.person(1), crew.person(0)) && !state.manages(crew.person(1), crew.person(1)))
        crew.write(1, .remove(person: crew.person(0), positions: []), after: [promoted])
        crew.write(1, .role(person: crew.person(2), role: .reader, positions: []), after: [promoted])
        #expect(crew.roles(crew.graph()) == [0: .admin, 1: .admin, 2: .admin])
    }

    @Test func whoeverLeavesIsOutWhateverHappensMeanwhile() throws {
        var crew = try Crew(3, roles: [.member, .admin])
        let start = crew.written[0].id
        crew.write(1, .leave(positions: [], ends: []), after: [start])
        crew.write(0, .role(person: crew.person(1), role: .admin, positions: []), after: [start])
        #expect(crew.roles(crew.graph()) == [0: .admin, 2: .admin])
        let again = crew.write(2, .add(seat: crew.seat(1, .reader), positions: []), after: crew.graph().heads)
        #expect(crew.graph().heads == [again])
        #expect(crew.roles(crew.graph()) == [0: .admin, 1: .reader, 2: .admin])
    }

    @Test func aMoveTakesTheSeatAndTheOldIdentityChangesNothingMore() throws {
        var crew = try Crew(4, roles: [.admin, .member])
        let start = crew.written[0].id
        let moved = crew.write(1, GroupNode(parents: [start], step: .move(to: crew.person(3), list: crew.members[3].list)))
        crew.write(1, .remove(person: crew.person(2), positions: []), after: [start])
        crew.write(1, GroupNode(parents: [start], step: .move(to: crew.person(1), list: crew.members[1].list)))
        crew.write(3, .rename("Ours"), after: [moved])
        let graph = crew.graph()
        #expect(crew.roles(graph) == [0: .admin, 2: .member, 3: .admin])
        #expect(graph.state.name == "Ours")
        crew.write(0, .remove(person: crew.person(1), positions: []), after: [start])
        #expect(crew.roles(crew.graph()) == [0: .admin, 2: .member])
    }

    @Test func whoAddedSomeoneIsKnownAfterEitherOfThemMoves() throws {
        var crew = try Crew(5, roles: [.admin])
        let start = crew.written[0].id
        let added = crew.write(1, .add(seat: crew.seat(2, .member), positions: []), after: [start])
        #expect(crew.graph().adder(of: crew.person(2)) == crew.person(1))
        let moved = crew.write(2, GroupNode(parents: [added], step: .move(to: crew.person(3), list: crew.members[3].list)))
        #expect(crew.graph().adder(of: crew.person(3)) == crew.person(1))
        crew.write(1, GroupNode(parents: [moved], step: .move(to: crew.person(4), list: crew.members[4].list)))
        #expect(crew.graph().adder(of: crew.person(3)) == crew.person(4))
    }

    @Test func whoeverIsOutPostsUnderNoneOfTheirEarlierIdentities() throws {
        var crew = try Crew(4, roles: [.admin, .member])
        let start = crew.written[0].id
        let moved = crew.write(2, GroupNode(parents: [start], step: .move(to: crew.person(3), list: crew.members[3].list)))
        crew.write(0, .remove(person: crew.person(3), positions: [crew.point(2, 5)]), after: [moved])
        let graph = crew.graph()
        #expect(graph.allowsPost(by: crew.person(2), crew.dot(2, 5), at: start))
        #expect(!graph.allowsPost(by: crew.person(2), crew.dot(2, 6), at: start))
        #expect(Set(graph.former.keys) == [crew.person(2), crew.person(3)])
    }

    @Test func aPostNeedsAPosterSeatThatCountsAndNoLaterLimit() throws {
        var crew = try Crew(4, roles: [.admin, .member, .reader])
        let start = crew.written[0].id
        let writer = crew.person(2)
        #expect(crew.graph().allowsPost(by: writer, crew.dot(2, 9), at: start))
        #expect(!crew.graph().allowsPost(by: crew.person(3), crew.dot(3, 1), at: start))
        #expect(!crew.graph().allowsPost(by: writer, crew.dot(2, 9), at: GroupGraph.id(of: crew.dot(0, 99), GroupNode(parents: [start], step: .operation(.merge)))))

        let muted = crew.write(0, .role(person: writer, role: .reader, positions: [crew.point(2, 5)]), after: [start])
        #expect(crew.graph().allowsPost(by: writer, crew.dot(2, 5), at: start))
        #expect(!crew.graph().allowsPost(by: writer, crew.dot(2, 6), at: start))
        let back = crew.write(0, .role(person: writer, role: .member, positions: []), after: [muted])
        #expect(crew.graph().allowsPost(by: writer, crew.dot(2, 7), at: back))
        #expect(!crew.graph().allowsPost(by: writer, crew.dot(2, 7), at: start))

        crew.write(0, .remove(person: crew.person(1), positions: []), after: [back])
        let promoted = crew.write(1, .role(person: crew.person(3), role: .member, positions: []), after: [start])
        #expect(!crew.graph().allowsPost(by: crew.person(3), crew.dot(3, 1), at: promoted))
    }

    @Test func someoneWhoLeftReadsNothingWrittenAfterwardsWhateverTheyClaimedToHaveSeen() throws {
        var crew = try Crew(2, roles: [.member])
        let start = crew.written[0].id
        let left = crew.write(1, .leave(positions: [crew.point(0, 1_000)], ends: []), after: [start])
        crew.write(0, .add(seat: crew.seat(1, .member), positions: [crew.point(0, 20)]), after: [left])
        let windows = crew.graph().windows(of: crew.person(1))
        func entry(_ sequence: UInt64, _ basis: Digest) -> EntryBody {
            EntryBody(scope: .group(crew.group), author: crew.members[0].peer.device, sequence: sequence, previous: nil, basis: basis, time: HybridTime(milliseconds: 1, counter: 0, device: crew.members[0].peer.device), content: .pruned([], before: nil))
        }
        #expect(windows.allows(entry(3, start)) && windows.allows(entry(21, left)))
        #expect(!windows.allows(entry(12, left)))
    }

    @Test func aChainedCreateSeatsAGroupOfTheLargestSize() throws {
        let crew = try Crew(Limits.groupMembers, roles: [])
        let seats = (1..<Limits.groupMembers).map { crew.seat($0, .member) }
        let changes = try GroupService.creation(salt: Crew.salt, name: "Hike", seats: seats, by: crew.members[0].peer.device)
        #expect(changes.count > 1)
        var graph = GroupGraph(group: try #require(GroupGraph.groupID(creator: crew.members[0].peer, changes[0].operation)))
        for (offset, change) in changes.enumerated() {
            _ = try ChatKinds.payload(GroupBook.change, change)
            let dot = crew.dot(0, UInt64(offset) + 1)
            graph.insert([LoggedChange(author: crew.person(0), dot: dot, time: HybridTime(milliseconds: 0, counter: 0, device: dot.device), node: GroupNode(change))])
        }
        #expect(graph.state.members.count == Limits.groupMembers)
    }

    @Test func bothVersionsOfAForkedChangeCountAsConcurrentOnes() throws {
        var crew = try Crew(3, roles: [.admin, .member])
        let start = crew.written[0].id
        let first = crew.write(1, GroupNode(GroupChange(parents: [start], operation: .rename("One"))), at: 1)
        let second = crew.write(1, GroupNode(GroupChange(parents: [start], operation: .role(person: crew.person(2), role: .reader, positions: []))), at: 1)
        #expect(first != second)
        #expect(crew.graph().missing(from: [first, second]).isEmpty)
        #expect(crew.graph(Array(crew.written.prefix(2))).missing(from: [first, second]) == [second])
        #expect(crew.graph().state.name == "One")
        #expect(crew.roles(crew.graph()) == [0: .admin, 1: .admin, 2: .reader])
    }

    @Test func concurrentAddsAtTheCapSeatOnlyTheFirstForGood() throws {
        var crew = try Crew(Limits.groupMembers + 1, roles: [.admin] + Array(repeating: .member, count: Limits.groupMembers - 3))
        let start = crew.written[0].id
        try #require(crew.graph().state.members.count == Limits.groupMembers - 1)
        let last = [Limits.groupMembers - 1, Limits.groupMembers]
        let adds = [crew.write(0, .add(seat: crew.seat(last[0], .member), positions: []), after: [start]), crew.write(1, .add(seat: crew.seat(last[1], .member), positions: []), after: [start])]
        let seated = try #require(last.first { crew.graph().state.members[crew.person($0)] != nil })
        #expect(crew.graph().state.members.count == Limits.groupMembers)
        crew.write(0, .remove(person: crew.person(2), positions: []), after: adds)
        #expect(crew.graph().state.members.count == Limits.groupMembers - 1)
        #expect(last.filter { crew.graph().state.members[crew.person($0)] != nil } == [seated])
    }

    @Test(arguments: 1...12) func changesInAnyOrderOfArrivalGiveOneGroup(_ seed: UInt64) throws {
        var random = Seeded(seed)
        var crew = try Crew(6, roles: [.admin, .admin, .inviter, .member])
        for _ in 0..<40 {
            let known = crew.written.map(\.id).filter { _ in Int.random(in: 0..<3, using: &random) > 0 }
            var parents: [Digest] = []
            for _ in 0..<Int.random(in: 1...2, using: &random) { parents.append(known.randomElement(using: &random) ?? crew.written[0].id) }
            if Bool.random(using: &random) { parents = crew.graph().heads }
            let (author, target) = (Int.random(in: 0..<6, using: &random), Int.random(in: 0..<6, using: &random))
            let role = try #require(GroupRole.allCases.randomElement(using: &random))
            switch Int.random(in: 0..<10, using: &random) {
            case 0...2: crew.write(author, .role(person: crew.person(target), role: role, positions: []), after: parents)
            case 3...4: crew.write(author, .remove(person: crew.person(target), positions: []), after: parents)
            case 5...6: crew.write(author, .add(seat: crew.seat(target, role), positions: []), after: parents)
            case 7: crew.write(author, .leave(positions: [], ends: []), after: parents)
            case 8: crew.write(author, GroupNode(parents: parents, step: .move(to: crew.person(target), list: crew.members[target].list)))
            default: crew.write(author, .merge, after: parents)
            }
        }
        let expected = crew.graph()
        for _ in 0..<6 {
            var whole = GroupGraph(group: crew.group)
            whole.insert(crew.written.shuffled(using: &random))
            for graph in [crew.graph(crew.written.shuffled(using: &random)), whole] {
                #expect(Outcome(graph) == Outcome(expected))
                #expect(graph.heads == expected.heads)
                #expect(graph.former == expected.former)
                #expect(graph.named == expected.named)
            }
        }
        let next = crew.write(0, .merge, after: expected.heads)
        let merged = crew.graph()
        if expected.state.members[crew.person(0)] != nil {
            #expect(merged.state(at: next)?.members == merged.state.members)
            #expect(merged.heads == [next])
        }
    }
}

struct Seeded: RandomNumberGenerator {
    private var state: UInt64

    init(_ seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xbf58_476d_1ce4_e5b9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94d0_49bb_1331_11eb
        return mixed ^ (mixed >> 31)
    }
}
