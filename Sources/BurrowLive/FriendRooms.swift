import BurrowCore
import BurrowFriends
import Foundation

package actor FriendRooms {
    let me: PeerDevice
    private let channels: LiveChannels
    private let presences: Presences
    private let addresses: FriendAddresses
    private let hub: EventHub
    private var hosted: [RoomHost] = []
    private var shown: RoomTicket?

    init(me: PeerDevice, channels: LiveChannels, presences: Presences, addresses: FriendAddresses, hub: EventHub) {
        self.me = me
        self.channels = channels
        self.presences = presences
        self.addresses = addresses
        self.hub = hub
    }

    package func open(access: RoomAccess, guestLimit: Int?) async throws(BurrowError) -> RoomHost {
        if let guestLimit, guestLimit < 1 { throw .invalid }
        let addresses = addresses
        let content = RoomTicketContent(room: .random(), host: me, address: await addresses.thisAddress)
        let room = RoomHost(content: content, access: access, guestLimit: guestLimit, hub: hub, address: { await addresses.thisAddress }) { [weak self] room in
            await self?.changed(room)
        }
        hosted.append(room)
        await channels.host(room)
        await showTicket()
        return room
    }

    package func join(_ ticket: RoomTicket) async throws(BurrowError) -> RoomGuest {
        guard let content = RoomTicketContent(ticket), content.host != me else { throw .invalid }
        if let address = content.address { await addresses.learn(address, for: content.host, sequence: 0) }
        return try await RoomGuest.join(content, with: ticket, through: channels)
    }

    package func close() async {
        for room in hosted { await room.close() }
    }

    private func changed(_ room: RoomHost) async {
        if !room.isOpen {
            hosted.removeAll { $0 === room }
            await channels.unhost(room.id)
        }
        await showTicket()
    }

    private func showTicket() async {
        let ticket = hosted.last { $0.access == .allFriends }?.ticket
        guard ticket != shown else { return }
        shown = ticket
        await presences.setRoom(ticket)
    }
}
