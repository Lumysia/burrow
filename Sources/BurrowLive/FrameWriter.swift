import BurrowCore
import Foundation
import Synchronization

final class FrameWriter: Sendable {
    private struct Item {
        let frame: LiveFrame
        var isLoose = false
        var done: CheckedContinuation<Void, Never>?
    }

    static let looseLimit = 64

    let channel: any Channel
    private let queue: AsyncStream<Item>.Continuation
    private let loose = Mutex(0)

    init(_ channel: any Channel) {
        self.channel = channel
        let (items, queue) = AsyncStream<Item>.makeStream()
        self.queue = queue
        Task {
            for await item in items {
                if item.isLoose { loose.withLock { $0 -= 1 } }
                if let bytes = try? Wire.encode(item.frame) { try? await channel.send(bytes) }
                item.done?.resume()
            }
        }
    }

    func write(_ frame: LiveFrame) async {
        await withCheckedContinuation { done in
            if case .terminated = queue.yield(Item(frame: frame, done: done)) { done.resume() }
        }
    }

    func post(_ frame: LiveFrame) {
        queue.yield(Item(frame: frame))
    }

    func offer(_ frame: LiveFrame) {
        let fits = loose.withLock { count in
            guard count < Self.looseLimit else { return false }
            count += 1
            return true
        }
        if fits { queue.yield(Item(frame: frame, isLoose: true)) }
    }

    func finish() async {
        queue.finish()
        await channel.close()
    }
}
