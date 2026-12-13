import BurrowCore
import Foundation

enum SyncFrame: Hashable, Sendable, Codable {
    case holdings(LogScope, [Holding])
    case entries([SignedEntry])

    static let channel: ChannelName = "sync"
    static let batchBytes = SignedEntry.maximumBytes
    static let maximumBytes = 2 * SignedEntry.maximumBytes + 64 * 1024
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
    var known: [LogScope: [DeviceID: UInt64]] = [:]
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
        for peer in peers where sessions[peer] == nil {
            guard let link = try? await network.link(to: peer) else { continue }
            await adopt(link)
        }
        await refreshHistory()
    }

    func adopt(_ link: any Link) async {
        if me.peer.device < link.peer.device {
            guard let channel = try? await link.open(SyncFrame.channel) else { return }
            await attach(channel)
        } else {
            let channels = link.incoming
            Task { [weak self] in
                for await channel in channels where channel.name == SyncFrame.channel {
                    await self?.attach(channel)
                }
            }
        }
    }

    func attach(_ channel: any Channel) async {
        let peer = channel.peer
        var scopes = Set<LogScope>()
        for scope in await membership.scopes(sharedWith: peer.person) where await membership.devices(in: scope).contains(where: { $0.peer == peer && $0.isActive }) {
            scopes.insert(scope)
        }
        guard !scopes.isEmpty else { return await channel.close() }
        if let old = sessions[peer] { await old.session.close() }
        let session = SyncSession(channel: channel, scopes: scopes)
        sessions[peer] = SessionState(session: session)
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

    private func detach(_ session: SyncSession) async {
        guard sessions[session.peer]?.session.id == session.id else { return }
        sessions[session.peer] = nil
        await session.close()
        await refreshHistory()
    }

    private func handle(_ frame: SyncFrame, from session: SyncSession) async {
        guard sessions[session.peer]?.session.id == session.id else { return }
        switch frame {
        case .holdings(let scope, let holdings):
            guard session.scopes.contains(scope) else { return }
            try? database { db in
                let reported = Dictionary(holdings.map { ($0.author, $0) }, uniquingKeysWith: { first, _ in first })
                for author in Set(try db.authors(in: scope)).union(reported.keys) {
                    try db.report(reported[author] ?? Holding(author: author, contiguous: 0, highest: 0), from: session.peer.device, in: scope)
                }
            }
            sessions[session.peer]?.known[scope, default: [:]].merge(holdings.map { ($0.author, $0.contiguous) }, uniquingKeysWith: max)
            send(scope, to: session.peer)
        case .entries(let entries):
            var touched = Set<LogScope>()
            var devices: [LogScope: [ScopeDevice]] = [:]
            for signed in entries {
                guard let scope = signed.decoded()?.scope, session.scopes.contains(scope) else { continue }
                if devices[scope] == nil { devices[scope] = await membership.devices(in: scope) }
                if let scope = try? receive(signed, devices: devices[scope] ?? []) { touched.insert(scope) }
            }
            publishRecordChanges()
            for scope in touched.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
                if let holdings = try? database({ db in try db.holdings(scope) }) {
                    session.send(.holdings(scope, holdings))
                }
                await spread(scope)
            }
        }
        await refreshHistory()
    }

    func spread(_ scope: LogScope) async {
        for peer in sessions.keys.sorted(by: { $0.device < $1.device }) where sessions[peer]?.session.scopes.contains(scope) == true {
            send(scope, to: peer)
        }
    }

    private func send(_ scope: LogScope, to peer: PeerDevice) {
        guard let state = sessions[peer], let known = state.known[scope] else { return }
        let batches: [(DeviceID, UInt64, [SignedEntry])] = (try? database { db in
            try db.authors(in: scope).compactMap { author in
                let mine = try db.log(scope, author).contiguous
                let theirs = known[author] ?? 0
                guard mine > theirs else { return nil }
                return (author, mine, try db.entries(scope, author, after: theirs, through: mine))
            }
        }) ?? []
        var batch: [SignedEntry] = []
        var size = 0
        for (author, mine, entries) in batches {
            for entry in entries {
                if size + entry.body.count > SyncFrame.batchBytes, !batch.isEmpty {
                    state.session.send(.entries(batch))
                    batch = []
                    size = 0
                }
                batch.append(entry)
                size += entry.body.count + 4 * 1024
            }
            sessions[peer]?.known[scope, default: [:]][author] = mine
        }
        if !batch.isEmpty { state.session.send(.entries(batch)) }
    }
}
