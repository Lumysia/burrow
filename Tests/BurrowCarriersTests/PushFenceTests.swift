import Testing
@testable import BurrowCarriers

struct PushFenceTests {
    static func ipv6(_ words: [UInt16]) -> [UInt8] {
        words.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }

    static func translated(_ ipv4: [UInt8]) -> [UInt8] {
        ipv6([0x64, 0xFF9B, 0, 0, 0, 0]) + ipv4
    }

    @Test(arguments: [
        [0, 0, 0, 0], [10, 1, 2, 3], [100, 64, 0, 1], [100, 127, 255, 255], [127, 0, 0, 1], [169, 254, 169, 254], [172, 31, 0, 1], [192, 0, 0, 170],
        [192, 168, 1, 1], [198, 18, 0, 1], [198, 19, 255, 255], [203, 0, 113, 9], [224, 0, 0, 251], [255, 255, 255, 255],
        translated([192, 168, 1, 1]), ipv6([0, 0, 0, 0, 0, 0xFFFF]) + [10, 0, 0, 1],
        ipv6([0, 0, 0, 0, 0, 0, 0, 1]), ipv6([0x64, 0xFF9B, 1, 0, 0, 0, 0xC0A8, 1]), ipv6([0x100, 0, 0, 0, 0, 0, 0, 1]), ipv6([0x2001, 0, 0, 0, 0, 0, 0, 1]),
        ipv6([0x2001, 2, 0, 0, 0, 0, 0, 1]), ipv6([0x2001, 0xDB8, 0, 0, 0, 0, 0, 1]), ipv6([0x2002, 0xC0A8, 0x101, 0, 0, 0, 0, 1]), ipv6([0x3FFF, 0, 0, 0, 0, 0, 0, 1]),
        ipv6([0xFC00, 0, 0, 0, 0, 0, 0, 1]), ipv6([0xFE80, 0, 0, 0, 0, 0, 0, 1]), ipv6([0xFF02, 0, 0, 0, 0, 0, 0, 1]), [],
    ] as [[UInt8]])
    func anAddressInsideOrReservedIsRefused(_ address: [UInt8]) {
        #expect(!PushFence.isPublic(address))
    }

    @Test(arguments: [
        [1, 1, 1, 1], [100, 128, 0, 1], [172, 32, 0, 1], [198, 20, 0, 1], [223, 255, 255, 255],
        translated([1, 1, 1, 1]), ipv6([0, 0, 0, 0, 0, 0xFFFF]) + [8, 8, 8, 8],
        ipv6([0x2001, 0x200, 0, 0, 0, 0, 0, 1]), ipv6([0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111]), ipv6([0x3FFE, 0, 0, 0, 0, 0, 0, 1]),
    ] as [[UInt8]])
    func aPublicAddressIsAdmitted(_ address: [UInt8]) {
        #expect(PushFence.isPublic(address))
    }
}
