import Foundation

enum LegacyImport {
  static let key = "legacy"
  static let fingerprint = "legacy"

  static func plan(events: [JournaledEventV9], manifests: [String: ChunkedManifestV9]) -> [QueueEntry] {
    var latest: [String: JournaledEventV9] = [:]
    for e in events where latest[e.id].map({ $0.timestamp <= e.timestamp }) ?? true {
      latest[e.id] = e
    }
    return latest.values.sorted { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) }.compactMap { e in
      guard let state = state(e.type) else { return nil }
      let manifest = manifests[e.id]
      return QueueEntry(
        id: e.id, key: key, varsJSON: "null", url: nil, method: "POST",
        accept: [], retry: nil, bodyKind: .none,
        bodyPath: manifest == nil ? nil : ChunkedManifestV9.blobName,
        bodyContentType: nil, forceContentType: false, bodyFingerprint: fingerprint, parts: [],
        incarnation: manifest?.incarnation ?? UUID().uuidString, headers: [:], headerGeneration: 0,
        state: state, authParked: false, generation: 1, attempts: 0,
        bytesSent: 0, totalBytes: 0,
        expiresAt: QueueEntry.noDeadline, nextAttemptAt: nil, settledEventId: nil,
        lastRequestId: nil, lastUrl: nil, lastPartIndex: e.partIndex, legacy: true,
        createdAt: e.timestamp, updatedAt: e.timestamp)
    }
  }

  static func state(_ v9Type: String) -> QueueEntry.State? {
    switch v9Type {
    case "completed": return .completed
    case "error": return .error
    case "cancelled": return .cancelled
    default: return nil
    }
  }
}
