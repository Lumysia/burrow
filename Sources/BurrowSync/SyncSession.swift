import BurrowCore
import Foundation
import Synchronization

package enum SyncFrame: Hashable, Sendable, Codable {
    case holdings(LogScope, [Holding])
    case want(LogScope, [Holding])
    case entries([SignedEntry])
    case list(Data)
    case heads(LogScope, [Digest])
    case wantStrays(LogScope, [Digest])
    case strays(LogScope, [SignedEntry])

    package static let channel: ChannelName = "sync"
    static let batchBytes = SignedEntry.maximumBytes
    static let sendBudget = 4 * batchBytes
    static let backlog = 4 * sendBudget
    static let pageSize = 64
    static let maximumBytes = 2 * SignedEntry.maximumBytes + 64 * 1024
    static let listBytes = 64 * 1024
}

final class SyncSession: Sendable {
    private struct Backlog {
        var bytes = 0
        var isFull = false
    }

    let id = UUID()
    let channel: any Channel
    private let outbox: AsyncStream<Data>.Continuation
    private let queued: AsyncStream<Data>
    private let sender = Mutex<Task<Void, Never>?>(nil)
    private let backlog = Mutex(Backlog())

    init(channel: any Channel) {
        self.channel = channel
        (queued, outbox) = AsyncStream.makeStream()
    }

    func start(drained: @escaping @Sendable (SyncSession) async -> Void) {
        let task = Task { [queued, channel, weak self] in
            for await frame in queued {
                do { try await channel.send(frame) } catch { break }
                guard let self else { break }
                if sent(frame) { await drained(self) }
            }
        }
        sender.withLock { $0 = task }
    }

    private func sent(_ frame: Data) -> Bool {
        backlog.withLock { backlog in
            backlog.bytes -= frame.count
            guard backlog.isFull, backlog.bytes <= SyncFrame.backlog / 2 else { return false }
            backlog.isFull = false
            return true
        }
    }

    var peer: PeerDevice { channel.peer }

    var isFull: Bool { backlog.withLock { $0.isFull } }

    var backlogBytes: Int { backlog.withLock { $0.bytes } }

    func send(_ frame: SyncFrame) {
        guard let bytes = try? Wire.encode(frame) else { return }
        guard bytes.count <= SyncFrame.maximumBytes else {
            return Trace(.sync).problem("a frame of \(bytes.count) bytes for \(peer.logCode) is over the limit and was not sent")
        }
        backlog.withLock { backlog in
            backlog.bytes += bytes.count
            backlog.isFull = backlog.isFull || backlog.bytes >= SyncFrame.backlog
        }
        outbox.yield(bytes)
    }

    func close() async {
        outbox.finish()
        sender.withLock { $0?.cancel() }
        await channel.close()
    }
}

struct SessionState: Sendable {
    let session: SyncSession
    var scopes: Set<LogScope> = []
    var known: [LogScope: [DeviceID: UInt64]] = [:]
    var forwarded: Set<Digest> = []
    var waiting: Set<LogScope> = []
    var asking: Set<LogScope> = []
    var told: [LogScope: [Digest]] = [:]
    var heard: [LogScope: [Digest]] = [:]
    var sought: [LogScope: Set<Digest>] = [:]
    var owed: [LogScope: [Digest]] = [:]
}

