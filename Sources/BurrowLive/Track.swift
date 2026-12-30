import BurrowCore
import Foundation

enum Track: UInt8 {
    case voice = 1
    case sound
    case input
    case picture

    static let slotBytes = 3

    init?(of bytes: Data) {
        guard let track = bytes.first.flatMap(Track.init(rawValue:)), bytes.count >= Self.slotBytes else { return nil }
        self = track
    }

    static func slot(of bytes: Data) -> UInt16 {
        UInt16(bytes.number(at: 1, bytes: 2))
    }

    static func addressed(_ bytes: Data, to slot: UInt16) -> Data {
        guard self.slot(of: bytes) != slot else { return bytes }
        var bytes = bytes
        let start = bytes.startIndex
        bytes[start + 1] = UInt8(slot >> 8)
        bytes[start + 2] = UInt8(slot & 0xFF)
        return bytes
    }

    func header(slot: UInt16, room: Int) -> Data {
        var bytes = Data(capacity: room)
        bytes.append(rawValue)
        bytes.append(number: slot)
        return bytes
    }
}

extension Data {
    fileprivate mutating func append(number: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: number.bigEndian) { append(contentsOf: $0) }
    }

    fileprivate func number(at offset: Int, bytes: Int) -> UInt32 {
        dropFirst(offset).prefix(bytes).reduce(0) { $0 << 8 | UInt32($1) }
    }
}

extension VoiceFrame {
    static let headerBytes = 8
    static let payloadLimit = 400

    func datagram(from slot: UInt16) -> Data {
        var datagram = Track.voice.header(slot: slot, room: Self.headerBytes + bytes.count)
        datagram.append(number: number)
        datagram.append(loudness)
        return datagram + bytes
    }

    static func split(_ datagram: Data) -> (slot: UInt16, frame: VoiceFrame)? {
        guard Track(of: datagram) == .voice, (headerBytes...headerBytes + payloadLimit).contains(datagram.count) else { return nil }
        let loudness = UInt8(datagram.number(at: 7, bytes: 1))
        return (Track.slot(of: datagram), VoiceFrame(number: datagram.number(at: 3, bytes: 4), loudness: min(loudness, 127), bytes: Data(datagram.dropFirst(headerBytes))))
    }
}

extension GameSound {
    static let headerBytes = 11

    var datagram: Data {
        var datagram = Track.sound.header(slot: 0, room: Self.headerBytes + bytes.count)
        datagram.append(number: number)
        datagram.append(number: time)
        return datagram + bytes
    }

    init?(datagram: Data) {
        guard Track(of: datagram) == .sound, (Self.headerBytes...Self.headerBytes + Limits.soundBytes).contains(datagram.count) else { return nil }
        self.init(number: datagram.number(at: 3, bytes: 4), time: datagram.number(at: 7, bytes: 4), bytes: Data(datagram.dropFirst(Self.headerBytes)))
    }
}

struct PadStates: Equatable {
    static let headerBytes = 7
    static let count = 4

    let number: UInt32
    let newestFirst: [Data]

    init(number: UInt32, newestFirst: [Data]) {
        self.number = number
        self.newestFirst = newestFirst
    }

    func datagram(to slot: UInt16) -> Data {
        var datagram = Track.input.header(slot: slot, room: Self.headerBytes + Self.count * (1 + Limits.padStateBytes))
        datagram.append(number: number)
        for state in newestFirst {
            datagram.append(UInt8(state.count))
            datagram.append(state)
        }
        return datagram
    }

    init?(datagram: Data) {
        guard Track(of: datagram) == .input, datagram.count > Self.headerBytes else { return nil }
        var rest = datagram.dropFirst(Self.headerBytes)
        var states: [Data] = []
        while let length = rest.first.map(Int.init) {
            guard states.count < Self.count, length <= Limits.padStateBytes, rest.count > length else { return nil }
            states.append(Data(rest.dropFirst().prefix(length)))
            rest = rest.dropFirst(1 + length)
        }
        self.init(number: datagram.number(at: 3, bytes: 4), newestFirst: states)
    }
}

struct PictureFrame: Equatable {
    static let headerBytes = 12
    static let payloadLimit = FrameLimit.bytes - headerBytes

    let number: UInt32
    let picture: GamePicture

    init(number: UInt32, picture: GamePicture) {
        self.number = number
        self.picture = picture
    }

    var bytes: Data {
        var bytes = Track.picture.header(slot: 0, room: Self.headerBytes + picture.bytes.count)
        bytes.append(number: number)
        bytes.append(number: picture.time)
        bytes.append(picture.isWhole ? 1 : 0)
        return bytes + picture.bytes
    }

    init?(_ bytes: Data) {
        guard Track(of: bytes) == .picture, bytes.count > Self.headerBytes else { return nil }
        let picture = GamePicture(time: bytes.number(at: 7, bytes: 4), isWhole: bytes.number(at: 11, bytes: 1) == 1, bytes: Data(bytes.dropFirst(Self.headerBytes)))
        self.init(number: bytes.number(at: 3, bytes: 4), picture: picture)
    }
}
