import Foundation
import BurrowKit

public struct Invite: Equatable, Sendable, Identifiable {
    public var id: String
    public var link: String
    public var uses: Int?
    public var used: Int
    public var expires: Date

    public init(id: String, link: String, uses: Int?, used: Int, expires: Date) {
        self.id = id
        self.link = link
        self.uses = uses
        self.used = used
        self.expires = expires
    }

    init(_ info: InviteInfo) {
        self.init(id: info.id, link: info.link, uses: info.uses.map(Int.init), used: Int(info.used), expires: Date(stamp: info.expires))
    }
}

extension Friends {
    public func loadInvites() {
        invites = burrow?.invites().map(Invite.init).sorted { $0.expires > $1.expires } ?? []
    }

    @discardableResult
    public func newInvite(uses: Int? = nil, days: Int? = nil) async -> Invite? {
        guard let burrow = opened("newInvite") else { return nil }
        var made: Invite?
        await work { made = Invite(try await burrow.newInvite(uses: uses.map(UInt32.init), days: days.map(UInt32.init))) }
        loadInvites()
        return made
    }

    public func revokeInvite(_ invite: Invite) async {
        guard let burrow = opened("revokeInvite") else { return }
        await work { try await burrow.revokeInvite(id: invite.id) }
        loadInvites()
    }
}
