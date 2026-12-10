import Foundation

struct V9Leftovers: Equatable {
  var legacyRows = 0
  var legacyBytes: Int64 = 0
  var unownedUploads = 0
  var unownedBytes: Int64 = 0
  var unownedIds: [String] = []

  var dictionary: [String: Any] {
    ["legacyRows": legacyRows, "legacyBytes": legacyBytes,
     "unownedUploads": unownedUploads, "unownedBytes": unownedBytes, "unownedIds": unownedIds]
  }
}

struct Orphans: Equatable {
  var dirs = 0
  var bytes: Int64 = 0
  var removedDirs = 0
  var removedBytes: Int64 = 0

  var dictionary: [String: Any] {
    ["dirs": dirs, "bytes": bytes, "removedDirs": removedDirs, "removedBytes": removedBytes]
  }

  func afterCleanup(removedDirs: Int, removedBytes: Int64) -> Orphans {
    Orphans(dirs: max(0, dirs - removedDirs), bytes: max(0, bytes - removedBytes),
            removedDirs: removedDirs, removedBytes: removedBytes)
  }
}

struct Leftovers: Equatable {
  var v9 = V9Leftovers()
  var orphans = Orphans()
  var orphanDirs: [URL] = []
}

final class DiagnosticLog {
  static let maxRecords = 50
  static let bootMessage = "boot sweep"

  private let queue = DispatchQueue(label: "ai.openspace.rnbgupload.diagnostics", qos: .utility)
  private let lock = NSLock()
  private var records: [[String: Any]] = []
  private let clock: () -> Double

  init(clock: @escaping () -> Double) {
    self.clock = clock
  }

  func warn(_ message: String, error: Error? = nil, data: [String: Any]? = nil, at: Double? = nil) {
    let described = error.map(Self.describe)
    NSLog("[RNFileUploader] \(message)\(described.map { ": \($0)" } ?? "")")
    add("warn", message, error: described, data: data, at: at)
  }

  static func describe(_ error: Error) -> String {
    let ns = error as NSError
    return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
  }

  func info(_ message: String, data: [String: Any]? = nil, at: Double? = nil) {
    add("info", message, error: nil, data: data, at: at)
  }

  func perform(_ work: @escaping () -> Void) {
    queue.async(execute: work)
  }

  func take(_ completion: @escaping ([[String: Any]]) -> Void) {
    queue.async {
      self.lock.lock()
      let out = self.records
      self.records = []
      self.lock.unlock()
      completion(out)
    }
  }

  private func add(_ level: String, _ message: String, error: String?, data: [String: Any]?, at: Double?) {
    var record: [String: Any] = ["at": at ?? clock(), "level": level, "message": message]
    if let error { record["error"] = error }
    if let data { record["data"] = data }
    lock.lock()
    records.append(record)
    if records.count > Self.maxRecords { records.removeFirst(records.count - Self.maxRecords) }
    lock.unlock()
  }
}
