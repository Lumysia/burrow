import BurrowCore
import Foundation
import Synchronization

package struct SharedRelays: Sendable {
    private let hosts: Set<String>

    package init(_ relays: [URL] = []) {
        hosts = Set(relays.compactMap(Self.host))
    }

    func carry(_ paths: [NetworkPath]) -> Bool? {
        guard let route = paths.first(where: \.isSelected)?.route else { return nil }
        guard case .relay(let address) = route else { return false }
        return URL(string: address).flatMap(Self.host).map(hosts.contains) ?? false
    }

    private static func host(_ url: URL) -> String? {
        url.host()?.lowercased().trimmingCharacters(in: ["."])
    }
}

final class MediaLine: Sendable {
    let channel: any LinkChannel
    let isOnSharedRelay = Newest(false)
    private let waiting = Mutex<[MediaFrame]>([])
    private let wake: AsyncStream<Void>.Continuation

    init(_ channel: any LinkChannel, relays: SharedRelays = SharedRelays()) {
        self.channel = channel
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        Task {
            channel.setPriority(.media)
            writing: for await _ in wakes {
                while let frame = next() {
                    guard let bytes = try? Wire.encode(frame), (try? await channel.send(bytes)) != nil else { break writing }
                }
            }
            await channel.close()
        }
        Task { [isOnSharedRelay] in
            for await paths in channel.paths {
                if let isShared = relays.carry(paths) { isOnSharedRelay.show(isShared) }
            }
            isOnSharedRelay.finish(with: isOnSharedRelay.value)
        }
    }

    func post(_ frame: MediaFrame) {
        waiting.withLock { waiting in
            waiting.removeAll { $0.subject == frame.subject }
            waiting.append(frame)
        }
        wake.yield()
    }

    func finish(with frame: MediaFrame? = nil) {
        if let frame {
            waiting.withLock { $0 = [frame] }
            wake.yield()
        }
        wake.finish()
    }

    func hear(datagrams: @escaping @Sendable (Data) -> Void, pictures: @escaping @Sendable (Data) -> Void) -> [Task<Void, Never>] {
        let channel = channel
        return [
            Task { for await datagram in channel.datagrams { datagrams(datagram) } },
            Task { for await picture in channel.frames { pictures(picture) } },
        ]
    }

    private func next() -> MediaFrame? {
        waiting.withLock { $0.isEmpty ? nil : $0.removeFirst() }
    }
}

extension MediaFrame {
    fileprivate enum Subject: Hashable {
        case hello, muted, people, refused
        case offered(UInt16), ended(UInt16), watch(UInt16), refresh(UInt16), pad(UInt16)
    }

    fileprivate var subject: Subject {
        switch self {
        case .hello: .hello
        case .muted: .muted
        case .people: .people
        case .refused: .refused
        case .share(let slot, .offered): .offered(slot)
        case .share(let slot, .ended): .ended(slot)
        case .share(let slot, .watch): .watch(slot)
        case .share(let slot, .refresh): .refresh(slot)
        case .share(let slot, .pad): .pad(slot)
        }
    }
}
