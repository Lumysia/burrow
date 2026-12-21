import BurrowCore
@testable import BurrowChats
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowTestWorld
import Foundation
import GRDB
import Testing

@Suite(.timeLimit(.minutes(2)))
struct GroupTests {
    let world = chatsWorld()

    func texts(_ node: World.Node, _ group: GroupID) async throws -> [String] {
        try await node.messages(.group(group)).compactMap { if case .text(let text) = $0.content { text } else { nil } }
    }

    func held(_ node: World.Node, from author: World.Node, in group: GroupID) async throws -> [UInt64] {
        try await node.engine.database { db in
            try Int64.fetchAll(db, sql: "SELECT sequence FROM sync_entries WHERE scope = ? AND author = ?", arguments: [LogScope.group(group).key, author.peer.device.bytes]).map(UInt64.init)
        }
    }

    func secrets(_ node: World.Node, _ group: GroupID) async throws -> [Data] {
        try await node.engine.database { db in try Data.fetchAll(db, sql: "SELECT secret FROM group_secrets WHERE grp = ?", arguments: [group.bytes]) }
    }

    func cards(_ secrets: [Data], of node: World.Node) async -> [AddressCard] {
        let today = FindingSlot.day(at: world.now)
        var cards: [AddressCard] = []
        for secret in secrets {
            for day in [today, today - 1] {
                let slot = FindingSlot.group(secret, device: node.peer.device, day: day)
                cards += await world.boards.get(slot.board).compactMap { slot.open($0.value) }
            }
        }
        return cards
    }

    func finder(for node: World.Node) async -> FriendAddresses {
        let finder = await world.resolver(for: node)
        await finder.attach(groups: node.chat.groupService)
        return finder
    }

