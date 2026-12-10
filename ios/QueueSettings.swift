import Foundation

struct RetryPolicy: Equatable {
  var baseMs: Double
  var maxMs: Double
  var jitter: Double
  var exempt: [Int]
  var transient: [UploadOutcome.TransientRule] = []

  static let defaults = RetryPolicy(baseMs: 1_000, maxMs: 7_200_000, jitter: 0.2, exempt: [404], transient: [])

  static func resolve(_ overrides: [RetryOverride?]) -> RetryPolicy {
    var p = defaults
    for o in overrides.compactMap({ $0 }) {
      if let v = o.baseMs { p.baseMs = v }
      if let v = o.maxMs { p.maxMs = v }
      if let v = o.jitter { p.jitter = v }
      if let v = o.exempt { p.exempt = v }
      if let v = o.transient { p.transient = v }
    }
    return p
  }
}

struct RetryOverride: Codable, Equatable {
  var baseMs: Double?
  var maxMs: Double?
  var jitter: Double?
  var exempt: [Int]?
  var transient: [UploadOutcome.TransientRule]?

  static func parse(_ raw: Any?) -> RetryOverride? {
    guard let r = raw as? [String: Any] else { return nil }
    let backoff = r["backoff"] as? [String: Any]
    let terminal = r["terminalHttp"] as? [String: Any]
    let o = RetryOverride(
      baseMs: (backoff?["baseMs"] as? NSNumber)?.doubleValue,
      maxMs: (backoff?["maxMs"] as? NSNumber)?.doubleValue,
      jitter: (backoff?["jitter"] as? NSNumber)?.doubleValue,
      exempt: (terminal?["exempt"] as? [NSNumber])?.map(\.intValue),
      transient: UploadOutcome.parseTransientRules(r["transient"]))
    return o == RetryOverride() ? nil : o
  }
}

struct QueueSettings: Codable, Equatable {
  var wifiOnly = false
  var paused = false
  var pausedKeys: Set<String> = []
  var headerGeneration = 0
  var retry: RetryOverride?

  init() {}

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    wifiOnly = try c.decodeIfPresent(Bool.self, forKey: .wifiOnly) ?? false
    paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
    pausedKeys = try c.decodeIfPresent(Set<String>.self, forKey: .pausedKeys) ?? []
    headerGeneration = try c.decodeIfPresent(Int.self, forKey: .headerGeneration) ?? 0
    retry = try c.decodeIfPresent(RetryOverride.self, forKey: .retry)
  }

  func isPaused(_ key: String) -> Bool { paused || pausedKeys.contains(key) }

  func wifiOnly(_ entryWifiOnly: Bool?) -> Bool { entryWifiOnly ?? wifiOnly }

  mutating func apply(configure options: [String: Any]) {
    retry = RetryOverride.parse(options["retry"])
  }
}
