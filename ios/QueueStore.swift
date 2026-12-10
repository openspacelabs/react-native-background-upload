import Foundation

final class QueueStore {
  static let shared = QueueStore(
    root: FileIO.applicationSupport().appendingPathComponent("RNFileUploaderChunked", isDirectory: true))

  let root: URL
  private let queue = DispatchQueue(label: "ai.openspace.rnbgupload.store")

  static let entryName = "entry.json"
  static let manifestName = "manifest.json"
  private static let settingsName = "settings.json"
  private static let importedMarker = "v10-imported"
  private static let asidePrefix = ".forget-"

  init(root: URL) {
    self.root = root
    FileIO.makeLocalDirectory(root)
  }

  func dir(_ id: String) -> URL {
    root.appendingPathComponent(
      Data(id.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: ""),
      isDirectory: true)
  }

  func fileURL(_ id: String, _ relative: String) -> URL {
    dir(id).appendingPathComponent(relative)
  }

  func bodyURL(_ entry: QueueEntry) -> URL? {
    entry.bodyPath.map { fileURL(entry.id, $0) }
  }

  func save(_ entry: QueueEntry) throws {
    try queue.sync {
      let d = dir(entry.id)
      let url = d.appendingPathComponent(Self.entryName)
      try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
      let first = !FileIO.exists(url)
      try FileIO.writeAtomically(Self.encode(entry), to: url)
      if first { FileIO.syncDirectoryOrLog(root) }
    }
  }

  func load(_ id: String) -> QueueEntry? {
    queue.sync { Self.read(fileURL(id, Self.entryName)) }
  }

  func all() -> [QueueEntry] {
    queue.sync {
      subdirectories().compactMap { Self.read($0.appendingPathComponent(Self.entryName)) }
    }
  }

  func remove(_ id: String) {
    queue.sync {
      let d = dir(id)
      let tmp = FileIO.tmpURL(for: d.appendingPathComponent(Self.entryName))
      if (try? FileManager.default.removeItem(at: tmp)) != nil { FileIO.syncDirectoryOrLog(d) }
      _ = try? FileManager.default.removeItem(at: d)
    }
  }

  @discardableResult
  func promoteInterruptedSaves() -> [String] {
    queue.sync {
      var promoted: [String] = []
      for d in subdirectories() {
        let url = d.appendingPathComponent(Self.entryName)
        let tmp = FileIO.tmpURL(for: url)
        guard FileIO.exists(tmp) else { continue }
        if FileIO.exists(url) {
          if Self.read(url) != nil { _ = try? FileManager.default.removeItem(at: tmp) }
          continue
        }
        guard let e = Self.read(tmp), dir(e.id).lastPathComponent == d.lastPathComponent else {
          NSLog("[RNFileUploader] \(d.lastPathComponent)/\(tmp.lastPathComponent) is not an entry of this "
                + "directory; left as it is")
          continue
        }
        do {
          try FileIO.rename(tmp, onto: url)
        } catch {
          NSLog("[RNFileUploader] cannot recover entry \(e.id): \(error.localizedDescription)")
          continue
        }
        FileIO.syncDirectoryOrLog(d)
        FileIO.syncDirectoryOrLog(root)
        promoted.append(e.id)
        NSLog("[RNFileUploader] recovered entry \(e.id) from an entry save that did not finish")
      }
      return promoted
    }
  }

  @discardableResult
  func removeUnowned(_ id: String) -> Error? {
    guard !id.isEmpty else { return nil }
    return queue.sync {
      let d = dir(id)
      guard FileIO.exists(d), Self.isUnowned(d) else { return nil }
      do {
        try FileManager.default.removeItem(at: d)
        return nil
      } catch {
        return error
      }
    }
  }

  static let maxUnownedIds = 100

  func id(forDirectoryName name: String) -> String? {
    var b64 = name.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while b64.count % 4 != 0 { b64 += "=" }
    guard let data = Data(base64Encoded: b64), let id = String(data: data, encoding: .utf8),
          dir(id).lastPathComponent == name else { return nil }
    return id
  }

  private static func isUnowned(_ d: URL) -> Bool {
    !FileIO.exists(d.appendingPathComponent(entryName))
  }

  var beforeCountListing: ((URL) -> Void)?

