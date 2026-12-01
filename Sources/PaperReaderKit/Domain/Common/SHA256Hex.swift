import CryptoKit
import Foundation

extension SHA256.Digest {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

extension SHA256 {
    static func hex(_ data: Data) -> String {
        hash(data: data).hexString
    }

    static func hex<S: StringProtocol>(_ text: S) -> String {
        hex(Data(text.utf8))
    }
}
