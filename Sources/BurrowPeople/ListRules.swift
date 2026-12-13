import BurrowCore
import Foundation

package struct ListPlace: Hashable, Sendable {
    package let chain: UInt64
    package let version: UInt64
}

package struct SeenList: Hashable, Sendable {
    package let digest: Digest
    package let previous: Digest?
}

package enum ListVerdict: Hashable, Sendable {
    case newer
    case known
    case older
    case conflict
}

extension DeviceListing {
    package var place: ListPlace { ListPlace(chain: chain, version: version) }

    package func judged(digest: Digest, against current: DeviceListing, seen: (ListPlace) throws -> SeenList?) rethrows -> ListVerdict {
        if let same = try seen(place) {
            guard same.digest == digest else { return .conflict }
            return place == current.place ? .known : .older
        }
        if let previous, let before = try seen(ListPlace(chain: chain, version: version - 1)), before.digest != previous {
            return .conflict
        }
        if let after = try seen(ListPlace(chain: chain, version: version + 1)), after.previous != digest {
            return .conflict
        }
        if chain == current.chain {
            return version > current.version ? .newer : .older
        }
        if chain > current.chain {
            return chain > current.issued ? .newer : .conflict
        }
        return issued > current.chain ? .conflict : .older
    }
}
