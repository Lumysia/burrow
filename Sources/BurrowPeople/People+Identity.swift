import BurrowCore
import BurrowSync
import Foundation

extension People {
    package func setProfile(_ profile: Profile) async throws(BurrowError) {
        try await engine.apply(.set(key: Data(), value: try encoded(profile)), to: PeopleKinds.profile.name)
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
        let current = try keeperList()
        guard let old = root else { throw .notAllowed }
        let new = RootKey.generate()
        let keeper = ListedDevice(of: new.person, verifyingKey: signer.verifyingKey)
        let others = current.listing.devices.filter { $0.id != me.device }.map { ListedDevice(of: new.person, verifyingKey: $0.verifyingKey) }
        let change = try SignedRootChange(from: old, to: new, list: try new.startChain(with: keeper, and: others, at: now()), at: now())
        try secrets.writing(new.seed, as: LocalPerson.rootSecret)
        root = new
        for scope in await membership.scopes() {
            try await post(PeopleKinds.rootChange, change, in: scope)
        }
        return new.phrase
    }

    package func forgetThisDevice() async throws(BurrowError) {
        if root != nil, (try book.listing(of: me.person)?.devices.count ?? 1) > 1 { throw .notAllowed }
        try opening.forgetAll()
        try secrets.deleting(LocalPerson.rootSecret)
        try secrets.deleting(LocalPerson.deviceSecret)
        root = nil
        close()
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
        if own {
            try? book.confirmMove(change.old)
            try? moveSelf(to: change.new)
        }
        hub.publish(.identityChanged(change.old))
    }

    private func moveSelf(to person: PersonID) throws(BurrowError) {
        let device = ListedDevice(of: person, verifyingKey: signer.verifyingKey).id
        try book.store.writing { db in
            try db.execute(sql: "UPDATE people_self SET person = ?, device = ?, published = NULL", arguments: [person.bytes, device.bytes])
        }
    }
}
