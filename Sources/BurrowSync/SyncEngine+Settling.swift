import BurrowCore
import Foundation

struct Settling {
    enum Goal {
        case syncedFromOwnDevices
        case held(by: DeviceID, author: DeviceID, through: UInt64, in: LogScope)
    }

    let goal: Goal
    let continuation: CheckedContinuation<Bool, Never>
}

extension SyncEngine {
    package func settledWithOwnDevices(within limit: Duration) async -> Bool {
        await settle(.syncedFromOwnDevices, within: limit)
    }

    package func handedOver(to device: DeviceID, through sequence: UInt64, in scope: LogScope, within limit: Duration) async -> Bool {
        catchUpSoon()
        return await settle(.held(by: device, author: me.peer.device, through: sequence, in: scope), within: limit)
    }

    func resumeSettled() async {
        for (id, waiting) in settling where await isReached(waiting.goal) {
            settling.removeValue(forKey: id)?.continuation.resume(returning: true)
        }
    }

    private func settle(_ goal: Settling.Goal, within limit: Duration) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                settling[id] = Settling(goal: goal, continuation: continuation)
                Task { [weak self] in
                    await self?.resumeSettled()
                    try? await Task.sleep(for: limit)
                    await self?.stopWaiting(id)
                }
            }
        } onCancel: {
            Task { await self.stopWaiting(id) }
        }
    }

    private func stopWaiting(_ id: UUID) {
        settling.removeValue(forKey: id)?.continuation.resume(returning: false)
    }

    private func isReached(_ goal: Settling.Goal) async -> Bool {
        switch goal {
        case .syncedFromOwnDevices:
            let scope = LogScope.own(me.peer.person)
            let devices = await membership.devices(in: scope)
            return sessions.values.contains { state in
                guard state.session.peer.person == me.peer.person, let known = state.known[scope] else { return false }
                return (try? reading { db in
                    try known.allSatisfy { author, through in
                        try db.log(scope, author).contiguous >= min(through, db.furthest(of: author, in: scope, among: devices))
                    }
                }) ?? false
            }
        case .held(let device, let author, let sequence, let scope):
            let reports = (try? reading { db in try db.reports(scope, author) }) ?? [:]
            return (reports[device]?.contiguous ?? 0) >= sequence
        }
    }
}
