import BurrowCore
import BurrowFake
import Foundation
import Testing

@MainActor
struct GroupRuleTests {
    let fake = FakeBurrow(.sample)

    var mira: Person { fake.directory.friends.first { $0.profile.name == "Mira" }! }
    var juno: Person { fake.directory.friends.first { $0.profile.name == "Juno" }! }
    var kai: Person { fake.directory.requests.first! }
    var night: ChatGroup { fake.directory.myGroups[0] }

    @Test func groupsFollowTheRealRules() async throws {
        let groups = fake.burrow.groups
        await #expect(throws: BurrowError.notAllowed) { _ = try await groups.create(name: "Strangers", members: [GroupMember(person: kai.id, role: .member)]) }
        await #expect(throws: BurrowError.notAllowed) { try await groups.add(kai.id, as: .member, to: night.id) }
        await #expect(throws: BurrowError.notAllowed) { try await groups.add(mira.id, as: .reader, to: night.id) }
        try fake.changeMyRole(to: .inviter, in: night.id)
        await #expect(throws: BurrowError.notAllowed) { try await groups.add(juno.id, as: .inviter, to: night.id) }
        try await groups.add(juno.id, as: .member, to: night.id)
        #expect(night.members.contains(GroupMember(person: juno.id, role: .member)))
    }

    @Test func aMembersNewIdentityTakesTheirSeat() throws {
        let seat = try #require(night.members.first { $0.person == mira.id })
        let old = mira.id
        try fake.changeIdentity(of: old)
        guard case .changed(let new) = fake.directory.person(old)?.identity else { throw BurrowError.notFound }
        #expect(night.members.contains(GroupMember(person: new, role: seat.role)))
        #expect(!night.members.contains { $0.person == old })
    }

    @Test func momentsFollowTheRealRules() async throws {
        let moments = fake.burrow.moments
        await #expect(throws: BurrowError.notAllowed) { _ = try await moments.post("hi", attachments: [], to: .friends([kai.id])) }
        let posted = try await moments.post("Game night recap", attachments: [], to: .group(night.id))
        try fake.changeMyRole(to: .reader, in: night.id)
        await #expect(throws: BurrowError.notAllowed) { try await moments.comment("nice", on: posted) }
        await #expect(throws: BurrowError.notAllowed) { _ = try await moments.post("again", attachments: [], to: .group(night.id)) }
        await #expect(throws: BurrowError.notAllowed) { try await moments.share(posted, with: [mira.id]) }
        let note = try await moments.post("Low tide", attachments: [], to: .friends([mira.id]))
        await #expect(throws: BurrowError.notAllowed) { try await moments.share(note, with: [kai.id]) }
        try await moments.share(note, with: [juno.id])
        #expect(try await moments.posts(by: fake.me).first { $0.id == note }?.audience == .friends([mira.id, juno.id]))
        await #expect(throws: BurrowError.tooLarge(limit: Limits.textBytes)) { _ = try await moments.post(String(repeating: "a", count: Limits.textBytes + 1), attachments: [], to: .friends([mira.id])) }
    }
}
