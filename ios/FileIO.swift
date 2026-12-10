import Foundation

enum FileIO {
  struct IOError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  static func tmpURL(for url: URL) -> URL {
    url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".tmp")
  }

  static func writeAtomically(_ data: Data, to url: URL) throws {
    defer { syncDirectoryOrLog(url.deletingLastPathComponent()) }
    let tmp = tmpURL(for: url)
    do {
      try writeSynced(data, to: tmp)
      try rename(tmp, onto: url)
    } catch {
      try? FileManager.default.removeItem(at: tmp)
      throw error
    }
  }

  static func writeSynced(_ data: Data, to url: URL) throws {
    try? FileManager.default.removeItem(at: url)
    let handle = try create(url)
    defer { try? handle.close() }
    try handle.write(contentsOf: data)
    try handle.synchronize()
  }

  static func create(_ url: URL) throws -> FileHandle {
    let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard fd >= 0 else { throw posixError(errno, "cannot create \(url.lastPathComponent)") }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  static func rename(_ from: URL, onto to: URL) throws {
    guard Foundation.rename(from.path, to.path) == 0 else {
      throw posixError(errno, "rename \(from.lastPathComponent) -> \(to.lastPathComponent) failed")
    }
  }

  static func posixError(_ code: Int32, _ step: String) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
      NSLocalizedDescriptionKey: "\(step): errno \(code) (\(String(cString: strerror(code))))",
    ])
  }

  static func cause(_ error: Error, description: Bool = true) -> String {
    let ns = error as NSError
    var fields = ["\(ns.domain) \(ns.code)"]
    if ns.domain != NSPOSIXErrorDomain, let posix = underlyingPOSIXCode(ns) { fields.append("POSIX \(posix)") }
    if description { fields.append(ns.localizedDescription) }
    return " (cause: \(fields.joined(separator: "; ")))"
  }

  private static func underlyingPOSIXCode(_ error: NSError) -> Int? {
    var next = error.userInfo[NSUnderlyingErrorKey] as? NSError
    for _ in 0..<8 {
      guard let e = next else { return nil }
      if e.domain == NSPOSIXErrorDomain { return e.code }
      next = e.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return nil
  }

  static func size(_ url: URL) -> Int64? {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
  }

  static func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
  }

  static var syncDirectory: (URL) throws -> Void = fsyncDirectory

  static func fsyncDirectory(_ url: URL) throws {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else {
      throw IOError(message: "cannot open \(url.lastPathComponent) to sync it: errno \(errno)")
    }
    defer { close(fd) }
    guard fsync(fd) == 0 else {
      throw IOError(message: "fsync \(url.lastPathComponent) failed: errno \(errno)")
    }
  }

  static func syncDirectoryOrLog(_ url: URL) {
    do {
      try syncDirectory(url)
    } catch {
      NSLog("[RNFileUploader] cannot sync \(url.lastPathComponent): \(error.localizedDescription)")
    }
  }

  static func makeLocalDirectory(_ url: URL) {
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    var dir = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? dir.setResourceValues(values)
  }

  static func applicationSupport() -> URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
  }
}
