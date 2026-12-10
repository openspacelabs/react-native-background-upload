import Foundation

enum UploadOutcome {

  struct AcceptRule: Codable, Equatable {
    let status: Int
    var bodyIncludes: String?
  }

  struct TransientRule: Codable, Equatable {
    let status: Int
    var bodyIncludes: String?
    var maxRetries: Int?

    var identity: String { bodyIncludes.map { "\(status)|\($0)" } ?? "\(status)" }
  }

  static func matchesTransient(_ code: Int, body: String?, rules: [TransientRule]) -> TransientRule? {
    rules.first { rule in
      rule.status == code
        && (rule.bodyIncludes == nil || body?.contains(rule.bodyIncludes!) == true)
    }
  }

  static func parseTransientRules(_ raw: Any?) -> [TransientRule]? {
    guard let rules = raw as? [[String: Any]] else { return nil }
    return rules.compactMap { rule in
      guard let status = (rule["status"] as? NSNumber)?.intValue else { return nil }
      return TransientRule(status: status, bodyIncludes: rule["bodyIncludes"] as? String,
                           maxRetries: (rule["maxRetries"] as? NSNumber)?.intValue)
    }
  }

  static func isAccepted(_ code: Int, body: String?, accept: [AcceptRule]) -> Bool {
    if (200..<300).contains(code) { return true }
    return accept.contains { rule in
      rule.status == code
        && (rule.bodyIncludes == nil || body?.contains(rule.bodyIncludes!) == true)
    }
  }

  static func parseAcceptRules(_ raw: Any?) -> [AcceptRule] {
    guard let rules = raw as? [[String: Any]] else { return [] }
    return rules.compactMap { rule in
      guard let status = (rule["status"] as? NSNumber)?.intValue else { return nil }
      return AcceptRule(status: status, bodyIncludes: rule["bodyIncludes"] as? String)
    }
  }
}
