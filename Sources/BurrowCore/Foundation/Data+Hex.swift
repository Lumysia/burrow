import Foundation

extension Data {
    package var hex: String { map { String(format: "%02x", $0) }.joined() }
}
