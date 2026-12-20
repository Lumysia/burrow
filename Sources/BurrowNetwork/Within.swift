import Foundation

package func within<Value: Sendable>(_ limit: Duration, _ body: @escaping @Sendable () async throws -> Value) async throws -> Value? {
    let (outcomes, deliver) = AsyncStream<Result<Value, any Error>?>.makeStream()
    let work = Task {
        do {
            deliver.yield(.success(try await body()))
        } catch {
            deliver.yield(.failure(error))
        }
    }
    let clock = Task {
        try? await Task.sleep(for: limit)
        deliver.yield(nil)
    }
    defer {
        work.cancel()
        clock.cancel()
        deliver.finish()
    }
    for await outcome in outcomes { return try outcome?.get() }
    throw CancellationError()
}
