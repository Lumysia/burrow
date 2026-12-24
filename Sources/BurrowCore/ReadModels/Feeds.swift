import Foundation
import Observation

package struct MomentPage: Sendable {
    package let moments: [Moment]
    package let hasOlder: Bool

    package init(moments: [Moment], hasOlder: Bool) {
        self.moments = moments
        self.hasOlder = hasOlder
    }
}

@MainActor
@Observable
public final class MomentFeed {
    package typealias PageLoader = @Sendable (_ before: Moment?, _ limit: Int) async throws(BurrowError) -> MomentPage
    static let pageSize = 20

    public private(set) var moments: [Moment] = []
    public private(set) var hasOlder = true
    public private(set) var isLoadingOlder = false
    @ObservationIgnored private var oldestPaged: Moment?
    @ObservationIgnored private var changes = PageChanges<Moment>()
    @ObservationIgnored private let loadPage: PageLoader

    package init(loadPage: @escaping PageLoader) {
        self.loadPage = loadPage
    }

    public func loadOlder() async throws(BurrowError) {
        guard hasOlder, !isLoadingOlder else { return }
        isLoadingOlder = true
        defer { isLoadingOlder = false }
        changes.begin()
        let page = try await loadPage(oldestPaged, Self.pageSize)
        hasOlder = page.hasOlder
        oldestPaged = page.moments.max(by: Self.newestFirst) ?? oldestPaged
        merge(changes.applied(to: page.moments, reaching: isInReach))
    }

    package func apply(_ moment: Moment) {
        if isLoadingOlder { changes.note(moment) }
        if isInReach(moment) { merge([moment]) }
    }

    private func isInReach(_ moment: Moment) -> Bool {
        guard hasOlder, let oldestPaged else { return true }
        return !Self.newestFirst(oldestPaged, moment)
    }

    package func forget(_ moment: MomentID) {
        if isLoadingOlder { changes.noteRemoval(of: moment) }
        moments.removeAll { $0.id == moment }
    }

    private func merge(_ incoming: [Moment]) {
        var byID = Dictionary(moments.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        for moment in incoming { byID[moment.id] = moment }
        moments = byID.values.sorted(by: Self.newestFirst)
    }

    package static func newestFirst(_ lhs: Moment, _ rhs: Moment) -> Bool {
        lhs.postedAt != rhs.postedAt ? lhs.postedAt > rhs.postedAt : lhs.id > rhs.id
    }
}

@MainActor
@Observable
public final class HistoryStatus {
    public private(set) var overall: BackfillState = .complete
    public private(set) var gaps: [HistoryGap] = []

    package init() {}

    package func update(overall: BackfillState, gaps: [HistoryGap]) {
        self.overall = overall
        self.gaps = gaps
    }

    public func gaps(in scope: Scope) -> [HistoryGap] {
        gaps.filter { $0.scope == scope }
    }

    public func state(of scope: Scope) -> BackfillState {
        let states = gaps(in: scope).map(\.state)
        return states.first { if case .fetching = $0 { true } else { false } }
            ?? states.first { $0 == .waitingForSource }
            ?? states.first { if case .missing = $0 { true } else { false } }
            ?? .complete
    }
}
