import BurrowCore
import BurrowSync
import Foundation

extension People {
    package func setProfile(_ profile: Profile) async throws(BurrowError) {
        try await engine.apply(.set(key: Data(), value: try Wire.encode(profile)), to: PeopleKinds.profile.name)
    }

    package func myProfile() async -> Profile {
        PeopleKinds.ownProfile(in: try? await engine.state(of: PeopleKinds.profile.name))
    }

    package func recoverySecret() -> Data? {
        root.map { Suite.one.derive(.recoverySecret, from: $0.seed) }
    }

    package func identity(of person: PersonID) throws(BurrowError) -> IdentityStatus {
        if let move = try book.moved(person) {
            if move.contested { return .conflicting }
            if !move.confirmed { return .changed(to: move.new) }
        }
        return try book.isConflicting(person) ? .conflicting : .trusted
    }

    package func confirm(_ person: PersonID) async throws(BurrowError) {
        if try book.isConflicting(person) {
            let current = try book.current(of: person)?.digest
            guard let chosen = presented[person] ?? current else { throw .notFound }
            try book.settle(person, keeping: chosen)
            try await freezeRemoved(of: person)
            if person == me.person { await showDevices() }
            await engine.membershipChanged()
        } else if let move = try book.moved(person), !move.contested {
            try book.confirmMove(person)
        } else {
            throw .notFound
        }
        hub.publish(.identityChanged(person))
    }

    package func replaceRoot() async throws(BurrowError) -> RecoveryPhrase {
        try await changingList { () async throws(BurrowError) -> RecoveryPhrase in
            let current = try keeperList()
            guard let old = root else { throw .notAllowed }
            let new = RootKey.generate()
            let keeper = ListedDevice(of: new.person, verifyingKey: signer.verifyingKey)
            let others = current.listing.devices.filter { $0.id != me.device }.map { ListedDevice(of: new.person, verifyingKey: $0.verifyingKey) }
            let change = try SignedRootChange(from: old, to: new, list: try new.startChain(with: keeper, and: others, at: now()), at: now())
            let payload = try payload(PeopleKinds.rootChange, change)
            let bytes = payload.bytes
            let posts = await membership.scopes().map { Post(payload, to: $0) }
            let (person, signer) = (me.person, signer)
            try secrets.writing(new.seed, as: LocalPerson.pendingRootSecret)
            do throws(BurrowError) {
                _ = try book.learn(change.list)
                _ = try await engine.commit(posts) { db in
                    _ = try DeviceBook.move(person, to: new.person, by: bytes, db)
                    try DeviceBook.confirmMove(person, db)
                    try LocalPerson.move(to: new.person, signer: signer, db)
                    try UnsavedPhrase.expect(of: new.person, db)
                }
            } catch {
                try? secrets.deleting(LocalPerson.pendingRootSecret)
                throw error
            }
            root = try LocalPerson.settledRoot(of: new.person, in: secrets)
            hub.publish(.identityChanged(person))
            return new.phrase
        }
    }

    package func forgetThisDevice() async throws(BurrowError) -> Bool {
        let listing = try book.listing(of: me.person)
        if root != nil, (listing?.devices.count ?? 1) > 1 { throw .notAllowed }
        let removed = await tellKeeperThisDeviceLeft(listing)
        try opening.forgetAll()
        try secrets.deleting(LocalPerson.rootSecret)
        try secrets.deleting(LocalPerson.deviceSecret)
        root = nil
        close()
        return removed
    }

    private func tellKeeperThisDeviceLeft(_ listing: DeviceListing?) async -> Bool {
        guard root == nil, let listing, listing.keeper != me.device, listing.device(me.device) != nil else { return true }
        let scope = LogScope.own(me.person)
        guard let dot = try? await engine.append(payload(PeopleKinds.deviceRequest, DeviceRequestNote.left), to: scope) else { return false }
        return await engine.handedOver(to: listing.keeper, through: dot.sequence, in: scope, within: leaveWait)
    }

    package func learn(_ signed: SignedRootChange) async {
        guard let change = signed.verified(), change.old != me.person else { return }
        await take(signed, change)
    }

    func takeRootChange(_ signed: SignedRootChange, _ message: LoggedMessage) async {
        guard let change = signed.verified() else { return }
        if change.old == me.person {
            guard message.scope == .own(me.person), (try? book.listing(of: me.person))?.keeper == message.dot.device else { return }
        }
        await take(signed, change)
    }

    private func take(_ signed: SignedRootChange, _ change: RootChange) async {
        guard (try? book.current(of: change.old))?.root == change.from else { return }
        let own = change.old == me.person
        guard let first = try? book.move(change.old, to: change.new, by: signed) else { return }
        guard first else {
            hub.publish(.identityConflict(change.old))
            return
        }
        _ = try? book.learn(signed.list)
        await forgetStrangers()
        if own {
            try? book.confirmMove(change.old)
            try? moveSelf(to: change.new)
        }
        hub.publish(.identityChanged(change.old))
    }

    private func moveSelf(to person: PersonID) throws(BurrowError) {
        try book.store.writing { db in try LocalPerson.move(to: person, signer: signer, db) }
    }
}
