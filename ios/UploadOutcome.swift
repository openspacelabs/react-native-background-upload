import Foundation

// The pure classification of upload outcomes. It mirrors the Android
// UploadOutcome. This is the highest-consequence logic in the uploader,
// because it decides between success and failure. Thus it lives in a small
// unit with no session state, where it is easy to examine.
enum UploadOutcome {

  /// A non-2xx response to treat as success. `bodyIncludes` narrows the rule
  /// by a response-body substring. This is necessary when one status has
  /// several meanings, and only the message shows the difference (our
  /// backend's 409). It is Codable: it is persisted in the chunked manifest
  /// and in the TaskMap metadata.
  struct AcceptRule: Codable, Equatable {
    let status: Int
    var bodyIncludes: String?
  }

  /// A 4xx to retry instead of settling. `bodyIncludes` narrows the rule by
  /// a response-body substring. `maxRetries` caps the retries the rule causes
  /// for one entry: 3 retries three matching responses, the fourth settles.
  /// Codable: persisted in the entry's retry override and in the settings.
  struct TransientRule: Codable, Equatable {
    let status: Int
    var bodyIncludes: String?
    var maxRetries: Int?

    /// The key of this rule's count. Format, the same on Android: the status
    /// in decimal; with bodyIncludes, then "|" and the bodyIncludes text
    /// unchanged. So `{404}` is "404" and `{400, "Bad Request"}` is
    /// "400|Bad Request". A status holds only digits, so the first "|" ends
    /// it, and two rules share a key only when status and bodyIncludes are
    /// both equal. No escaping is needed. maxRetries is not part of it: a
    /// changed cap applies to the count so far. The list position is not part
    /// of it: a reordered list keeps each count. The shared vector
    /// test-vectors/transient-rule-identity.json pins the format on both
    /// platforms. Computed, so Codable does not persist it.
    var identity: String { bodyIncludes.map { "\(status)|\($0)" } ?? "\(status)" }
  }

  /// The first rule that matches, or nil.
  static func matchesTransient(_ code: Int, body: String?, rules: [TransientRule]) -> TransientRule? {
    rules.first { rule in
      rule.status == code
        && (rule.bodyIncludes == nil || body?.contains(rule.bodyIncludes!) == true)
    }
  }

  /// Whether a 2xx response is a type `retry.transientContentTypes` names, as
  /// a firewall's block page is. Each type matches as a substring of the
  /// Content-Type, ignoring case, so `text/html` matches
  /// `text/html; charset=utf-8`. Header names keep the server's casing.
  static func hasTransientContentType(_ code: Int, headers: [String: String], types: [String]) -> Bool {
    guard (200..<300).contains(code), !types.isEmpty,
          let contentType = headers.first(where: { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame })?.value
    else { return false }
    return types.contains { contentType.range(of: $0, options: .caseInsensitive) != nil }
  }

  /// A malformed rule is dropped, not guessed at. JS validates the shape.
  static func parseTransientRules(_ raw: Any?) -> [TransientRule]? {
    guard let rules = raw as? [[String: Any]] else { return nil }
    return rules.compactMap { rule in
      guard let status = (rule["status"] as? NSNumber)?.intValue else { return nil }
      return TransientRule(status: status, bodyIncludes: rule["bodyIncludes"] as? String,
                           maxRetries: (rule["maxRetries"] as? NSNumber)?.intValue)
    }
  }

  // Tells whether an HTTP response counts as a successful completion. A 2xx
  // always counts, plus any matching per-request accept rule. Anything else,
  // 4xx and 5xx included, is an http error, not a completion.
  static func isAccepted(_ code: Int, body: String?, accept: [AcceptRule]) -> Bool {
    if (200..<300).contains(code) { return true }
    return accept.contains { rule in
      rule.status == code
        && (rule.bodyIncludes == nil || body?.contains(rule.bodyIncludes!) == true)
    }
  }

  // The bridge delivers `accept` as an array of dictionaries. A malformed
  // rule is dropped, not guessed at. JS validates the shape before it
  // crosses.
  static func parseAcceptRules(_ raw: Any?) -> [AcceptRule] {
    guard let rules = raw as? [[String: Any]] else { return [] }
    return rules.compactMap { rule in
      guard let status = (rule["status"] as? NSNumber)?.intValue else { return nil }
      return AcceptRule(status: status, bodyIncludes: rule["bodyIncludes"] as? String)
    }
  }
}
