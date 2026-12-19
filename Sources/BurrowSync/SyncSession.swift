import BurrowCore
import Foundation

package enum SyncFrame: Hashable, Sendable, Codable {
    case holdings(LogScope, [Holding])
    case want(LogScope, [Holding])
    case entries([SignedEntry])
    case list(Data)

    package static let channel: ChannelName = "sync"
    static let batchBytes = SignedEntry.maximumBytes
    static let sendBudget = 4 * batchBytes
    static let pageSize = 64
    static let maximumBytes = 2 * SignedEntry.maximumBytes + 64 * 1024
    static let listBytes = 64 * 1024
}

final class SyncSession: Sendable {
    let id = UUID()
    let channel: any Channel
    let scopes: Set<LogScope>
    private let outbox: AsyncStream<Data>.Continuation
    private let sender: Task<Void, Never>

    init(channel: any Channel, scopes: Set<LogScope>) {
        self.channel = channel
        self.scopes = scopes
        let (stream, outbox) = AsyncStream<Data>.makeStream()
        self.outbox = outbox
        sender = Task {
            for await frame in stream {
                do { try await channel.send(frame) } catch { break }
            }
        }
    }

    var peer: PeerDevice { channel.peer }

    func send(_ frame: SyncFrame) {
        guard let bytes = try? Wire.encode(frame) else { return }
        outbox.yield(bytes)
    }

    func close() async {
        outbox.finish()
        sender.cancel()
        await channel.close()
    }
}

struct SessionState: Sendable {
    let session: SyncSession
    let lowerOpened: Bool
    var known: [LogScope: [DeviceID: UInt64]] = [:]
    var forwarded: Set<Digest> = []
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
        let lowerOpens = link.peer.device < me.peer.device
        Task { [weak self] in
            for await channel in channels where channel.name == SyncFrame.channel {
                await self?.attach(channel, lowerOpened: lowerOpens)
            }
        }
        if !lowerOpens { await open(on: link) }
    }

    private func open(on link: any Link) async {
        guard let channel = try? await link.open(SyncFrame.channel) else {
            if let current = links[link.peer], current as AnyObject === link as AnyObject { links[link.peer] = nil }
            return
        }
        await attach(channel, lowerOpened: me.peer.device < link.peer.device)
    }

    func sharedScopes(with peer: PeerDevice) async -> Set<LogScope> {
        var scopes = Set<LogScope>()
        for scope in await membership.scopes(sharedWith: peer.person) where await membership.devices(in: scope).contains(where: { $0.peer == peer && $0.isActive }) {
            scopes.insert(scope)
        }
        return scopes
    }

    func reattach() async {
        for (peer, link) in links where !isAttached(peer) {
            guard !(await sharedScopes(with: peer)).isEmpty, !isAttached(peer) else { continue }
            await open(on: link)
        }
    }

    private func isAttached(_ peer: PeerDevice) -> Bool {
        sessions.values.contains { $0.session.peer == peer }
    }

    func attach(_ channel: any Channel, lowerOpened: Bool) async {
        let peer = channel.peer
        let scopes = await sharedScopes(with: peer)
        guard !scopes.isEmpty else { return await channel.close() }
        if let (id, existing) = sessions.first(where: { $0.value.session.peer == peer }) {
            guard lowerOpened, !existing.lowerOpened else { return await channel.close() }
            sessions[id] = nil
            await existing.session.close()
        }
        let session = SyncSession(channel: channel, scopes: scopes)
        sessions[session.id] = SessionState(session: session, lowerOpened: lowerOpened)
        await forwardLists(through: session.id)
        for scope in scopes.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            if let holdings = try? database({ db in try db.holdings(scope) }) {
                session.send(.holdings(scope, holdings))
            }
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
        guard sessions[session.id] != nil else { return }
        switch frame {
        case .holdings(let scope, let holdings):
            guard session.scopes.contains(scope) else { return }
            record(holdings, in: scope, from: session.peer.device)
            sessions[session.id]?.known[scope, default: [:]].merge(holdings.map { ($0.author, $0.contiguous) }, uniquingKeysWith: max)
            await send(scope, to: session.id)
        case .want(let scope, let holdings):
            guard session.scopes.contains(scope) else { return }
            record(holdings, in: scope, from: session.peer.device)
            sessions[session.id]?.known[scope] = Dictionary(holdings.map { ($0.author, $0.contiguous) }, uniquingKeysWith: max)
            await send(scope, to: session.id)
        case .list(let bytes):
            guard session.peer.person == me.peer.person, bytes.count <= SyncFrame.listBytes else { return }
            await membership.take(list: bytes)
        case .entries(let entries):
            let touched = await receive(entries, in: session.scopes)
            for scope in touched.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
                if let holdings = try? database({ db in try db.holdings(scope) }) {
                    session.send(.holdings(scope, holdings))
                }
                await spread(scope)
            }
        }
        await refreshHistory()
        resumeSettled()
    }

    func record(_ holdings: [Holding], in scope: LogScope, from reporter: DeviceID) {
        try? database { db in
            let reported = Dictionary(holdings.map { ($0.author, $0) }, uniquingKeysWith: { first, _ in first })
            for author in Set(try db.authors(in: scope)).union(reported.keys) {
                try db.report(reported[author] ?? Holding(author: author, contiguous: 0, highest: 0), from: reporter, in: scope)
            }
        }
        for route in handed.keys { handed[route]?[reporter]?[scope] = nil }
        let projections = projections
        Task { for projection in projections { await projection.holdingsChanged(in: scope) } }
    }

    func spread(_ scope: LogScope) async {
        for watcher in growthWatchers.values { watcher.yield(scope) }
        for (id, state) in sessions where state.session.scopes.contains(scope) {
            await send(scope, to: id)
        }
    }

    private func send(_ scope: LogScope, to id: UUID) async {
        guard let peer = sessions[id]?.session.peer else { return }
        let windows = await membership.windows(of: peer.person, in: scope)
        guard let state = sessions[id], let known = state.known[scope] else { return }
        let positions = (try? database { db in try db.authors(in: scope).map { ($0, try db.log(scope, $0).contiguous) } }) ?? []
        var budget = SyncFrame.sendBudget
        var batch: [SignedEntry] = []
        var size = 0
        for (author, mine) in positions {
            var theirs = known[author] ?? 0
            while theirs < mine, budget > 0 {
                let page = (try? database { db in try db.page(scope, author, after: theirs, through: mine, limit: SyncFrame.pageSize) }) ?? []
                guard !page.isEmpty else {
                    theirs = mine
                    break
                }
                for (sequence, entry) in page where budget > 0 {
                    guard windows?.allows(sequence, of: author) ?? true else {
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
