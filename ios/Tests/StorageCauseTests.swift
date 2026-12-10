import XCTest
@testable import RNBGUCore

final class StorageCauseTests: XCTestCase {
  private var h: Harness!

  override func setUp() {
    h = Harness()
    h.boot()
  }

  override func tearDown() {
    setReadOnly(h.store.root, false)
    setReadOnly(h.journal.root, false)
    try? FileManager.default.removeItem(at: h.root)
  }

  private var settingsFile: URL { h.store.root.appendingPathComponent("settings.json") }

  private func rejection(_ call: (@escaping () -> Void, @escaping (String, String) -> Void) -> Void) -> EnqueueError? {
    var rejected: EnqueueError?
    call({}, { rejected = EnqueueError(code: $0, message: $1) })
    h.drain()
    return rejected
  }

  func testSetWifiOnlyWithTheSameValueWritesOnce() throws {
    h.setWifiOnly(true)
    XCTAssertTrue(FileIO.exists(settingsFile))
    try FileManager.default.removeItem(at: settingsFile)
    h.setWifiOnly(true)
    XCTAssertFalse(FileIO.exists(settingsFile), "the same value writes nothing")
    XCTAssertTrue(h.coordinator.settings.wifiOnly)
  }

  func testSetWifiOnlyWithAChangedValueStillWrites() {
    h.setWifiOnly(true)
    h.setWifiOnly(false)
    XCTAssertFalse(h.store.loadSettings().wifiOnly)
    h.setWifiOnly(true)
    XCTAssertTrue(h.store.loadSettings().wifiOnly)
  }

  func testSetWifiOnlyWithTheSameValueResolvesWhenTheSettingsCannotBeSaved() {
    h.setWifiOnly(true)
    setReadOnly(h.store.root, true)
    XCTAssertNil(rejection { self.h.coordinator.setWifiOnly(true, resolve: $0, reject: $1) })
  }

  func testConfigureWithTheSameOptionsWritesOnce() throws {
    let options: [String: Any] = ["retry": ["backoff": ["baseMs": 500]]]
    h.coordinator.configure(options)
    h.drain()
    XCTAssertTrue(FileIO.exists(settingsFile))
    try FileManager.default.removeItem(at: settingsFile)
    h.coordinator.configure(options)
    h.drain()
    XCTAssertFalse(FileIO.exists(settingsFile), "the same options write nothing")
    XCTAssertEqual(h.coordinator.settings.retry?.baseMs, 500)
  }

  func testFailedWriteDeletesThePartlyWrittenTmpFile() throws {
    let target = h.root.appendingPathComponent("f.json")
    let handler = signal(SIGXFSZ, SIG_IGN)
    var saved = rlimit()
    getrlimit(RLIMIT_FSIZE, &saved)
    var small = saved
    small.rlim_cur = 16
    setrlimit(RLIMIT_FSIZE, &small)
    var thrown: Error?
    do { try FileIO.writeAtomically(Data(count: 4096), to: target) } catch { thrown = error }
    setrlimit(RLIMIT_FSIZE, &saved)
    signal(SIGXFSZ, handler)
    XCTAssertNotNil(thrown, "the write fails")
    XCTAssertFalse(FileIO.exists(FileIO.tmpURL(for: target)), "the tmp file is deleted")
    XCTAssertFalse(FileIO.exists(target))
  }

  func testCancelWhoseJournalWriteFailsRejectsWithTheCause() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    setReadOnly(h.journal.root, true)
    let r = try XCTUnwrap(h.cancel("a"))
    XCTAssertEqual(r.code, "E_STORAGE")
    XCTAssertTrue(r.message.hasPrefix("cancel: cannot journal the outcome of 'a'; nothing changed (cause: "), r.message)
    XCTAssertTrue(r.message.contains("NSPOSIXErrorDomain 13"), r.message)
  }

  func testFailedEntrySaveKeepsTheDescriptionAndAddsTheCode() throws {
    setReadOnly(h.store.root, true)
    guard case .failure(let r) = h.enqueue(h.dataRaw(id: "a")) else { return XCTFail("enqueue resolved") }
    XCTAssertEqual(r.code, "E_STORAGE")
    XCTAssertTrue(r.message.hasPrefix("enqueue: cannot create the entry directory: "), r.message)
    XCTAssertTrue(r.message.hasSuffix("(cause: NSCocoaErrorDomain 513; POSIX 13)"), r.message)
  }

  func testFormBodyThatCannotBeCreatedRejectsWithTheCause() throws {
    let dir = h.store.dir("f")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    setReadOnly(dir, true)
    defer { setReadOnly(dir, false) }
    guard case .failure(let r) = h.enqueue(h.raw(id: "f", descriptor: [
      "url": "https://a.test", "form": [["name": "a", "contentType": "text/plain", "string": "s"]]])) else { return XCTFail("enqueue resolved") }
    XCTAssertEqual(r.code, "E_STORAGE")
    XCTAssertTrue(r.message.hasPrefix("enqueue: cannot create the form body (cause: NSPOSIXErrorDomain 13; "),
                  r.message)
  }

  func testCauseNamesTheDomainCodeUnderlyingPOSIXCodeAndDescription() {
    let full = NSError(domain: NSCocoaErrorDomain, code: 640, userInfo: [
      NSLocalizedDescriptionKey: "no space",
      NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: 28),
    ])
    XCTAssertEqual(FileIO.cause(full), " (cause: NSCocoaErrorDomain 640; POSIX 28; no space)")
    XCTAssertEqual(FileIO.cause(full, description: false), " (cause: NSCocoaErrorDomain 640; POSIX 28)")
    XCTAssertEqual(FileIO.cause(FileIO.posixError(28, "cannot create x")),
                   " (cause: NSPOSIXErrorDomain 28; cannot create x: errno 28 (No space left on device))")
  }
}