  func countLeftovers(legacyIds: [String]) -> (Leftovers, warnings: [(message: String, error: Error?)]) {
    var found = Leftovers()
    found.v9.legacyRows = legacyIds.count
    var warnings: [(message: String, error: Error?)] = []
    var ids: [String] = []
    let fm = FileManager.default
    let dirs: [URL]
    do {
      dirs = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                        options: [.skipsHiddenFiles])
    } catch {
      warnings.append(("leftover count: could not list the queue directory", error))
      dirs = []
    }
    for d in dirs where (try? d.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && Self.isUnowned(d) {
      beforeCountListing?(d)
      let files: [URL]
      do {
        files = try fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
      } catch {
        if FileIO.exists(d) {
          warnings.append(("leftover count: could not list \(d.lastPathComponent)", error))
        }
        continue
      }
      guard !files.isEmpty else { continue }
      let size = files.reduce(0) { $0 + (Self.regularFileSize($1) ?? 0) }
      let names = Set(files.map(\.lastPathComponent))
      if names.contains(Self.manifestName) || names.contains(ChunkedManifestV9.blobName) {
        found.v9.unownedUploads += 1
        found.v9.unownedBytes += size
        if let id = id(forDirectoryName: d.lastPathComponent) {
          ids.append(id)
        } else {
          warnings.append(("leftover count: no id encodes to the directory \(d.lastPathComponent)", nil))
        }
      } else {
        found.orphans.dirs += 1
        found.orphans.bytes += size
        found.orphanDirs.append(d)
      }
    }
    for id in legacyIds where !Self.isUnowned(dir(id)) {
      found.v9.legacyBytes += [fileURL(id, Self.manifestName), fileURL(id, ChunkedManifestV9.blobName)]
        .compactMap(Self.regularFileSize).reduce(0, +)
    }
    found.v9.unownedIds = Array(ids.sorted().prefix(Self.maxUnownedIds))
    return (found, warnings)
  }

  static let orphanMinAgeMs: Double = 24 * 60 * 60 * 1000

  private static let copiedBody = try! NSRegularExpression(
    pattern: "^body-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(\\.tmp)?$")

  static func isCopiedBodyFile(_ name: String) -> Bool {
    let range = NSRange(name.startIndex..., in: name)
    return copiedBody.firstMatch(in: name, range: range) != nil
  }

  var beforeOrphanRemoval: ((URL) -> Void)?

  func removeOrphans(_ dirs: [URL], now: Double)
    -> (removedDirs: Int, removedBytes: Int64, warnings: [(message: String, error: Error?)]) {
    var removedDirs = 0
    var removedBytes: Int64 = 0
    var warnings: [(message: String, error: Error?)] = []
    for d in dirs {
      beforeOrphanRemoval?(d)
      let result = queue.sync { Self.removeOrphan(d, now: now) }
      removedBytes += result.bytes
      if result.gone { removedDirs += 1 }
      if let w = result.warning { warnings.append(w) }
    }
    return (removedDirs, removedBytes, warnings)
  }

