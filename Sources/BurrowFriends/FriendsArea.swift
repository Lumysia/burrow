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
        return Invite(id: ticket.id, link: link(ticket, await addresses.thisAddress), usesLeft: uses, expires: Date(milliseconds: terms.expires))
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
            guard let door = await addresses.card(at: [.door(invite.ticket, day: day), .door(invite.ticket, day: day - 1)]),
                  door.device.person == invite.person, door.device != device
            else { throw .unreachable }
            return try await talk.lookUp(door.device, way: .invite(invite.ticket))
        }
    }

    package func lookUp(code: FriendCode) async throws(BurrowError) -> Introduction {
        let day = FindingSlot.day(at: circle.now())
        guard let card = await addresses.card(at: [.code(code, day: day), .code(code, day: day - 1)]),
              let salt = card.salt, code.matches(card.device.person, salt: salt)
        else { throw .notFound }
        return try await talk.lookUp(card.device, way: .code(salt: salt))
    }

    package func sendRequest(to introduction: Introduction) async throws(BurrowError) {
        try await talk.sendRequest(to: introduction)
    }

    package func accept(_ person: PersonID) async throws(BurrowError) {
        guard circle.state.stage(of: person) == .received else { throw .notFound }
        try await circle.move(person, to: .friend)
    }

    package func decline(_ person: PersonID) async throws(BurrowError) {
        guard circle.state.stage(of: person) == .received else { throw .notFound }
        try await circle.move(person, to: .ended)
    }

    package func remove(_ person: PersonID) async throws(BurrowError) {
        guard let stage = circle.state.stage(of: person), stage == .friend || stage == .sent else { throw .notFound }
        try await circle.move(person, to: .ended)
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

    package func friendCode() async -> FriendCode {
        circle.code() ?? FriendCode(person: circle.me.person, salt: Data(count: FriendCode.saltBytes))
    }

    package func resetFriendCode() async throws(BurrowError) -> FriendCode {
        try await circle.resetCode()
    }
}

extension Date {
    init(milliseconds: UInt64) {
        self.init(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
    }
}
