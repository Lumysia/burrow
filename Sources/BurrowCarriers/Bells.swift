import BurrowChats
import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation

struct DueBell: Hashable, Sendable {
    let scope: LogScope
    let letter: BellLetter
}

package actor Bells {
    static let secretName = "bell-secrets"
    static let renewal: UInt64 = 30 * 24 * 60 * 60 * 1000
    static let secretsKept = 3
    static let life: UInt64 = 24 * 60 * 60 * 1000

    package nonisolated let book: BellBook
    private let me: PeerDevice
    private let engine: SyncEngine
    private let membership: PeopleMembership
    private let secrets: any SecretStore
    private let now: @Sendable () -> UInt64
    private var isCarrying = false
    private var handing: Set<LogScope> = []

    init(me: PeerDevice, engine: SyncEngine, store: Store, membership: PeopleMembership, secrets: any SecretStore, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.engine = engine
        self.membership = membership
        self.secrets = secrets
        self.now = now
        book = BellBook(store: store)
    }

    package func reader() async throws(BurrowError) -> BellReader {
        var held = try held()
        if held.first.map({ now() >= $0.since + Self.renewal }) ?? true {
            held = [BellSecret(bytes: Randomness.bytes(32), since: now())] + held.prefix(Self.secretsKept - 1)
            guard let bytes = try? Wire.encode(held) else { throw .invalid }
            try secrets.writing(bytes, as: Self.secretName)
            await handKeys()
        }
        return BellReader(secrets: held.map(\.bytes), friends: membership.circle.friends.sorted())
    }

    func setCarrying(_ carrying: Bool) async {
        isCarrying = carrying
        await handKeys()
    }

    func handKeys() async {
        guard isCarrying else { return }
        for scope in await membership.scopes() { await handKey(in: scope) }
    }

    func handKey(in scope: LogScope) async {
        guard isCarrying, case .pair(let friend) = scope.scope(for: me.person), let secret = try? held().first else { return }
        let key = BellKey(of: secret.bytes, for: friend)
        guard book.key(of: me.device, in: scope) != key, handing.insert(scope).inserted else { return }
        defer { handing.remove(scope) }
        _ = try? await engine.append(AppPayload(kind: BellSecret.kind.name, version: 1, bytes: key.bytes), to: scope)
    }

    func key(for device: PeerDevice) -> BellKey? {
        device.person == me.person ? nil : book.key(of: device.device, in: LogScope(.pair(device.person), me: me.person))
    }

    func due(for device: PeerDevice) async -> [DueBell] {
        var due: [DueBell] = []
        for scope in await membership.scopes(sharedWith: device.person) {
            let group: GroupID?
            switch scope {
            case .pair: group = nil
            case .group(let id): group = id
            case .own, .roster: continue
            }
            guard await membership.devices(in: scope).contains(where: { $0.peer == device && $0.isActive }) else { continue }
            let held = (try? await engine.holders(of: me.device, in: scope))?[device.device] ?? 0
            let windows = await membership.windows(of: device.person, in: scope)
            for sent in book.unrung(for: device.device, from: me.device, in: scope, after: held, since: oldest) {
                if let windows {
                    guard let entry = try? await engine.entry(sent.dot, in: scope)?.decoded(), windows.allows(entry) else { continue }
                }
                let letter = BellLetter(group: group, author: me.device, sequence: sent.dot.sequence, time: sent.time, content: sent.content, attachments: sent.attachments)
                due.append(DueBell(scope: scope, letter: letter))
            }
        }
        return due.sorted { ($0.letter.time, $0.letter.sequence) < ($1.letter.time, $1.letter.sequence) }
    }

    func rang(_ device: PeerDevice, with bells: [DueBell]) {
        book.rang(device.device, with: bells, forgettingBefore: oldest)
    }

    private var oldest: UInt64 { now() - min(now(), Self.life) }

    private func held() throws(BurrowError) -> [BellSecret] {
        try secrets.reading(Self.secretName).flatMap { try? Wire.decode([BellSecret].self, from: $0, limit: 1024) } ?? []
    }
}
