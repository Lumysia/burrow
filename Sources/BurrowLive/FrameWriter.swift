import BurrowCore
import Foundation

final class FrameWriter: Sendable {
    typealias Item = (frame: LiveFrame, done: CheckedContinuation<Void, Never>?)

    let channel: any Channel
    private let queue: AsyncStream<Item>.Continuation

    init(_ channel: any Channel) {
        self.channel = channel
        let (items, queue) = AsyncStream<Item>.makeStream()
        self.queue = queue
        Task {
            for await item in items {
                if let bytes = try? Wire.encode(item.frame) { try? await channel.send(bytes) }
                item.done?.resume()
            }
        }
    }

    func write(_ frame: LiveFrame) async {
        await withCheckedContinuation { done in
            if case .terminated = queue.yield((frame, done)) { done.resume() }
        }
    }

    func post(_ frame: LiveFrame) {
        queue.yield((frame, nil))
    }

    func finish() async {
        queue.finish()
        await channel.close()
    }
}
