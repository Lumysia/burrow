import BurrowCore
import BurrowNetwork
import BurrowPeople
import Foundation
import Synchronization

package protocol RoomBoard: Sendable {
    func announce(_ content: Data, room: String, topics: [Data], author secret: Data, until expires: Date) async throws(BoardError)
    func list(_ topic: Data, now: Date) async -> [Announcement]
}

extension AnnouncementBoard: RoomBoard {}

package struct OneTimeNetwork: Sendable {
    let network: any Network
    let address: DeviceAddress?
    let close: @Sendable () async -> Void

    package init(network: any Network, address: DeviceAddress?, close: @escaping @Sendable () async -> Void) {
        self.network = network
        self.address = address
        self.close = close
    }
}

package struct Strangers: Sendable {
    package typealias Start = @Sendable (LocalDevice, any DeviceDirectory, any AddressBook) async throws(BurrowError) -> OneTimeNetwork

    let board: any RoomBoard
    let start: Start

    package init(board: any RoomBoard, start: @escaping Start) {
        self.board = board
        self.start = start
    }

    package static func relayOnly(_ relays: [RelayServer], proxy: URL?, board: any RoomBoard) -> Strangers {
        Strangers(board: board) { local, directory, addresses throws(BurrowError) in
            let settings = EndpointSettings(relays: relays, proxy: proxy, direct: false)
            guard let network = try? await IrohNetwork.start(device: local, directory: directory, addresses: addresses, settings: settings) else { throw .unreachable }
            var address = network.address
            if address.relays.isEmpty { address = await network.addressChanged(from: address, within: .seconds(10)) }
            return OneTimeNetwork(network: network, address: address) { await network.close() }
        }
    }
}

final class TicketAddresses: AddressBook {
    private let known = Mutex<[PeerDevice: DeviceAddress]>([:])

    func learn(_ address: DeviceAddress, for peer: PeerDevice) {
        known.withLock { $0[peer] = address }
    }

    func address(of peer: PeerDevice) async -> DeviceAddress? {
        known.withLock { $0[peer] }
    }
}

struct OneTimeIdentity: Sendable {
    let me: PeerDevice
    let channels: LiveChannels
    let addresses: TicketAddresses
    let network: OneTimeNetwork

    static func start(_ strangers: Strangers, timing: LiveTiming, at now: UInt64) async throws(BurrowError) -> OneTimeIdentity {
        let (person, list) = try LocalPerson.create(at: now)
        let credential = (try? Wire.encode(list)) ?? Data()
        let addresses = TicketAddresses()
        let network = try await strangers.start(LocalDevice(peer: person.peer, signer: person.signer), LinkDirectory(credential: credential), addresses)
        let channels = LiveChannels(me: person.peer, network: network.network, circle: nil, timing: timing)
        await channels.start()
        return OneTimeIdentity(me: person.peer, channels: channels, addresses: addresses, network: network)
    }

    func close() async {
        await channels.close()
        await network.close()
    }
}
