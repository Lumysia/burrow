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
    /// Waits until this device holds every entry of its person's own scope that one of the
    /// person's other devices says it holds, on a live sync session with it, and returns whether
    /// that happened within `limit`.
    package func settledWithOwnDevices(within limit: Duration) async -> Bool {
        await settle(.syncedFromOwnDevices, within: limit)
    }

    /// Waits until `device` reports holding this device's entries of `scope` through `sequence`,
    /// asking every device to sync meanwhile, and returns whether that happened within `limit`.
    package func handedOver(to device: DeviceID, through sequence: UInt64, in scope: LogScope, within limit: Duration) async -> Bool {
        catchUpSoon()
        return await settle(.held(by: device, author: me.peer.device, through: sequence, in: scope), within: limit)
    }

    func resumeSettled() {
        for (id, waiting) in settling where isReached(waiting.goal) {
            settling[id] = nil
            waiting.continuation.resume(returning: true)
        }
    }

    private func settle(_ goal: Settling.Goal, within limit: Duration) async -> Bool {
        if isReached(goal) { return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                settling[id] = Settling(goal: goal, continuation: continuation)
                Task { [weak self] in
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

    private func isReached(_ goal: Settling.Goal) -> Bool {
        switch goal {
        case .syncedFromOwnDevices:
            let scope = LogScope.own(me.peer.person)
            return sessions.values.contains { state in
                guard state.session.peer.person == me.peer.person, let known = state.known[scope] else { return false }
                let held = (try? database { db in try known.keys.map { ($0, try db.log(scope, $0).contiguous) } }) ?? []
                return held.allSatisfy { author, contiguous in contiguous >= known[author, default: 0] }
            }
        case .held(let device, let author, let sequence, let scope):
            let reports = (try? database { db in try db.reports(scope, author) }) ?? [:]
            return (reports[device]?.contiguous ?? 0) >= sequence
        }
    }
}
