import BurrowCore
import Foundation
import Testing

func first<Element: Sendable>(_ stream: AsyncStream<Element>, where wanted: @escaping @Sendable (Element) -> Bool = { _ in true }, within limit: Duration = .seconds(20)) async -> Element? {
    await withTaskGroup(of: Element?.self) { group in
        group.addTask {
            for await element in stream where wanted(element) { return element }
            return nil
        }
        group.addTask {
            try? await Task.sleep(for: limit)
            return nil
        }
        defer { group.cancelAll() }
        return await group.next() ?? nil
    }
}

func firstMessage(_ channel: any Channel, within limit: Duration = .seconds(20)) async throws -> Data? {
    try await withThrowingTaskGroup(of: Data?.self) { group in
        group.addTask {
            for try await message in channel.messages { return message }
            return nil
        }
        group.addTask {
            try? await Task.sleep(for: limit)
            return nil
        }
        defer { group.cancelAll() }
        return try await group.next() ?? nil
    }
}

func firstChannel(_ links: AsyncStream<any Link>) async -> (any LinkChannel)? {
    guard let link = await first(links) else { return nil }
    return await first(link.incoming)
}

func expectFinished(_ channel: any Channel, within limit: Duration = .seconds(40)) async {
    let finished = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            do {
                for try await _ in channel.messages {}
            } catch {}
            return true
        }
        group.addTask {
            try? await Task.sleep(for: limit)
            return false
        }
        defer { group.cancelAll() }
        return await group.next() ?? false
    }
    #expect(finished)
}
