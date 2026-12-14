import BurrowCore
import BurrowNetwork
import Foundation
import Synchronization

package final class PeopleDirectory: DeviceDirectory {
    let book: DeviceBook
    let me: PersonID
    private let people = Mutex<People?>(nil)

    package init(book: DeviceBook, me: PersonID) {
        self.book = book
        self.me = me
    }

    package func attach(_ people: People) {
        self.people.withLock { $0 = people }
    }

    package func credential() async -> Data {
        (try? book.current(of: me)).flatMap { try? Wire.encode($0) } ?? Data()
    }

    package func admits(_ peer: PeerDevice, signer: VerifyingKey, credential: Data) async -> Bool {
        guard let people = people.withLock({ $0 }) else { return false }
        return await people.admits(peer, signer: signer, credential: credential)
    }
}

package struct LinkDirectory: DeviceDirectory {
    let offered: Data

    package init(credential: Data = Data()) {
        offered = credential
    }

    package func credential() async -> Data { offered }

    package func admits(_ peer: PeerDevice, signer: VerifyingKey, credential: Data) async -> Bool {
        guard let listing = SignedDeviceList.decode(credential)?.verified(), listing.person == peer.person else { return false }
        return listing.device(peer.device)?.verifyingKey == signer
    }
}
