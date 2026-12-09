import Foundation
import BurrowKit

extension Friends {
    var storageCapKey: String { "burrow.storageCap." + folder.lastPathComponent }

    public var storageCap: UInt64? {
        defaults.object(forKey: storageCapKey) == nil ? nil : UInt64(max(0, defaults.integer(forKey: storageCapKey)))
    }

    public func storageUsed() async -> UInt64? {
        try? await burrow?.storageUsed()
    }

    public func setStorageCap(_ cap: UInt64?) async {
        guard let burrow = opened("setStorageCap") else { return }
        await work {
            try await burrow.setStorageCap(cap: cap)
            self.objectWillChange.send()
            if let cap { self.defaults.set(Int(clamping: cap), forKey: self.storageCapKey) } else { self.defaults.removeObject(forKey: self.storageCapKey) }
        }
    }
}
