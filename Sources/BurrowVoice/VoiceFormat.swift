public enum VoiceFormat {
    public static let sampleRate = 48_000
    public static let frameSamples = 960

    static let frameSeconds = Double(frameSamples) / Double(sampleRate)
    static let bitrate: Int32 = 32_000
    static let complexity: Int32 = 5
    static let expectedLoss: Int32 = 5
    static let packetBytes = 400
    static let audible: UInt8 = 77
}