extension SyncEngine {
    package func catchUp() async {
        var peers = Set<PeerDevice>()
        let scopes = await membership.scopes()
        let now = clock.now()
        try? database { db in for scope in scopes { _ = try db.joined(scope, at: now) } }
        for scope in scopes {
            for device in await membership.devices(in: scope) where device.isActive && device.peer.device != me.peer.device {
                peers.insert(device.peer)
            }
        }
        let start = ContinuousClock.now
        let network = network
        let linked = await withTaskGroup(of: Bool.self) { group in
            for peer in peers {
                group.addTask { (try? await network.link(to: peer)) != nil }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        Trace(.sync).note("catch-up: \(linked) of \(peers.count) devices linked in \(start.millisecondsSince) ms")
        await refreshHistory()
    }

    func adopt(_ link: any Link) async {
        links[link.peer] = link
        let channels = link.incoming
        Task { [weak self] in
            for await channel in channels where channel.name == SyncFrame.channel {
                await self?.attach(channel, on: link)
            }
        }
        if me.peer.device < link.peer.device { await open(on: link) }
    }

    private func open(on link: any Link) async {
        guard let channel = try? await link.open(SyncFrame.channel) else {
            if isCurrent(link) { links[link.peer] = nil }
            return
        }
        await attach(channel, on: link)
    }

    private func isCurrent(_ link: any Link) -> Bool {
        links[link.peer].map { $0 as AnyObject === link as AnyObject } ?? false
    }

    func sharedScopes(with peer: PeerDevice) async -> Set<LogScope> {
        var scopes = Set<LogScope>()
        for scope in await membership.scopes(sharedWith: peer.person) where await membership.devices(in: scope).contains(where: { $0.peer == peer && $0.isActive }) {
            scopes.insert(scope)
        }
        return scopes
    }

    func rescope(_ id: UUID) async {
        guard let peer = sessions[id]?.session.peer else { return }
        var version: Int
        var scopes: Set<LogScope>
        repeat {
            version = membershipVersion
            scopes = await sharedScopes(with: peer)
        } while version != membershipVersion
        guard var state = sessions[id] else { return }
        state.scopes = scopes
        state.known = state.known.filter { scopes.contains($0.key) }
        sessions[id] = state
    }

    func attach(_ channel: any Channel, on link: any Link) async {
        let old = sessions.first { $0.value.session.peer == channel.peer }
        guard old == nil || isCurrent(link) else { return await channel.close() }
        let session = SyncSession(channel: channel)
        if let old { sessions[old.key] = nil }
        sessions[session.id] = SessionState(session: session)
        session.start { [weak self] session in await self?.drained(session) }
        await old?.value.session.close()
        await rescope(session.id)
        await forwardLists(through: session.id)
        for scope in (sessions[session.id]?.scopes ?? []).sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            sendHoldings(of: scope, through: session)
        }
        let frames = channel.messages
        Task { [weak self] in
            do {
                for try await bytes in frames {
                    guard let frame = try? Wire.decode(SyncFrame.self, from: bytes, limit: SyncFrame.maximumBytes) else { continue }
                    await self?.handle(frame, from: session)
                }
            } catch {}
            await self?.detach(session)
        }
    }

    func forwardLists(through id: UUID) async {
        guard let peer = sessions[id]?.session.peer, peer.person == me.peer.person else { return }
        for list in await membership.lists() where sessions[id]?.forwarded.contains(list.id) == false {
            sessions[id]?.forwarded.insert(list.id)
            sessions[id]?.session.send(.list(list.bytes))
        }
    }

    private func detach(_ session: SyncSession) async {
        guard sessions.removeValue(forKey: session.id) != nil else { return }
        await session.close()
        await refreshHistory()
    }

    private func handle(_ frame: SyncFrame, from session: SyncSession) async {
        guard let scopes = sessions[session.id]?.scopes, !scopes.isEmpty else { return }
        switch frame {
        case .holdings(let scope, let holdings):
            guard scopes.contains(scope) else { return }
            let holdings = await record(holdings, in: scope, from: session.peer.device)
            sessions[session.id]?.known[scope, default: [:]].merge(holdings.map { ($0.author, $0.contiguous) }, uniquingKeysWith: max)
            await send(scope, to: session.id)
        case .want(let scope, let holdings):
            guard scopes.contains(scope) else { return }
            let holdings = await record(holdings, in: scope, from: session.peer.device)
            sessions[session.id]?.known[scope] = Dictionary(holdings.map { ($0.author, $0.contiguous) }, uniquingKeysWith: max)
            sendHoldings(of: scope, through: session)
            await send(scope, to: session.id)
        case .list(let bytes):
            guard session.peer.person == me.peer.person, bytes.count <= SyncFrame.listBytes else { return }
            await membership.take(list: bytes)
        case .entries(let entries):
            let touched = await receive(entries, in: scopes)
            for scope in touched.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
                sendHoldings(of: scope, through: session)
                await spread(scope)
                await askForStrays(in: scope, from: session)
            }
            for scope in Set(entries.compactMap { $0.decoded()?.scope }).intersection(scopes).subtracting(touched) { sendHoldings(of: scope, through: session) }
        case .heads(let scope, let heads):
            guard scopes.contains(scope) else { return }
            await hear(heads, of: scope, from: session)
        case .wantStrays(let scope, let ids):
            guard scopes.contains(scope) else { return }
            sendStrays(ids, of: scope, through: session)
        case .strays(let scope, let entries):
            guard scopes.contains(scope) else { return }
            await take(strays: entries, of: scope, from: session)
        }
        await refreshHistory()
        await resumeSettled()
    }

