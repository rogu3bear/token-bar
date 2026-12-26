import Foundation
import CryptoKit

/// Ledger, quota, and checkpoint identity share one lowercase SHA-256 hex face.
/// A different encoding would make two copies of the same event look distinct.
enum EventIdentity {
    static let hexLength = 64
    private static let digits = Array("0123456789abcdef".utf8)

    static func hash(_ data: Data) -> String {
        var hex = [UInt8]()
        hex.reserveCapacity(hexLength)
        for byte in SHA256.hash(data: data) {
            hex.append(digits[Int(byte >> 4)])
            hex.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: hex, as: UTF8.self)
    }
    static func hash(_ text: String) -> String { hash(Data(text.utf8)) }
}
