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
                cards += await world.boards.read(slot.board).records.compactMap { slot.open($0.value) }
            }
        }
        return cards
    }

    func finder(for node: World.Node) async -> FriendAddresses {
        let finder = await world.resolver(for: node)
        await finder.attach(groups: node.chat.groupService)
        return finder
    }

    @Test func beingAddedToAGroupIsToldOncePerAddWithWhoDidIt() async throws {
        let (ana, ben, cy, id) = try await threeInAGroup()
        try await ana.groups.rename(id, to: "Long hike")
        try await until { await group(ben, id)?.name == "Long hike" }
        try await ana.groups.remove(ben.peer.person, from: id)
        try await until { await group(ben, id)?.myRole == nil }
        try await ana.groups.add(ben.peer.person, as: .member, to: id)
        try await until { await group(ben, id)?.myRole == .member }
        try await ana.groups.rename(id, to: "Longest hike")
        for node in [ben, cy] { try await until { await group(node, id)?.name == "Longest hike" } }
        #expect(await adders(ana, id) == [])
        #expect(await adders(ben, id) == [ana.peer.person, ana.peer.person])
        #expect(await adders(cy, id) == [ana.peer.person])
    }

    func adders(_ node: World.Node, _ id: GroupID) async -> [PersonID] {
        await node.chat.groupService.hub.publish(.storageFull)
        var people: [PersonID] = []
        for await event in node.events {
            if case .addedToGroup(id, let adder) = event { people.append(adder) }
            if case .storageFull = event { break }
        }
        return people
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
        try await until { await cy.item(.group(id))?.lastSender == .known("Ben") }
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
    func aGroupMessageSaysWhoReadItAndWhenAndWhoItStillWaitsFor() async throws {
        let (ana, ben, cy, id) = try await threeInAGroup()
        let scope = Scope.group(id)
        let (benID, cyID) = (ben.peer.person, cy.peer.person)
        let sent = try await ana.conversations.send(Draft(.text("summit at noon")), to: scope)
        let view = await ana.conversations.open(scope)
        try await view.loadOlder()
        @Sendable func shown() async -> MessageReceipts? { await MainActor.run { view.messages.first { $0.id == sent }?.receipts } }
        try await until { try await ana.message(sent)?.receipts.delivered == [benID, cyID] }
        #expect(try await ana.message(sent)?.receipts.awaited == [benID, cyID])
        #expect(try await ana.message(sent)?.status == .delivered)

        world.advance(seconds: 60)
        let readAt = Date(milliseconds: world.now)
        try await until { await ben.item(scope)?.unread == 1 }
        try await ben.conversations.markRead(in: scope)
        try await until { await shown()?.read == [benID] }
        let partly = try #require(await shown())
        #expect(partly.readAt == [benID: readAt])
        #expect(partly.awaited == [cyID] && partly.unshared.isEmpty && !partly.isReadByAll)

        try await cy.conversations.setReadReceipts(false)
        try await until { await shown()?.unshared == [cyID] }
        let silent = try #require(await shown())
        #expect(silent.awaited.isEmpty && silent.isReadByAll && silent.read == [benID])

        try await until { await cy.item(scope)?.unread == 1 }
        try await cy.conversations.markRead(in: scope)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await ana.message(sent)?.receipts.read == [benID])
    }

    @Test
    func aMessageNoLongerWaitsForSomeoneWhoLeft() async throws {
        let (ana, ben, cy, id) = try await threeInAGroup()
        let scope = Scope.group(id)
        let sent = try await ana.conversations.send(Draft(.text("bring rope")), to: scope)
        let view = await ana.conversations.open(scope)
        try await view.loadOlder()
        @Sendable func shown() async -> MessageReceipts? { await MainActor.run { view.messages.first { $0.id == sent }?.receipts } }
        try await until { await ben.item(scope)?.unread == 1 }
        try await ben.conversations.markRead(in: scope)
        try await until { await shown()?.awaited == [cy.peer.person] }
        try await cy.groups.leave(id)
        try await until { await shown()?.isReadByAll == true }
        #expect(await shown()?.read == [ben.peer.person])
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
        if let draft = try await ana.engine.draft(for: dan.peer, route: CarrierRoute("test")) { try await dan.engine.receive(draft.sealed) }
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
    func aRemovalBeatsWhatTheRemovedDidMeanwhileAndAnAdminCannotRemoveAnOlderOne() async throws {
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
        await #expect(throws: BurrowError.notAllowed) { try await ben.groups.remove(ana.peer.person, from: id) }
        await ben.setOnline(true)
        for node in [ana, ben] { try await until { await group(node, id)?.members.map(\.person) == [ana.peer.person] } }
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
        try await cy.engine.receive(draft.sealed)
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

    func name(of person: World.Node, at node: World.Node) async -> PersonName {
        await MainActor.run { node.directory.name(of: person.peer.person) }
    }

    @Test
    func membersWhoAreNotFriendsSeeEachOthersNameAndPictureOnlyInTheirGroups() async throws {
        let (ana, ben, cy, id) = try await threeInAGroup()
        try await until { await name(of: ben, at: cy) == .known("Ben") }
        try await until { await name(of: cy, at: ben) == .known("Cy") }
        #expect(await MainActor.run { cy.directory.friends.map(\.id) } == [ana.peer.person])
        #expect(await cy.relation(of: ben.peer.person) == Relation.none)

        let bytes = FileTests.noise(40_000, seed: 4)
        try bytes.write(to: ben.folder.appending(path: "ben.jpg"))
        let picture = try await ben.files.add(.inPlace(FileLocation(root: "app", path: "ben.jpg")), readers: .messageReaders)
        try await ben.people.setProfile(Profile(name: "Benno", avatar: picture))
        for node in [ana, cy] {
            try await until { await MainActor.run { node.directory.person(ben.peer.person)?.profile } == Profile(name: "Benno", avatar: picture) }
            let fetch = node.files.fetch(picture, to: FileLocation(root: "app", path: "ben.jpg"))
            #expect(try await finished(fetch)?.state == .done)
            #expect(try Data(contentsOf: node.folder.appending(path: "ben.jpg")) == bytes)
        }

        try await ana.groups.remove(cy.peer.person, from: id)
        for node in [ben, cy] { try await until { await role(of: cy, at: node, in: id) == nil } }
        try await ben.people.setProfile(Profile(name: "Ben again"))
        try await cy.people.setProfile(Profile(name: "Cyrus"))
        for node in [ana, ben] { _ = try await node.conversations.send(Draft(.text("only us")), to: .group(id)) }
        try await until { await ana.name(of: ben.peer.person) == "Ben again" }
        try await until { await ana.name(of: cy.peer.person) == "Cyrus" }
        await cy.engine.catchUp()
        try await Task.sleep(for: .milliseconds(300))
        #expect(await name(of: ben, at: cy) == .known("Benno"))
        #expect(await name(of: cy, at: ben) == .known("Cy"))
        #expect(await !ben.fileService.mayServe(picture.id, to: cy.peer))
        let removal = try #require(try await written(by: ana, in: .roster(id)).last { if case .message? = $0.decoded()?.content { true } else { false } })
        let renamed = try #require(try await written(by: ben, in: .roster(id)).last { if case .record(PeopleKinds.profile.name, _, _, _)? = $0.decoded()?.content { true } else { false } })
        let open = try #require(await ben.people.membership.windows(of: cy.peer.person, in: .roster(id)))
        #expect(open.allows(removal) && !open.allows(renamed))

        try await ana.groups.add(cy.peer.person, as: .member, to: id)
        try await until { await name(of: ben, at: cy) == .known("Ben again") }
        try await until { await name(of: cy, at: ben) == .known("Cyrus") }
    }

    @Test
    func aNewcomerLearnsTheNamesOfMembersWhoAreOffline() async throws {
        let (ana, ben, _, id) = try await threeInAGroup()
        let dan = try await world.person(named: "Dan")
        try await world.befriend(dan, ana)
        try await until { await name(of: ben, at: ana) == .friend("Ben") }
        try await until { try await ana.engine.records(of: PeopleKinds.profile.name, rule: .latestPerKey, in: .roster(id), of: ben.peer.person) != .latest([:]) }
        await ben.setOnline(false)
        try await ana.groups.add(dan.peer.person, as: .member, to: id)
        try await until { await name(of: ben, at: dan) == .known("Ben") }
    }

    @Test
    func someoneAddedByAnInviterGetsTheGroupAndItsMessagesWithoutBeingAFriendOfTheCreator() async throws {
        let ana = try await world.person(named: "Ana")
        let ben = try await world.person(named: "Ben")
        let dee = try await world.person(named: "Dee")
        try await world.befriend(ben, ana)
        try await world.befriend(dee, ben)
        let id = try await ana.groups.create(name: "Hike", members: [GroupMember(person: ben.peer.person, role: .inviter)])
        try await until { await group(ben, id)?.myRole == .inviter }
        try await ben.groups.add(dee.peer.person, as: .member, to: id)
        try await until { await group(dee, id)?.myRole == .member }
        _ = try await dee.conversations.send(Draft(.text("hi all")), to: .group(id))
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

    func change(_ node: World.Node, _ operation: GroupOperation, after parents: [Digest], in group: GroupID) async throws -> Digest {
        let change = GroupChange(parents: parents, operation: operation)
        return GroupGraph.id(of: try await node.engine.append(try ChatKinds.payload(GroupBook.change, change), to: .roster(group)), GroupNode(change))
    }

    func role(of person: World.Node, at node: World.Node, in id: GroupID) async -> GroupRole? {
        await group(node, id)?.members.first { $0.person == person.peer.person }?.role
    }

    func written(by node: World.Node, in scope: LogScope) async throws -> [SignedEntry] {
        try await node.engine.database { db in try db.entries(scope, node.peer.device, after: 0, through: .max) }
    }

    @Test
    func anAdminWhoWasDemotedOrRemovedChangesNothingLongAfterwards() async throws {
        let (ana, ben, cy, id) = try await threeInAGroup()
        try await ana.groups.setRole(.admin, of: ben.peer.person, in: id)
        try await until { await role(of: ben, at: cy, in: id) == .admin }
        try await until { await role(of: ben, at: ben, in: id) == .admin }
        let old = try #require(ben.chat.groupService.book.graph(id)).heads
        try await ana.groups.setRole(.member, of: ben.peer.person, in: id)
        for node in [ana, ben, cy] { try await until { await role(of: ben, at: node, in: id) == .member } }
        world.advance(days: 60)
        let renamed = try await change(ben, .rename("mine"), after: old, in: id)
        _ = try await change(ben, .role(person: ben.peer.person, role: .admin, positions: []), after: [renamed], in: id)
        _ = await ana.engine.receive(try await written(by: ben, in: .roster(id)))
        try await until { ana.chat.groupService.book.graph(id)?.knows(renamed) == true }
        #expect(await role(of: ben, at: ana, in: id) == .member)

        try await ana.groups.remove(ben.peer.person, from: id)
        try await until { await role(of: ben, at: cy, in: id) == nil }
        world.advance(days: 60)
        _ = try await change(ben, .remove(person: cy.peer.person, positions: []), after: old, in: id)
        let last = try await change(ben, .remove(person: ana.peer.person, positions: []), after: old, in: id)
        for node in [ana, cy] {
            _ = await node.engine.receive(try await written(by: ben, in: .roster(id)))
            try await until { node.chat.groupService.book.graph(id)?.knows(last) == true }
            #expect(await group(node, id)?.members.count == 2)
            #expect(await group(node, id)?.name == "Hike")
        }
    }

    func forged(_ text: String, by node: World.Node, basis: Digest?, in scope: LogScope) async throws -> SignedEntry {
        let author = node.peer.device
        let signer = await node.engine.me.signer
        let payload = try ChatKinds.payload(ChatKinds.message, ChatMessage(content: .text(text), attachments: [], replyTo: nil))
        return try await node.engine.database { db in
            let position = try db.log(scope, author)
            let body = EntryBody(scope: scope, author: author, sequence: position.contiguous + 1, previous: position.head, basis: basis, time: HybridTime(milliseconds: world.now, counter: 0, device: author), content: .message(payload))
            let signed = try SignedEntry(body, signedBy: signer)
            try db.storeEntry(signed, body, applied: true)
            try db.setPosition(body.sequence, head: signed.digest, scope, author)
            return signed
        }
    }

    @Test
    func aReadersMessageShowsNowhereWhateverBasisItNames() async throws {
        let (ana, ben, _, id) = try await threeInAGroup()
        let old = try #require(ben.chat.groupService.book.graph(id)).heads.last
        try await ana.groups.setRole(.reader, of: ben.peer.person, in: id)
        try await until { await role(of: ben, at: ana, in: id) == .reader }
        let scope = LogScope.group(id)
        for basis in [nil, old, ana.chat.groupService.book.basis(of: id)] {
            _ = await ana.engine.receive([try await forged("reader speaks", by: ben, basis: basis, in: scope)])
        }
        let unknown = GroupGraph.id(of: Dot(device: ben.peer.device, sequence: 9_999), GroupNode(parents: [], step: .operation(.merge)))
        let last = try await forged("later", by: ben, basis: unknown, in: scope)
        _ = await ana.engine.receive([last])
        let position = try #require(last.decoded()?.sequence)
        try await until { try await ana.engine.contiguous(in: scope).first { $0.device == ben.peer.device }?.sequence == position - 1 }
        #expect(try await texts(ana, id).isEmpty)
    }

    @Test
    func aMessageWaitsForTheChangeItWasWrittenUnder() async throws {
        let (ana, ben, cy, id) = try await threeInAGroup()
        await cy.setOnline(false)
        try await ana.groups.rename(id, to: "Climb")
        try await until { await group(ben, id)?.name == "Climb" }
        _ = try await ben.conversations.send(Draft(.text("nice name")), to: .group(id))
        _ = await cy.engine.receive(try await written(by: ben, in: .group(id)))
        #expect(try await texts(cy, id).isEmpty)
        _ = await cy.engine.receive(try await written(by: ana, in: .roster(id)))
        try await until { try await texts(cy, id) == ["nice name"] }
    }

    @Test
    func someoneWhoLeftOrWasRemovedCanBeAddedAgain() async throws {
        let (ana, ben, cy, id) = try await threeInAGroup()
        _ = try await ben.conversations.send(Draft(.text("bye")), to: .group(id))
        try await ben.groups.leave(id)
        for node in [ana, ben, cy] { try await until { await role(of: ben, at: node, in: id) == nil } }
        for node in [ana, cy] { try await until { try await texts(node, id) == ["bye"] } }
        for text in ["welcome back", "hello again"] {
            _ = try await ana.conversations.send(Draft(.text("between")), to: .group(id))
            try await ana.groups.add(ben.peer.person, as: .member, to: id)
            for node in [ana, ben, cy] { try await until { await role(of: ben, at: node, in: id) == .member } }
            world.advance(seconds: 1)
            _ = try await ana.conversations.send(Draft(.text(text)), to: .group(id))
            try await until { try await texts(ben, id).last == text }
            #expect(try await !texts(ben, id).contains("between"))
            try await ana.groups.remove(ben.peer.person, from: id)
            for node in [ana, ben, cy] { try await until { await role(of: ben, at: node, in: id) == nil } }
        }
    }

    enum Ending: CaseIterable { case removal, demotion, leaving, removalAndReturn }

    func resigned(_ original: SignedEntry, saying text: String, by node: World.Node) async throws -> SignedEntry {
        let body = try #require(original.decoded())
        let payload = try ChatKinds.payload(ChatKinds.message, ChatMessage(content: .text(text), attachments: [], replyTo: nil))
        let other = EntryBody(scope: body.scope, author: body.author, sequence: body.sequence, previous: body.previous, basis: body.basis, time: body.time, content: .message(payload))
        return try SignedEntry(other, signedBy: await node.engine.me.signer)
    }

    @Test(arguments: Ending.allCases)
    func whoeverIsOutCannotSignOtherWordsUnderANumberTheyOnceHeld(_ ending: Ending) async throws {
        let (ana, ben, cy, id) = try await threeInAGroup()
        let scope = LogScope.group(id)
        await cy.setOnline(false)
        for text in ["one", "two", "three"] { _ = try await ben.conversations.send(Draft(.text(text)), to: .group(id)) }
        try await until { try await texts(ana, id) == ["one", "two", "three"] }
        let real = try await written(by: ben, in: scope).suffix(3)
        var forged: [SignedEntry] = []
        for entry in real { forged.append(try await resigned(entry, saying: "never said", by: ben)) }

        switch ending {
        case .demotion: try await ana.groups.setRole(.reader, of: ben.peer.person, in: id)
        case .leaving: try await ben.groups.leave(id)
        case .removal, .removalAndReturn: try await ana.groups.remove(ben.peer.person, from: id)
        }
        let after: GroupRole? = ending == .demotion ? .reader : nil
        try await until { await role(of: ben, at: ana, in: id) == after }
        for node in [ana, ben] { _ = await cy.engine.receive(try await written(by: node, in: .roster(id))) }
        try await until { await role(of: ben, at: cy, in: id) == after }

        for entry in forged { _ = await cy.engine.receive([entry]) }
        #expect(try await texts(cy, id).isEmpty)
        if ending == .removalAndReturn {
            try await ana.groups.add(ben.peer.person, as: .member, to: id)
            _ = await cy.engine.receive(try await written(by: ana, in: .roster(id)))
            try await until { await role(of: ben, at: cy, in: id) == .member }
            #expect(try await texts(cy, id).isEmpty)
        }
        _ = await cy.engine.receive(Array(real))
        try await until { try await texts(cy, id) == ["one", "two", "three"] }
        #expect(try await cy.engine.forkedLogs().isEmpty)
    }

    @Test
    func aForkedChangeReachesWhoeverHoldsTheOtherVersion() async throws {
        let (ana, ben, cy, id) = try await threeInAGroup()
        try await ana.groups.setRole(.admin, of: ben.peer.person, in: id)
        for node in [ana, ben, cy] { try await until { await role(of: ben, at: node, in: id) == .admin } }
        let scope = LogScope.roster(id)
        await ben.setOnline(false)
        await cy.setOnline(false)
        let parents = try #require(ben.chat.groupService.book.graph(id)).heads
        let signer = await ben.engine.me.signer
        var versions: [SignedEntry] = []
        for name in ["Ana's", "Cy's"] {
            let payload = try ChatKinds.payload(GroupBook.change, GroupChange(parents: parents, operation: .rename(name)))
            versions.append(try await ben.engine.database { db in
                let position = try db.log(scope, ben.peer.device)
                let body = EntryBody(scope: scope, author: ben.peer.device, sequence: position.contiguous + 1, previous: position.head, basis: parents.last, time: HybridTime(milliseconds: world.now, counter: 0, device: ben.peer.device), content: .message(payload))
                return try SignedEntry(body, signedBy: signer)
            })
        }
        _ = await ana.engine.receive([versions[0]])
        _ = await cy.engine.receive([versions[1]])
        try await until { await group(ana, id)?.name == "Ana's" }
        try await until { await group(cy, id)?.name == "Cy's" }
        await cy.setOnline(true)
        @Sendable func heads(_ node: World.Node) -> [Digest]? { node.chat.groupService.book.graph(id)?.heads }
        try await until { heads(ana)?.count == 2 && heads(ana) == heads(cy) }
        #expect(ana.chat.groupService.book.current(id) == cy.chat.groupService.book.current(id))
        try await ana.groups.rename(id, to: "Agreed")
        try await until { await group(cy, id)?.name == "Agreed" }
    }

    @Test
    func aGroupFromBeforeTheFormatChangedSaysSoAndIsNotUsed() async throws {
        let ana = try await world.person(named: "Ana")
        let id = try await ana.groupFromBefore(named: "Old crew", saying: "low tide")
        try await until { await group(ana, id)?.isOutdated == true }
        #expect(await group(ana, id)?.name == "Old crew")
        #expect(await group(ana, id)?.myRole == nil)
        #expect(await ana.item(.group(id))?.title == .group("Old crew"))
        #expect(ana.chat.groupService.book.groups().isEmpty)
        await #expect(throws: BurrowError.notAllowed) { try await ana.conversations.send(Draft(.text("hi")), to: .group(id)) }
    }
}
