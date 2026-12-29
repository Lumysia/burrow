import BurrowCore
import Foundation

final class MediaLine: Sendable {
    let channel: any LinkChannel
    private let outbox: AsyncStream<MediaFrame>.Continuation

    init(_ channel: any LinkChannel) {
        self.channel = channel
        let (frames, outbox) = AsyncStream<MediaFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.outbox = outbox
        Task {
            await channel.setPriority(.media)
            for await frame in frames {
                guard let bytes = try? Wire.encode(frame), (try? await channel.send(bytes)) != nil else { break }
            }
            await channel.close()
        }
    }

    func post(_ frame: MediaFrame) {
        outbox.yield(frame)
    }

    func finish(with frame: MediaFrame? = nil) {
        if let frame { outbox.yield(frame) }
        outbox.finish()
    }
}