    func threeInAGroup() async throws -> (World.Node, World.Node, World.Node, GroupID) {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ben, ana)
        try await world.befriend(cy, ana)
        let id = try await ana.groups.create(name: "Hike", members: [GroupMember(person: ben.peer.person, role: .member), GroupMember(person: cy.peer.person, role: .member)])
        try await until { await group(ben, id)?.myRole == .member }
        try await until { await group(cy, id)?.myRole == .member }
        try await until { await finder(for: ben).address(of: cy.peer) != nil }
        return (ana, ben, cy, id)
    }

    func group(_ node: World.Node, _ id: GroupID) async -> ChatGroup? {
        await MainActor.run { node.directory.groups[id] }
    }

    @Test
    func membersWhoAreNotFriendsTalkThroughTheGroup() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ben, ana)
        try await world.befriend(cy, ana)
        let id = try await ana.groups.create(name: "Climbing", members: [GroupMember(person: ben.peer.person, role: .member), GroupMember(person: cy.peer.person, role: .reader)])
        try await until { await group(ben, id)?.myRole == .member }
        try await until { await group(cy, id)?.name == "Climbing" }
        await #expect(throws: BurrowError.notAllowed) { try await cy.conversations.send(Draft(.text("can I?")), to: .group(id)) }
        await #expect(throws: BurrowError.notAllowed) { try await ben.groups.add(cy.peer.person, as: .admin, to: id) }
        _ = try await ben.conversations.send(Draft(.text("rope check at six")), to: .group(id))
        try await until { try await texts(cy, id) == ["rope check at six"] }
        #expect(await cy.item(.group(id))?.title == .group("Climbing"))
        #expect(await cy.item(.group(id))?.lastSender == .stranger(shortCode: ben.peer.person.shortCode))
    }

    @Test
    func readingAGroupLeavesNothingUnreadWhateverPartOfItWasLoaded() async throws {
        let (ana, ben, cy, id) = try await threeInAGroup()
        let scope = Scope.group(id)
        await cy.setOnline(false)
        _ = try await cy.conversations.send(Draft(.text("late")), to: scope)
        world.advance(seconds: 60)
        for number in 0..<60 {
            _ = try await ana.conversations.send(Draft(.text("m\(number)")), to: scope)
        }
        try await until { await ben.item(scope)?.unread == 60 }
        let view = await ben.conversations.open(scope)
        try await view.loadOlder()
        try #require(await MainActor.run { view.messages.filter { !$0.isRead }.count } == 50)

        try await ben.conversations.markRead(in: scope)
        #expect(await ben.item(scope)?.unread == 0)
        #expect(await MainActor.run { view.messages.allSatisfy(\.isRead) })

        await cy.setOnline(true)
        await cy.engine.catchUp()
        try await until { await ben.item(scope)?.unread == 1 }
        #expect(await MainActor.run { view.messages.allSatisfy(\.isRead) })
        try await ben.conversations.markRead(in: scope)
        #expect(await ben.item(scope)?.unread == 0)
    }

    @Test
    func aNewcomerGetsNothingFromBeforeItsAddAndARemovedMemberNothingAfter() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let dan = try await world.person(named: "Dan")
        try await world.befriend(ben, ana)
        try await world.befriend(dan, ana)
        let id = try await ana.groups.create(name: "Trip", members: [GroupMember(person: ben.peer.person, role: .member)])
        try await until { await group(ben, id)?.myRole == .member }
        for text in ["one", "two", "three"] { _ = try await ana.conversations.send(Draft(.text(text)), to: .group(id)) }
        try await until { try await texts(ben, id).count == 3 }
        let before = try await held(ana, from: ana, in: id).max() ?? 0

        await dan.setOnline(false)
        try await ana.groups.add(dan.peer.person, as: .member, to: id)
        _ = try await ana.conversations.send(Draft(.text("welcome")), to: .group(id))
        world.advance(seconds: 60)
        await dan.setOnline(true)
        try await until { try await texts(dan, id) == ["welcome"] }
        #expect(try await dan.messages(.group(id)).map(\.arrival) == [.live])
        if let draft = try await ana.engine.draft(for: dan.peer, route: CarrierRoute("test")) { _ = await dan.engine.receive(draft.sealed) }
        #expect(try await held(dan, from: ana, in: id).allSatisfy { $0 > before })
        let history = await dan.engine.history
        try await until { await MainActor.run { history.state(of: .group(id)) } == .complete }

        await ben.setOnline(false)
        try await ana.groups.remove(ben.peer.person, from: id)
        _ = try await ana.conversations.send(Draft(.text("secret")), to: .group(id))
        _ = try await ben.conversations.send(Draft(.text("late")), to: .group(id))
        await ben.setOnline(true)
        try await until { await group(ben, id)?.myRole == nil }
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await !texts(ben, id).contains("secret"))
        #expect(try await !texts(ana, id).contains("late"))
        #expect(try await !texts(dan, id).contains("late"))
    }

    @Test
    func aRemovalBeatsWhatTheRemovedDidMeanwhileAndMutualRemovalsRemoveBoth() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let cy = try await world.person(named: "Cy")
        try await world.befriend(ben, ana)
        try await world.befriend(cy, ana)
        let id = try await ana.groups.create(name: "Board", members: [GroupMember(person: ben.peer.person, role: .admin), GroupMember(person: cy.peer.person, role: .admin)])
        try await until { await group(cy, id)?.myRole == .admin }
        try await until { await group(ben, id)?.myRole == .admin }

        await cy.setOnline(false)
        try await ana.groups.remove(cy.peer.person, from: id)
        try await cy.groups.rename(id, to: "Cy's board")
        await cy.setOnline(true)
        try await until { await group(cy, id)?.myRole == nil }
        try await until { await group(ben, id)?.members.map(\.person).contains(cy.peer.person) == false }
        #expect(await group(ben, id)?.name == "Board")

        await ben.setOnline(false)
        try await ana.groups.remove(ben.peer.person, from: id)
        try await ben.groups.remove(ana.peer.person, from: id)
        await ben.setOnline(true)
        try await until { await group(ana, id)?.members.isEmpty == true }
        try await until { await group(ben, id)?.members.isEmpty == true }
    }

    @Test
    func aMembersNewIdentityTakesTheSeatWhileTheOldDevicesStillVerify() async throws {
        let ana = try await world.person(named: "Ana")
        let cy = try await world.person(named: "Cy")
        let created = try LocalPerson.create(at: world.now)
        let secrets = MemorySecrets()
        let wiring = Wiring(store: try Store.inMemory(schemas: world.schemas), secrets: secrets, boards: world.boards) { [world] local, _, _ in world.network.node(for: local.peer) }
        let ben = try await world.node(created.person, list: created.list, wiring: wiring)
        try await world.meet([ana, ben, cy])
        try await world.befriend(ben, ana)
        try await world.befriend(cy, ana)
        let id = try await ana.groups.create(name: "Crew", members: [GroupMember(person: ben.peer.person, role: .member), GroupMember(person: cy.peer.person, role: .member)])
        try await until { await group(ben, id)?.myRole == .member }
        try await until { await group(cy, id)?.myRole == .member }
        _ = try await ben.conversations.send(Draft(.text("before")), to: .group(id))
        try await until { try await texts(cy, id) == ["before"] }

        _ = try await ben.people.replaceRoot()
        let new = try #require(try ben.people.book.moved(ben.peer.person)?.new)
        try await until { await group(cy, id)?.members.first { $0.person == new }?.role == .member }
        #expect(await group(cy, id)?.members.contains { $0.person == ben.peer.person } == false)

        await ben.close()
        let reopened = try #require(try LocalPerson.load(from: wiring.store, secrets: secrets))
        let newBen = try await world.node(reopened, list: nil, wiring: wiring)
        try await world.meet([ana, newBen, cy])
        try await until { await group(newBen, id)?.myRole == .member }
        world.advance(seconds: 1)
        _ = try await newBen.conversations.send(Draft(.text("after")), to: .group(id))
        try await until { try await texts(cy, id) == ["before", "after"] }

        let cyPhone = try await world.device(of: cy)
        try await until { try await texts(cyPhone, id) == ["before", "after"] }
    }

    @Test
    func membersWhoAreNotFriendsFindEachOtherAndARemovedMemberCannot() async throws {
        let (ana, ben, cy, id) = try await threeInAGroup()
        try await ana.groups.remove(ben.peer.person, from: id)
        try await until { await cards(try await secrets(ben, id), of: cy).isEmpty }
        try await until { await !cards(await cy.chat.groupService.publishing(), of: cy).isEmpty }
        #expect(Set(await cy.chat.groupService.publishing()).isDisjoint(with: try await secrets(ben, id)))
        #expect(await finder(for: ben).address(of: cy.peer) == nil)
    }

    @Test
    func aMemberWhoLeavesNeverLearnsTheNextSecret() async throws {
        let (_, ben, cy, id) = try await threeInAGroup()
        try await ben.groups.leave(id)
        try await until(.seconds(30)) { await cards(try await secrets(ben, id), of: cy).isEmpty }
        try await until { await !cards(await cy.chat.groupService.publishing(), of: cy).isEmpty }
        #expect(Set(await cy.chat.groupService.publishing()).isDisjoint(with: try await secrets(ben, id)))
    }

    @Test
    func aParcelReachesAMemberWhoIsNotAFriend() async throws {
        let (_, ben, cy, id) = try await threeInAGroup()
        try await until { await ben.people.membership.sealingKey(of: cy.peer) != nil }
        await cy.setOnline(false)
        _ = try await ben.conversations.send(Draft(.text("parcel")), to: .group(id))
        let draft = try #require(try await ben.engine.draft(for: cy.peer, route: CarrierRoute("test")))
        _ = await cy.engine.receive(draft.sealed)
        try await until { try await texts(cy, id) == ["parcel"] }
    }

    @Test
    func aGroupPictureReachesMembersWhoAreNotFriendsOfTheAdmin() async throws {
        let (ana, _, cy, id) = try await threeInAGroup()
        try await ana.area.remove(cy.peer.person)
        try await until { await MainActor.run { ana.directory.person(cy.peer.person)?.relation != .friend } }
        let bytes = FileTests.noise(40_000, seed: 3)
        try bytes.write(to: ana.folder.appending(path: "hike.jpg"))
        let picture = try await ana.files.add(.inPlace(FileLocation(root: "app", path: "hike.jpg")), readers: .messageReaders)
        try await ana.groups.setAvatar(picture, of: id)
        try await until { await group(cy, id)?.avatar == picture }
        let fetch = cy.files.fetch(picture, to: FileLocation(root: "app", path: "hike.jpg"))
        #expect(try await finished(fetch)?.state == .done)
        #expect(try Data(contentsOf: cy.folder.appending(path: "hike.jpg")) == bytes)
    }

    @Test
    func peopleAnInviterAddsJoinWhetherOrNotTheInviterIsAFriendOfTheCreator() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let dee = try await world.person(named: "Dee")
        let fay = try await world.person(named: "Fay")
        try await world.befriend(ben, ana)
        try await world.befriend(dee, ben)
        try await world.befriend(fay, dee)
        let id = try await ana.groups.create(name: "Hike", members: [GroupMember(person: ben.peer.person, role: .inviter)])
        try await until { await group(ben, id)?.myRole == .inviter }
        try await ben.groups.add(dee.peer.person, as: .member, to: id)
        try await until { await group(dee, id)?.myRole == .member }
        try await ana.groups.setRole(.inviter, of: dee.peer.person, in: id)
        try await until { await group(dee, id)?.myRole == .inviter }
        try await dee.groups.add(fay.peer.person, as: .member, to: id)
        try await until { await group(fay, id)?.myRole == .member }
        _ = try await fay.conversations.send(Draft(.text("hi all")), to: .group(id))
        try await until { try await texts(ana, id) == ["hi all"] }
        try await until { try await texts(ben, id) == ["hi all"] }
    }

    @Test
    func aGroupCreateThatFailsLeavesNoInvitationBehind() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        try await world.befriend(ana, ben)
        let own = LogScope.own(ana.peer.person).key.map { String(format: "%02x", $0) }.joined()
        try await ana.engine.database { db in
            try db.execute(sql: "CREATE TRIGGER failing BEFORE INSERT ON sync_entries WHEN NEW.scope != X'\(own)' BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        }
        await #expect(throws: BurrowError.self) { try await ana.groups.create(name: "Hike", members: [GroupMember(person: ben.peer.person, role: .member)]) }
        #expect(try await ana.payloads(of: GroupBook.invite).isEmpty)
    }

    func logged(_ author: PeerDevice, _ sequence: UInt64, _ change: GroupChange) -> LoggedChange {
        let dot = Dot(device: author.device, sequence: sequence)
        return LoggedChange(id: GroupGraph.id(of: dot), author: author.person, dot: dot, node: GroupNode(change))
    }

    @Test func aGroupOfTheLargestSizeCanBeCreated() throws {
        let creator = try LocalPerson.create(at: world.now).person.peer
        let salt = Data(repeating: 2, count: 16)
        let group = try #require(GroupGraph.groupID(creator: creator.person, salt: salt))
        var seats: [GroupSeat] = []
        for _ in 1..<Limits.groupMembers {
            let created = try LocalPerson.create(at: world.now)
            seats.append(GroupSeat(person: created.person.peer.person, role: .member, list: created.list))
        }
        let changes = try GroupService.creation(salt: salt, name: "Hike", seats: seats, after: Dot(device: creator.device, sequence: 4))
        var graph = GroupGraph(group: group)
        for (offset, change) in changes.enumerated() {
            _ = try ChatKinds.payload(GroupBook.change, change)
            graph.insert(logged(creator, 5 + UInt64(offset), change))
        }
        #expect(graph.state.members.count == Limits.groupMembers)
    }

    @Test func concurrentAddsAtTheCapKeepTheGroupWithinIt() throws {
        let admin = try LocalPerson.create(at: world.now).person.peer
        let salt = Data(repeating: 2, count: 16)
        let group = try #require(GroupGraph.groupID(creator: admin.person, salt: salt))
        var graph = GroupGraph(group: group)
        let other = try LocalPerson.create(at: world.now)
        let start = logged(admin, 1, GroupChange(parents: [], operation: .create(salt: salt, name: "Hike", members: [GroupSeat(person: other.person.peer.person, role: .admin, list: other.list)])))
        graph.insert(start)
        var parent = start.id
        for sequence in 2...64 {
            let created = try LocalPerson.create(at: world.now)
            let seat = GroupSeat(person: created.person.peer.person, role: .member, list: created.list)
            let change = sequence == 64 ? logged(other.person.peer, 1, GroupChange(parents: [parent], operation: .add(seat: seat, positions: [])))
                : logged(admin, UInt64(sequence), GroupChange(parents: [parent], operation: .add(seat: seat, positions: [])))
            graph.insert(change)
            if sequence < 63 { parent = change.id }
        }
        try #require(graph.state(at: parent)?.members.count == 63)
        #expect(graph.state.members.count == Limits.groupMembers)
    }
}
