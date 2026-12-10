import CryptoKit
import Foundation

enum JSONText {
  static func encode(_ value: Any?) -> String? {
    let v: Any = value ?? NSNull()
    guard JSONSerialization.isValidJSONObject([v]),
          let data = try? JSONSerialization.data(
            withJSONObject: v, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func decode(_ text: String) -> Any {
    parse(text) ?? NSNull()
  }

  static func parse(_ text: String) -> Any? {
    try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
  }

  static func sha256(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}
