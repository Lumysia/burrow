import Foundation

package final class VoiceInbox: Sendable {
    package let people = Newest<[VoicePerson]>([])
    package let packets: AsyncStream<VoicePacket>
    private let arrived: AsyncStream<VoicePacket>.Continuation

    package init() {
        (packets, arrived) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    package func deliver(_ packet: VoicePacket) {
        arrived.yield(packet)
    }

    package func finish() {
        people.finish(with: [])
        arrived.finish()
    }
}
