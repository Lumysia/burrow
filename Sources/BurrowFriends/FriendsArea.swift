import BurrowCore
import BurrowNetwork
import Foundation

package final class FriendsArea: Friends {
    package let directory: FriendDirectory
    let circle: Circle
    let talk: FriendTalk
    let addresses: FriendAddresses

    package init(circle: Circle, talk: FriendTalk, addresses: FriendAddresses) {
        directory = circle.directory
        self.circle = circle
        self.talk = talk
        self.addresses = addresses
    }

    package func invites() async -> [Invite] {
        let address = await addresses.thisAddress
        return circle.openInvites().map { invite in
            Invite(id: invite.id, link: link(Ticket(id: invite.id, secret: invite.terms.secret), address), usesLeft: invite.usesLeft, expires: Date(milliseconds: invite.terms.expires))
        }
    }

    package func makeInvite(uses: Int?, validFor: Duration) async throws(BurrowError) -> Invite {
        let (ticket, terms) = try await circle.makeInvite(uses: uses, validFor: validFor)
        return Invite(id: ticket.id, link: link(ticket, await addresses.reachableAddress()), usesLeft: uses, expires: Date(milliseconds: terms.expires))
    }

    private func link(_ ticket: Ticket, _ address: DeviceAddress?) -> URL {
        InviteLink(person: circle.me.person, ticket: ticket, device: circle.me.device, address: address).url
    }

    package func revokeInvite(_ invite: Invite) async throws(BurrowError) {
        try await circle.revokeInvite(invite.id)
    }

    package func lookUp(invite link: URL) async throws(BurrowError) -> Introduction {
        guard let invite = InviteLink(link) else { throw .invalid }
        let device = PeerDevice(person: invite.person, device: invite.device)
        if let address = invite.address { await addresses.learn(address, for: device, sequence: 0) }
        do {
            return try await talk.lookUp(invite)
        } catch .unreachable {
            let day = FindingSlot.day(at: circle.now())
            let found = await addresses.search(FindingSlot.doors(invite.ticket, day: day) + FindingSlot.doors(invite.ticket, day: day - 1)) { $0.device.person == invite.person }
            guard !found.cards.isEmpty else { throw Self.missing(found.silences, otherwise: .unreachable) }
            return try await firstIntroduction(found.cards.map { ($0.device, .invite(invite.ticket)) })
        }
    }

    package func lookUp(code: FriendCode) async throws(BurrowError) -> Introduction {
        let day = FindingSlot.day(at: circle.now())
        let found = await addresses.search(FindingSlot.codes(code, day: day) + FindingSlot.codes(code, day: day - 1)) { card in
            card.salt.map { code.matches(card.device.person, salt: $0) } ?? false
        }
        guard !found.cards.isEmpty else { throw Self.missing(found.silences, otherwise: .notFound) }
        return try await firstIntroduction(found.cards.map { ($0.device, .code(salt: $0.salt ?? Data())) })
    }

    private static func missing(_ silences: Set<BoardSilence>, otherwise error: BurrowError) -> BurrowError {
        silences.isEmpty ? error : .finderUnreachable(silences.map(\.reason).sorted().joined(separator: "\n"))
    }

    private func firstIntroduction(_ claims: [(device: PeerDevice, way: Way)]) async throws(BurrowError) -> Introduction {
        let answer = await withTaskGroup(of: Result<Introduction, BurrowError>.self) { [talk] group in
            for claim in claims {
                group.addTask {
                    do throws(BurrowError) { return .success(try await talk.lookUp(claim.device, way: claim.way)) } catch { return .failure(error) }
                }
            }
            var answer = Result<Introduction, BurrowError>.failure(.unreachable)
            for await next in group {
                switch next {
                case .success:
                    group.cancelAll()
                    return next
                case .failure(.unreachable): continue
                case .failure: answer = next
                }
            }
            return answer
        }
        return try answer.get()
    }

    package func sendRequest(to introduction: Introduction) async throws(BurrowError) {
        try await talk.sendRequest(to: introduction)
    }

    package func accept(_ person: PersonID) async throws(BurrowError) {
        try await circle.choose(.accept, for: person)
    }

    package func decline(_ person: PersonID) async throws(BurrowError) {
        try await circle.choose(.decline, for: person)
    }

    package func remove(_ person: PersonID) async throws(BurrowError) {
        try await circle.choose(.remove, for: person)
    }

    package func setBlocked(_ blocked: Bool, _ person: PersonID) async throws(BurrowError) {
        try await circle.setBlocked(blocked, person)
    }

    package func setMuted(_ muted: Bool, _ person: PersonID) async throws(BurrowError) {
        try await circle.setMuted(muted, person)
    }

    package func setNickname(_ nickname: String?, for person: PersonID) async throws(BurrowError) {
        try await circle.setNickname(nickname, for: person)
    }

    package func setFindableByFriendCode(_ findable: Bool) async throws(BurrowError) {
        try await circle.setFindableByCode(findable)
    }

    package func friendCode() async throws(BurrowError) -> FriendCode {
        let changes = await circle.watch()
        if let code = circle.code() { return code }
        for await _ in changes {
            if let code = circle.code() { return code }
        }
        throw .closed
    }

    package func resetFriendCode() async throws(BurrowError) -> FriendCode {
        try await circle.resetCode()
    }
}
