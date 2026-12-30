@testable import BurrowCarriers
@testable import BurrowCore
@testable import BurrowFriends
@testable import BurrowPeople
@testable import BurrowSync
import BurrowNetwork
import BurrowTestNetwork
import BurrowTestWorld
import Foundation
import GRDB

struct Carriers: WorldModule {
    let keeping: Keeping
    let mailing: Mailing?
    let doorbell: Doorbell
    let courier: Courier
    let membership: PeopleMembership
    let kept: KeptParcels
    let keys: OpeningKeys

    init(_ parts: NodeParts, policy: KeepingPolicy = KeepingPolicy(), delay: Duration = .milliseconds(200), keeping keeps: Bool = true, mail: TestMail? = nil, other: (any Carrier)? = nil, beforeAccount: @escaping @Sendable (URL?) throws(MailError) -> Void = { _ in }) {
        kept = KeptParcels(store: parts.store, policy: policy, now: parts.now)
        keys = parts.membership.opening
        keeping = Keeping(me: parts.local.peer, network: parts.router.network(for: [KeepFrame.channel]), circle: parts.membership.circle, keys: parts.membership.opening, kept: kept, delay: delay)
        mailing = mail.map { server in
            Mailing(me: parts.local.peer, engine: parts.engine, membership: parts.membership, secrets: MemorySecrets(), enabled: true, delay: delay) { proxy throws(MailError) in
                try beforeAccount(proxy)
                return server.login(for: "\(UUID().uuidString.lowercased())@test.example")
            }
        }
        doorbell = Doorbell(me: parts.local.peer, engine: parts.engine, store: parts.store, membership: parts.membership, secrets: MemorySecrets(), proxied: false, knownHosts: ["localhost"], fence: .anyLocal, now: parts.now)
        membership = parts.membership
        courier = Courier(me: parts.local.peer, engine: parts.engine, membership: parts.membership, carriers: (keeps ? [keeping] : []) + (mailing.map { [$0] } ?? []) + (other.map { [$0] } ?? []), doorbell: doorbell)
    }

    func knowsDoorbell(of other: World.Node) async -> Bool {
        await !(membership.record(PushTarget.kind, of: other.peer) ?? Data()).isEmpty
    }

    func start() async throws {
        try await courier.start()
    }

    func close() async {
        await courier.close()
        keeping.close()
    }
}

extension KeptParcels {
    func count(from sender: PersonID? = nil) throws -> Int {
        try store.read { db in
            if let sender { return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM carriers_kept WHERE sender = ?", arguments: [sender.bytes]) ?? 0 }
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM carriers_kept") ?? 0
        }
    }

    func everything() throws -> Data {
        try store.read { db in try Data.fetchAll(db, sql: "SELECT recipient_key || parcel FROM carriers_kept").reduce(Data(), +) }
    }
}

let note = KindDescriptor(name: "test.note", category: .message(version: 1), maximumBytes: 64 * 1024, retention: .forever)

extension World.Node {
    var carriers: Carriers { module as! Carriers }

    func say(_ text: String, to other: World.Node) async throws {
        _ = try await engine.append(AppPayload(kind: note.name, version: 1, bytes: Data(text.utf8)), to: LogScope(.pair(other.peer.person), me: peer.person))
    }

    func heard(from other: World.Node) async -> UInt64 {
        let pair = LogScope(.pair(other.peer.person), me: peer.person)
        return (try? await engine.database { db in try db.log(pair, other.peer.device).contiguous }) ?? 0
    }

    func kept(for other: World.Node) -> Int {
        carriers.kept.waiting(for: ((try? other.carriers.keys.held()) ?? []).map(\.sealingKey.digest)).count
    }

    func keptCount() -> Int {
        (try? carriers.kept.count()) ?? 0
    }

    func heldMarks() async -> [HeldMark: UInt64] {
        guard case .maximum(let values) = try? await engine.state(of: HeldMark.kind.name) else { return [:] }
        return Dictionary(uniqueKeysWithValues: values.compactMap { key, value in (try? Wire.decode(HeldMark.self, from: key, limit: 1024)).map { ($0, value) } })
    }
}

