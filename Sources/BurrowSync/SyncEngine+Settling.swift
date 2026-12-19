import BurrowCore
import Foundation

struct Settling {
    let continuation: CheckedContinuation<Bool, Never>
}

extension SyncEngine {
    /// Waits until this device holds every entry of its person's own scope that one of the
    /// person's other devices says it holds, on a live sync session with it, and returns whether
    /// that happened within `limit`.
    package func settledWithOwnDevices(within limit: Duration) async -> Bool {
        if isSettledWithOwnDevices() { return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                settling[id] = Settling(continuation: continuation)
                Task { [weak self] in
                    try? await Task.sleep(for: limit)
                    await self?.stopWaiting(id)
                }
            }
        } onCancel: {
            Task { await self.stopWaiting(id) }
        }
    }

    func resumeSettled() {
        guard !settling.isEmpty, isSettledWithOwnDevices() else { return }
        for waiting in settling.values { waiting.continuation.resume(returning: true) }
        settling = [:]
    }

    private func stopWaiting(_ id: UUID) {
        settling.removeValue(forKey: id)?.continuation.resume(returning: false)
    }

    private func isSettledWithOwnDevices() -> Bool {
        let scope = LogScope.own(me.peer.person)
        return sessions.values.contains { state in
            guard state.session.peer.person == me.peer.person, let known = state.known[scope] else { return false }
            let held = (try? database { db in try known.keys.map { ($0, try db.log(scope, $0).contiguous) } }) ?? []
            return held.allSatisfy { author, contiguous in contiguous >= known[author, default: 0] }
        }
    }
}
