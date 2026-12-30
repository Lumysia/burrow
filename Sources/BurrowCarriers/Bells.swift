import BurrowChats
import BurrowCore
import BurrowPeople
import BurrowSync
import Foundation

struct DueBell: Hashable, Sendable {
    let scope: LogScope
    let letter: BellLetter
}

struct DueBells: Sendable {
    var bells: [DueBell] = []
    var wait: Duration?
}

package actor Bells {
    private struct Ringing: Hashable {
        let scope: LogScope
        let sequence: UInt64

        init(_ bell: DueBell) { (scope, sequence) = (bell.scope, bell.letter.sequence) }
    }

    struct Growth {
        let newest: UInt64
        let at: ContinuousClock.Instant
    }

    static let secretName = "bell-secrets"
    static let renewal: UInt64 = 30 * 24 * 60 * 60 * 1000
    static let secretsKept = 3
    static let life: UInt64 = 24 * 60 * 60 * 1000
    static let growthsKept = Duration.seconds(60)

    package nonisolated let book: BellBook
    private let me: PeerDevice
    private let engine: SyncEngine
    private let membership: PeopleMembership
    private let secrets: any SecretStore
    private let time: RingTime
    private let now: @Sendable () -> UInt64
    private var isCarrying = false
    private var ringing: [DeviceID: Set<Ringing>] = [:]
    private var handing: Set<LogScope> = []
    private(set) var growths: [LogScope: [Growth]] = [:]

    init(me: PeerDevice, engine: SyncEngine, store: Store, membership: PeopleMembership, secrets: any SecretStore, time: RingTime, now: @escaping @Sendable () -> UInt64) {
        self.me = me
        self.engine = engine
        self.membership = membership
        self.secrets = secrets
        self.time = time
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

    func grew(_ scope: LogScope) {
        let newest = book.newest(of: me.device, in: scope), now = time.now()
        var known = growths[scope] ?? []
        guard newest > known.last?.newest ?? 0 else { return }
        if let settled = known.lastIndex(where: { $0.at + Self.growthsKept < now }) { known.removeFirst(settled) }
        growths[scope] = known + [Growth(newest: newest, at: now)]
    }

    private func wait(for sequence: UInt64, in scope: LogScope, _ grace: Duration) -> Duration? {
        guard grace > .zero else { return nil }
        guard let growth = growths[scope]?.first(where: { $0.newest >= sequence }) else { return grace }
        let wait = growth.at + grace - time.now()
        return wait > .zero ? wait : nil
    }

    func due(for device: PeerDevice, after grace: Duration = .zero) async -> DueBells {
        var due = DueBells()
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
                if let windows, !(await mayRead(sent, in: scope, windows)) { continue }
                if let wait = wait(for: sent.dot.sequence, in: scope, grace) {
                    due.wait = min(due.wait ?? wait, wait)
                    continue
                }
                let letter = BellLetter(group: group, author: me.device, sequence: sent.dot.sequence, time: sent.time, content: sent.content, attachments: sent.attachments)
                due.bells.append(DueBell(scope: scope, letter: letter))
            }
        }
        due.bells.sort { ($0.letter.time, $0.letter.sequence) < ($1.letter.time, $1.letter.sequence) }
        return due
    }

    private func mayRead(_ sent: SentMessage, in scope: LogScope, _ windows: ReaderWindows) async -> Bool {
        for dot in [sent.dot, sent.edit].compactMap(\.self) {
            guard let entry = try? await engine.entry(dot, in: scope)?.decoded(), windows.allows(entry) else { return false }
        }
        return true
    }

    func take(_ due: [DueBell], for device: PeerDevice) -> [DueBell] {
        let taken = due.filter { !ringing[device.device, default: []].contains(Ringing($0)) && !book.hasRung(device.device, with: $0) }
        ringing[device.device, default: []].formUnion(taken.map(Ringing.init))
        return taken
    }

    func release(_ taken: [DueBell], for device: PeerDevice) {
        ringing[device.device]?.subtract(taken.map(Ringing.init))
    }

    func rang(_ device: PeerDevice, with bells: [DueBell]) {
        book.rang(device.device, with: bells, forgettingBefore: oldest)
    }

    private var oldest: UInt64 { now() - min(now(), Self.life) }

    private func held() throws(BurrowError) -> [BellSecret] {
        try secrets.reading(Self.secretName).flatMap { try? Wire.decode([BellSecret].self, from: $0, limit: 1024) } ?? []
    }
}
