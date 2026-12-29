package struct RingTime: Sendable {
    package static let real = RingTime(now: { .now }, sleep: { try? await Task.sleep(until: $0) })

    let now: @Sendable () -> ContinuousClock.Instant
    let sleep: @Sendable (ContinuousClock.Instant) async -> Void
}