  private static func removeOrphan(_ d: URL, now: Double)
    -> (bytes: Int64, gone: Bool, warning: (message: String, error: Error?)?) {
    let keep: (bytes: Int64, gone: Bool, warning: (message: String, error: Error?)?) = (0, false, nil)
    let fm = FileManager.default
    let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
    guard isUnowned(d),
          let dirDate = try? d.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
          let files = try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: keys),
          !files.isEmpty else { return keep }
    var newest = dirDate
    var sizes: [Int64] = []
    for f in files {
      guard isCopiedBodyFile(f.lastPathComponent),
            let v = try? f.resourceValues(forKeys: Set(keys)), v.isRegularFile == true,
            let date = v.contentModificationDate else { return keep }
      guard date.timeIntervalSince1970 > 0 else { return keep }
      newest = max(newest, date)
      sizes.append(Int64(v.fileSize ?? 0))
    }
    guard dirDate.timeIntervalSince1970 > 0,
          now - newest.timeIntervalSince1970 * 1000 > orphanMinAgeMs else { return keep }
    var freed: Int64 = 0
    for (f, size) in zip(files, sizes) {
      do {
        try fm.removeItem(at: f)
      } catch {
        return (freed, false, ("orphan cleanup: could not delete \(d.lastPathComponent)/\(f.lastPathComponent)", error))
      }
      freed += size
    }
    guard Foundation.rmdir(d.path) == 0 else {
      let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      return (freed, false, ("orphan cleanup: could not delete \(d.lastPathComponent)", error))
    }
    return (freed, true, nil)
  }

  private static func regularFileSize(_ url: URL) -> Int64? {
    guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
          values.isRegularFile == true else { return nil }
    return Int64(values.fileSize ?? 0)
  }

  func setAside(_ id: String) throws -> URL? {
    try queue.sync {
      let d = dir(id)
      guard FileIO.exists(d) else { return nil }
      let aside = root.appendingPathComponent(
        Self.asidePrefix + d.lastPathComponent + "-" + UUID().uuidString, isDirectory: true)
      try FileIO.rename(d, onto: aside)
      return aside
    }
  }

  func restore(_ aside: URL, _ id: String) throws {
    try queue.sync { try FileIO.rename(aside, onto: dir(id)) }
  }

  func discard(_ aside: URL) {
    queue.sync { _ = try? FileManager.default.removeItem(at: aside) }
  }

  func setAsideDirectories() -> [(aside: URL, id: String?)] {
    queue.sync {
      let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
      return items.filter { $0.lastPathComponent.hasPrefix(Self.asidePrefix) }
        .map { ($0, Self.read($0.appendingPathComponent(Self.entryName))?.id) }
    }
  }

  func sweep(_ entry: QueueEntry) {
    queue.sync {
      for file in files(in: dir(entry.id)) {
        let name = file.lastPathComponent
        let isBody = name.hasPrefix(BodyStaging.bodyPrefix) || name.hasPrefix(BodyStaging.blobPrefix)
          || name == ChunkedManifestV9.blobName
        let stalePart = name.hasPrefix("part-") && !name.contains(".\(entry.incarnation).")
        if (isBody && name != entry.bodyPath) || name.hasSuffix(".tmp") || stalePart {
          try? FileManager.default.removeItem(at: file)
        }
      }
    }
  }

  func adoptableBlob(_ id: String) -> String? {
    queue.sync {
      let d = dir(id)
      guard !FileIO.exists(d.appendingPathComponent(Self.entryName)) else { return nil }
      return files(in: d).map(\.lastPathComponent)
        .filter { $0 == ChunkedManifestV9.blobName || $0.hasPrefix(BodyStaging.blobPrefix) }
        .sorted().first
    }
  }

  func loadSettings() -> QueueSettings {
    queue.sync {
      guard let data = try? Data(contentsOf: root.appendingPathComponent(Self.settingsName)),
            let s = try? JSONDecoder().decode(QueueSettings.self, from: data) else { return QueueSettings() }
      return s
    }
  }

  func saveSettings(_ settings: QueueSettings) throws {
    try queue.sync {
      try FileIO.writeAtomically(
        try JSONEncoder().encode(settings), to: root.appendingPathComponent(Self.settingsName))
    }
  }

  func isImported() -> Bool {
    queue.sync { FileIO.exists(root.appendingPathComponent(Self.importedMarker)) }
  }

  func markImported() throws {
    try queue.sync {
      try FileIO.writeAtomically(Data(), to: root.appendingPathComponent(Self.importedMarker))
    }
  }

  func loadV9Manifest(_ id: String) -> ChunkedManifestV9? {
    queue.sync { Self.readManifest(fileURL(id, Self.manifestName)) }
  }

  func allV9Manifests() -> [String: ChunkedManifestV9] {
    queue.sync {
      var result: [String: ChunkedManifestV9] = [:]
      for d in subdirectories() {
        if let m = Self.readManifest(d.appendingPathComponent(Self.manifestName)) { result[m.id] = m }
      }
      return result
    }
  }

  func removeV9Manifest(_ id: String) {
    queue.sync { _ = try? FileManager.default.removeItem(at: fileURL(id, Self.manifestName)) }
  }

  func partFileURL(_ id: String, _ index: Int, incarnation: String, start: Int64, end: Int64) -> URL {
    dir(id).appendingPathComponent("part-\(index).\(incarnation).\(start)-\(end)")
  }

  func writePartFile(id: String, blob: String, index: Int, start: Int64, end: Int64,
                     incarnation: String) throws -> URL {
    try queue.sync {
      let dest = partFileURL(id, index, incarnation: incarnation, start: start, end: end)
      removePartFilesLocked(id, index, keeping: dest)
      if FileIO.size(dest) == end - start { return dest }
      let blobURL = fileURL(id, blob)
      let blobSize = FileIO.size(blobURL) ?? 0
      guard blobSize >= end else {
        throw FileIO.IOError(message: "source blob is \(blobSize) bytes; part \(index) needs [\(start), \(end))")
      }
      let tmp = dir(id).appendingPathComponent("part-\(index).tmp")
      try? FileManager.default.removeItem(at: tmp)
      FileManager.default.createFile(atPath: tmp.path, contents: nil)
      let reader = try FileHandle(forReadingFrom: blobURL)
      defer { try? reader.close() }
      let writer = try FileHandle(forWritingTo: tmp)
      defer { try? writer.close() }
      try reader.seek(toOffset: UInt64(start))
      var remaining = end - start
      while remaining > 0 {
        let chunk = Int(min(remaining, 1 << 20))
        let copied = try autoreleasepool { () throws -> Int in
          guard let data = try reader.read(upToCount: chunk), !data.isEmpty else {
            throw FileIO.IOError(message: "short read building part \(index)")
          }
          try writer.write(contentsOf: data)
          return data.count
        }
        remaining -= Int64(copied)
      }
      try FileIO.rename(tmp, onto: dest)
      return dest
    }
  }

  func removePartFile(_ id: String, _ index: Int) {
    queue.sync { removePartFilesLocked(id, index, keeping: nil) }
  }

  private func removePartFilesLocked(_ id: String, _ index: Int, keeping: URL?) {
    for file in files(in: dir(id))
    where file.lastPathComponent.hasPrefix("part-\(index).")
      && file.lastPathComponent != keeping?.lastPathComponent {
      try? FileManager.default.removeItem(at: file)
    }
  }

  private func subdirectories() -> [URL] {
    let items = (try? FileManager.default.contentsOfDirectory(
      at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
    return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
  }

  private func files(in dir: URL) -> [URL] {
    (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
  }

  static func encode(_ entry: QueueEntry) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(entry)
  }

  private static func read(_ url: URL) -> QueueEntry? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(QueueEntry.self, from: data)
  }

  private static func readManifest(_ url: URL) -> ChunkedManifestV9? {
    guard let data = try? Data(contentsOf: url),
          let m = try? JSONDecoder().decode(ChunkedManifestV9.self, from: data),
          !m.parts.isEmpty else { return nil }
    return m
  }
}
