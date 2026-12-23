import BurrowCore
import Foundation
import Synchronization

final class SeatLine: Sendable {
    private enum Item {
        case frame(Data)
        case roster([RoomSeat])

        var bytes: Int {
            if case .frame(let bytes) = self { LiveSession.cost(bytes) } else { 0 }
        }
    }

    private struct State {
        var items: [Item] = []
        var bytes = 0
        var sending = false
        var ended = false
        var waiters: [CheckedContinuation<Bool, Never>] = []
    }

    static let waitingBytes = 1 << 20
    static let farewell: Duration = .seconds(5)

    let slot: UInt16
    let session: LiveSession
    private let state = Mutex(State())

    init(slot: UInt16, session: LiveSession) {
        self.slot = slot
        self.session = session
    }

    func put(_ frame: Data) {
        add(.frame(frame))
    }

    func show(_ seats: [RoomSeat]) {
        add(.roster(seats))
    }

    func settled() async {
        await wait { $0.bytes <= Self.waitingBytes }
    }

    func finish(with frame: RoomFrame) async {
        if let bytes = try? Wire.encode(frame) { put(bytes) }
        let deadline = Task { [session] in
            try await Task.sleep(for: Self.farewell)
            await session.abandon()
        }
        await wait { !$0.sending }
        deadline.cancel()
        end()
        await session.close()
    }

    private func add(_ item: Item) {
        let starts = state.withLock { state in
            guard !state.ended else { return false }
            if case .roster = item, case .roster = state.items.last { state.items.removeLast() }
            state.items.append(item)
            state.bytes += item.bytes
            defer { state.sending = true }
            return !state.sending
        }
        if starts { Task { await send() } }
    }

    private func send() async {
        while let item = next() {
            let frame: Data? = switch item {
            case .frame(let bytes): bytes
            case .roster(let seats): try? Wire.encode(RoomFrame.roster(you: slot, seats: seats))
            }
            guard let frame else { continue }
            do { try await session.send(frame) } catch { return end() }
        }
    }

    private func next() -> Item? {
        let (item, waiters) = state.withLock { state -> (Item?, [CheckedContinuation<Bool, Never>]) in
            let item = state.items.isEmpty ? nil : state.items.removeFirst()
            state.bytes -= item?.bytes ?? 0
            state.sending = item != nil
            defer { state.waiters = [] }
            return (item, state.waiters)
        }
        for waiter in waiters { waiter.resume(returning: false) }
        return item
    }

    private func end() {
        let waiters = state.withLock { state in
            state.ended = true
            state.sending = false
            state.items = []
            state.bytes = 0
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: true) }
    }

    private func wait(until isReady: @Sendable (borrowing State) -> Bool) async {
        while true {
            let done = await withCheckedContinuation { waiter in
                let isDone = state.withLock { state in
                    if state.ended || isReady(state) { return true }
                    state.waiters.append(waiter)
                    return false
                }
                if isDone { waiter.resume(returning: true) }
            }
            if done { return }
        }
    }
}
