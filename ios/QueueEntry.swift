import Foundation

struct QueueEntry: Codable, Equatable {
  enum State: String, Codable {
    case queued, running, awaitingAuth = "awaiting-auth", paused, completed, error, cancelled
  }

  enum BodyKind: String, Codable { case none, data, form, file, parts }

  struct Part: Codable, Equatable {
    let url: String
    var headers: [String: String]
    let start: Int64
    let end: Int64
    var accepted: Bool
    var rejections: Int
    var transientHitsByRule: [String: Int]? = nil

    var size: Int64 { end - start }
  }

  let id: String
  var key: String
  var varsJSON: String
  var url: String?
  var method: String
  var accept: [UploadOutcome.AcceptRule]
  var retry: RetryOverride?
  var wifiOnly: Bool?
  var bodyKind: BodyKind
  var bodyPath: String?
  var bodyContentType: String?
  var forceContentType: Bool
  var bodyFingerprint: String
  var parts: [Part]
  var incarnation: String
  var headers: [String: String]
  var headerGeneration: Int
  var state: State
  var authParked: Bool
  var generation: Int
  var attempts: Int
  var transientHitsByRule: [String: Int]? = nil
  var bytesSent: Int64
  var totalBytes: Int64
  var expiresAt: Double
  var nextAttemptAt: Double?
  var settledEventId: String?
  var lastRequestId: String?
  var lastUrl: String?
  var lastPartIndex: Int?
  var legacy: Bool
  let createdAt: Double
  var updatedAt: Double
  var tasksCarryIncarnation: Bool? = nil
}

extension QueueEntry {
  var isLive: Bool {
    switch state {
    case .queued, .running, .awaitingAuth, .paused: return true
    case .completed, .error, .cancelled: return false
    }
  }

  var isSettled: Bool { !isLive }

  static let noDeadline: Double = 8_640_000_000_000_000

  func ownsSimpleTask(incarnation task: String?) -> Bool {
    guard let task else { return tasksCarryIncarnation != true }
    return task == incarnation
  }
  var isChunked: Bool { bodyKind == .parts }

  var acceptedBytes: Int64 { parts.filter(\.accepted).reduce(0) { $0 + $1.size } }

  func transientHits(part: Int?) -> [String: Int] {
    guard let part else { return transientHitsByRule ?? [:] }
    return parts.indices.contains(part) ? parts[part].transientHitsByRule ?? [:] : [:]
  }

  mutating func recordTransientHit(_ rule: UploadOutcome.TransientRule, part: Int?) {
    guard let part else {
      transientHitsByRule = (transientHitsByRule ?? [:]).merging([rule.identity: 1], uniquingKeysWith: +)
      return
    }
    guard parts.indices.contains(part) else { return }
    parts[part].transientHitsByRule =
      (parts[part].transientHitsByRule ?? [:]).merging([rule.identity: 1], uniquingKeysWith: +)
  }
  var allAccepted: Bool { !parts.isEmpty && parts.allSatisfy(\.accepted) }
  func pendingIndexes() -> [Int] { parts.indices.filter { !parts[$0].accepted } }

  var targetURL: String { lastUrl ?? url ?? parts.first?.url ?? "" }

  func withPartAccepted(_ index: Int) -> QueueEntry {
    var next = self
    next.parts[index].accepted = true
    next.parts[index].rejections = 0
    next.bytesSent = next.acceptedBytes
    return next
  }

  static func tilesExactly(_ parts: [Part], size: Int64) -> Bool {
    guard !parts.isEmpty else { return false }
    var cursor: Int64 = 0
    for part in parts.sorted(by: { $0.start < $1.start }) {
      guard part.start == cursor, part.end > part.start else { return false }
      cursor = part.end
    }
    return cursor == size
  }

  static func sameParts(_ a: [Part], _ b: [Part]) -> Bool {
    a.count == b.count && a.indices.allSatisfy {
      a[$0].url == b[$0].url && a[$0].start == b[$0].start && a[$0].end == b[$0].end
    }
  }

  static func created(from p: ParsedEnqueue, staged: StagedBody, headerGeneration: Int,
                      paused: Bool, now: Double, createdAt: Double? = nil) -> QueueEntry {
    var e = QueueEntry(
      id: p.id, key: p.key, varsJSON: p.varsJSON, url: p.url, method: p.method, accept: p.accept, retry: p.retry,
      wifiOnly: p.wifiOnly, bodyKind: staged.kind, bodyPath: staged.relativePath,
      bodyContentType: staged.contentType, forceContentType: staged.forceContentType,
      bodyFingerprint: p.fingerprint, parts: p.parts, incarnation: UUID().uuidString,
      headers: p.headers, headerGeneration: headerGeneration,
      state: paused ? .paused : .queued, authParked: false, generation: 1, attempts: 0,
      bytesSent: 0, totalBytes: staged.totalBytes, expiresAt: noDeadline,
      nextAttemptAt: nil, settledEventId: nil, lastRequestId: nil, lastUrl: nil,
      lastPartIndex: nil, legacy: false, createdAt: createdAt ?? now, updatedAt: now)
    e.tasksCarryIncarnation = true
    return e
  }

  func resumed(with p: ParsedEnqueue, resetBudget: Bool, now: Double) -> QueueEntry {
    var next = self
    next.key = p.key
    next.varsJSON = p.varsJSON
    next.headers = p.headers
    next.expiresAt = Self.noDeadline
    next.accept = p.accept
    next.retry = p.retry
    next.wifiOnly = p.wifiOnly
    if isChunked, p.parts.count == parts.count {
      next.parts = p.parts.enumerated().map { i, part in
        var merged = part
        merged.accepted = parts[i].accepted
        merged.rejections = resetBudget ? 0 : parts[i].rejections
        merged.transientHitsByRule = resetBudget ? nil : parts[i].transientHitsByRule
        return merged
      }
    }
    if resetBudget {
      next.attempts = 0
      next.transientHitsByRule = nil
    }
    next.updatedAt = now
    return next
  }

  func replaced(with p: ParsedEnqueue, staged: StagedBody, now: Double) -> QueueEntry {
    var next = QueueEntry.created(from: p, staged: staged, headerGeneration: headerGeneration,
                                  paused: false, now: now, createdAt: createdAt)
    next.generation = generation + 1
    return next
  }

  func row(vars: Any) -> [String: Any] {
    var r: [String: Any] = [
      "id": id,
      "key": key,
      "vars": vars,
      "state": state.rawValue,
      "bytesSent": state == .completed ? totalBytes : bytesSent,
      "totalBytes": totalBytes,
      "attempts": attempts,
      "updatedAt": updatedAt,
    ]
    if let nextAttemptAt { r["nextAttemptAt"] = nextAttemptAt }
    return r
  }
}

enum HeaderMerge {
  static func merge(_ base: [String: String], _ over: [String: String]) -> [String: String] {
    let overridden = Set(over.keys.map { $0.lowercased() })
    var result = base.filter { !overridden.contains($0.key.lowercased()) }
    for (k, v) in over { result[k] = v }
    return result
  }

  static func replaceExisting(_ base: [String: String], _ patch: [String: String]) -> [String: String] {
    let carried = Set(base.keys.map { $0.lowercased() })
    return merge(base, patch.filter { carried.contains($0.key.lowercased()) })
  }

  static func value(_ name: String, in headers: [String: String]) -> String? {
    let lower = name.lowercased()
    return headers.first { $0.key.lowercased() == lower }?.value
  }
}
