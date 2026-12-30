import BurrowCore
import Foundation

struct LogView: Sendable {
    let author: DeviceID
    let position: LogPosition
    let stored: UInt64
    let reports: [DeviceID: Holding]
    let pruned: [(range: ClosedRange<UInt64>, unseen: Bool)]
    let furthest: UInt64

    var highestKnown: UInt64 { min(max(stored, reports.values.map(\.highest).max() ?? 0), furthest) }
}

extension SyncEngine {
    func refreshHistory() async {
        historyTurn += 1
        let turn = historyTurn
        var gaps: [HistoryGap] = []
        var stillFetching: [LogScope: [DeviceID: UInt64]] = [:]
        let shared = Set(await membership.scopes())
        for scope in (try? reading({ db in try db.knownScopes() })) ?? [] {
            guard let visible = scope.scope(for: me.peer.person) else { continue }
            let devices = await membership.devices(in: scope)
            let sources = shared.contains(scope) ? Set(devices.filter { $0.isActive && $0.peer.device != me.peer.device }.map(\.peer.device)) : []
            let views = (try? database { db in
                try db.authors(in: scope).map { author in
                    LogView(
                        author: author, position: try db.log(scope, author), stored: try db.highestStored(scope, author), reports: try db.reports(scope, author),
                        pruned: try db.pruned(scope, author), furthest: try db.furthest(of: author, in: scope, among: devices)
                    )
                }
            }) ?? []
            for view in views where view.author != me.peer.device && !view.position.forked {
                for pruned in view.pruned where pruned.unseen {
                    gaps.append(HistoryGap(scope: visible, author: view.author, sequences: pruned.range, state: .missing(.pastRetention)))
                }
                let contiguous = view.position.contiguous
                guard view.highestKnown > contiguous else { continue }
                let holders = view.reports.filter { sources.contains($0.key) && $0.value.contiguous > contiguous }
                let state: BackfillState
                if let source = sessions.values.map(\.session.peer).sorted(by: { $0.device < $1.device }).first(where: { holders[$0.device] != nil }) {
                    let start = fetching[scope]?[view.author] ?? contiguous
                    stillFetching[scope, default: [:]][view.author] = start
                    state = .fetching(from: source, received: Int(clamping: contiguous - min(start, contiguous)), total: Int(clamping: view.highestKnown - min(start, contiguous)))
                } else if !holders.isEmpty || !sources.allSatisfy({ view.reports[$0] != nil }) {
                    state = .waitingForSource
                } else {
                    state = .missing(.noDeviceKeptIt)
                }
                gaps.append(HistoryGap(scope: visible, author: view.author, sequences: (contiguous + 1)...view.highestKnown, state: state))
            }
        }
        guard turn == historyTurn else { return }
        fetching = stillFetching
        guard gaps != publishedGaps else { return }
        publishedGaps = gaps
        let overall = Self.overall(gaps)
        let history = history
        await MainActor.run { history.update(overall: overall, gaps: gaps) }
        hub.publish(.historyChanged)
    }

    static func overall(_ gaps: [HistoryGap]) -> BackfillState {
        var received = 0
        var total: Int? = 0
        var source: PeerDevice?
        for gap in gaps {
            guard case .fetching(let from, let count, let size) = gap.state else { continue }
            source = source ?? from
            received = saturatedSum(received, count)
            total = total.flatMap { sum in size.map { saturatedSum(sum, $0) } }
        }
        if let source { return .fetching(from: source, received: received, total: total) }
        if gaps.contains(where: { $0.state == .waitingForSource }) { return .waitingForSource }
        return gaps.first { if case .missing = $0.state { true } else { false } }?.state ?? .complete
    }
    private static func saturatedSum(_ first: Int, _ second: Int) -> Int {
        let (sum, overflow) = first.addingReportingOverflow(second)
        return overflow ? .max : sum
    }
}