    func sendHoldings(of scope: LogScope, through session: SyncSession, asking: Bool = false) {
        guard !session.isFull else {
            sessions[session.id]?.waiting.insert(scope)
            if asking { sessions[session.id]?.asking.insert(scope) }
            return
        }
        if let holdings = try? reading({ db in try db.holdings(scope) }) { session.send(asking ? .want(scope, holdings) : .holdings(scope, holdings)) }
        sendHeads(of: scope, through: session)
    }

    private func drained(_ session: SyncSession) async {
        guard let state = sessions[session.id] else { return }
        sessions[session.id]?.waiting = []
        sessions[session.id]?.asking = []
        sessions[session.id]?.owed = [:]
        for (scope, ids) in state.owed { sendStrays(ids, of: scope, through: session) }
        for scope in state.waiting.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            sendHoldings(of: scope, through: session, asking: state.asking.contains(scope))
            await send(scope, to: session.id)
        }
    }

    func record(_ holdings: [Holding], in scope: LogScope, from reporter: DeviceID) async -> [Holding] {
        let members = Set(await membership.devices(in: scope).map(\.peer.device))
        let known = (try? database { db -> [Holding] in
            let authors = members.union(try db.loggedAuthors(in: scope))
            let reported = Dictionary(holdings.lazy.filter { authors.contains($0.author) }.map { ($0.author, $0) }, uniquingKeysWith: { first, _ in first })
            for author in authors.intersection(try db.authors(in: scope)).union(reported.keys) {
                try db.report(reported[author] ?? Holding(author: author, contiguous: 0, highest: 0), from: reporter, in: scope)
            }
            return Array(reported.values)
        }) ?? []
        for route in handed.keys { handed[route]?[reporter]?[scope] = nil }
        let projections = projections
        Task { for projection in projections { await projection.holdingsChanged(in: scope) } }
        return known
    }

    func forgetUnknownReports() async {
        for scope in (try? reading({ db in try db.knownScopes() })) ?? [] {
            let members = Set(await membership.devices(in: scope).map(\.peer.device))
            try? database { db in try db.forgetReports(in: scope, except: members.union(db.loggedAuthors(in: scope))) }
        }
    }

    func spread(_ scope: LogScope) async {
        for watcher in growthWatchers.values { watcher.yield(scope) }
        for (id, state) in sessions where state.scopes.contains(scope) {
            await send(scope, to: id)
        }
    }

    private func send(_ scope: LogScope, to id: UUID) async {
        guard let peer = sessions[id]?.session.peer else { return }
        let windows = await membership.windows(of: peer.person, in: scope)
        guard let state = sessions[id], let known = state.known[scope] else { return }
        guard !state.session.isFull else {
            sessions[id]?.waiting.insert(scope)
            return
        }
        let positions = (try? reading { db in try db.authors(in: scope).map { ($0, try db.log(scope, $0).contiguous) } }) ?? []
        var budget = SyncFrame.sendBudget
        var batch: [SignedEntry] = []
        var size = 0
        for (author, mine) in positions {
            var theirs = known[author] ?? 0
            while theirs < mine, budget > 0 {
                let page = (try? reading { db in try db.page(scope, author, after: theirs, through: mine, limit: SyncFrame.pageSize) }) ?? []
                guard !page.isEmpty else {
                    theirs = mine
                    break
                }
                for (sequence, entry) in page where budget > 0 {
                    guard windows?.allows(entry) ?? true else {
                        theirs = sequence
                        continue
                    }
                    let cost = entry.body.count + 4 * 1024
                    if size + cost > SyncFrame.batchBytes, !batch.isEmpty {
                        state.session.send(.entries(batch))
                        batch = []
                        size = 0
                    }
                    batch.append(entry)
                    size += cost
                    budget -= cost
                    theirs = sequence
                }
            }
            sessions[id]?.known[scope, default: [:]][author] = theirs
        }
        if !batch.isEmpty { state.session.send(.entries(batch)) }
    }
}
