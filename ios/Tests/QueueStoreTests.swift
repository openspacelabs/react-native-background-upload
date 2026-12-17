import XCTest
@testable import RNBGUCore

final class QueueStoreTests: XCTestCase {
  private var root: URL!
  private var store: QueueStore!

  override func setUp() {
    root = makeTempDir()
    store = QueueStore(root: root)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: root)
  }

  private func entry(_ id: String, state: QueueEntry.State = .queued, body: String? = "body-a") -> QueueEntry {
    QueueEntry(
      id: id, key: "k", varsJSON: "null", url: "https://a.test", method: "POST",
      accept: [], retry: nil, bodyKind: .data, bodyPath: body, bodyContentType: "application/json",
      forceContentType: false, bodyFingerprint: "f", parts: [], incarnation: "inc-1", headers: [:],
      headerGeneration: 0, state: state, authParked: false, generation: 1, attempts: 0, bytesSent: 0,
      totalBytes: 0, expiresAt: 10, nextAttemptAt: nil, settledEventId: nil, lastRequestId: nil,
      lastUrl: nil, lastPartIndex: nil, legacy: false, createdAt: 1, updatedAt: 1)
  }

  func testSaveLoadRoundTrip() throws {
    let e = entry("a/b:c") // a hostile id
    try store.save(e)
    XCTAssertEqual(store.load("a/b:c"), e)
    XCTAssertEqual(store.all(), [e])
    XCTAssertFalse(store.dir("a/b:c").lastPathComponent.contains("/"))
  }

  func testTransientHitsRoundTripAndDecodeAsNilWhenAbsent() throws {
    var e = entry("hits")
    e.retry = RetryOverride(transient: [.init(status: 400, bodyIncludes: "Bad Request", maxRetries: 24)])
    e.transientHitsByRule = ["404": 2, "400|Bad Request": 1]
    try store.save(e)
    XCTAssertEqual(QueueStore(root: root).load("hits"), e)
    // An entry.json written by 11.1.0 has no transientHitsByRule key.
    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(e)) as? [String: Any])
    json["transientHitsByRule"] = nil
    var retry = try XCTUnwrap(json["retry"] as? [String: Any])
    retry["transient"] = nil
    json["retry"] = retry
    let older = try JSONDecoder().decode(QueueEntry.self, from: JSONSerialization.data(withJSONObject: json))
    XCTAssertNil(older.transientHitsByRule)
    XCTAssertNil(older.retry?.transient, "an 11.1.0 retry override has no transient key")
    XCTAssertEqual(RetryPolicy.resolve([nil, older.retry]).transient, [], "and resolves to no rules")
  }

  func testAPositionalTransientHitsArrayFromAPreReleaseBuildLoadsAsNoHits() throws {
    try store.save(entry("old"))
    let url = store.fileURL("old", QueueStore.entryName)
    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    json["transientHits"] = [40, 2]
    try JSONSerialization.data(withJSONObject: json).write(to: url)
    let loaded = try XCTUnwrap(QueueStore(root: root).load("old"), "the entry still loads")
    XCTAssertNil(loaded.transientHitsByRule)
    XCTAssertEqual(loaded.state, .queued)
  }

  func testPartCountsRoundTripAndAPartWithoutTheKeyDecodes() throws {
    var e = entry("parts")
    e.bodyKind = .parts
    e.parts = [
      .init(url: "https://s3.test/1", headers: [:], start: 0, end: 10, accepted: false, rejections: 3,
            transientHitsByRule: ["400": 3]),
      .init(url: "https://s3.test/2", headers: [:], start: 10, end: 20, accepted: true, rejections: 0),
    ]
    try store.save(e)
    XCTAssertEqual(QueueStore(root: root).load("parts")?.parts.map(\.transientHitsByRule), [["400": 3], nil])
    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(e)) as? [String: Any])
    var parts = try XCTUnwrap(json["parts"] as? [[String: Any]])
    parts[0]["transientHitsByRule"] = nil
    json["parts"] = parts
    let older = try JSONDecoder().decode(QueueEntry.self, from: JSONSerialization.data(withJSONObject: json))
    XCTAssertEqual(older.parts.map(\.transientHitsByRule), [nil, nil])
  }

  func testAnOlderSettingsFileDecodesWithNoTransientRules() throws {
    // settings.json as 11.0.2 wrote it: the retry override has no transient key.
    let text = #"{"wifiOnly":true,"paused":false,"pausedKeys":[],"headerGeneration":2,"retry":{"baseMs":5,"exempt":[404]}}"#
    try text.data(using: .utf8)!.write(to: root.appendingPathComponent("settings.json"))
    let s = QueueStore(root: root).loadSettings()
    XCTAssertEqual(s.wifiOnly, true)
    XCTAssertEqual(s.retry?.baseMs, 5)
    XCTAssertNil(s.retry?.transient)
    XCTAssertEqual(RetryPolicy.resolve([s.retry]).transient, [])
    XCTAssertNil(s.retry?.transientContentTypes)
    XCTAssertEqual(RetryPolicy.resolve([s.retry]).transientContentTypes, [], "nor content types")
  }

  func testAllSkipsCorruptEntryAndTmp() throws {
    try store.save(entry("good"))
    writeFile(store.fileURL("corrupt", QueueStore.entryName), "{ not json")
    writeFile(store.fileURL("tmponly", QueueStore.entryName + ".tmp"), "{}")
    XCTAssertEqual(store.all().map(\.id), ["good"])
    XCTAssertNil(store.load("corrupt"))
    XCTAssertNil(store.load("tmponly"), "a .tmp with no entry.json reads as absent")
  }

  // Crash mid-write: a half-written tmp next to a valid entry.
  func testCrashMidWriteKeepsTheLastGoodEntry() throws {
    let good = entry("x")
    try store.save(good)
    let tmp = store.fileURL("x", QueueStore.entryName + ".tmp")
    writeFile(tmp, #"{"id":"x","key":"#) // truncated JSON
    XCTAssertEqual(store.load("x"), good, "load never reads the tmp")
    var next = good
    next.state = .running
    try store.save(next)
    XCTAssertEqual(store.load("x"), next)
    XCTAssertFalse(FileIO.exists(tmp), "the next save replaces the tmp")
  }

  func testRemoveDeletesTheDirectory() throws {
    try store.save(entry("r"))
    writeFile(store.fileURL("r", "body-a"), "b")
    store.remove("r")
    XCTAssertFalse(FileIO.exists(store.dir("r")))
    XCTAssertNil(store.load("r"))
  }

  func testSweepDeletesUnreferencedFiles() throws {
    let e = entry("s", body: "body-new")
    try store.save(e)
    for name in ["body-new", "body-old", "blob-old", "entry.json.tmp", "part-0.inc-1.0-5", "part-0.inc-0.0-5"] {
      writeFile(store.fileURL("s", name), "x")
    }
    store.sweep(e)
    let left = Set(try FileManager.default.contentsOfDirectory(atPath: store.dir("s").path))
    XCTAssertEqual(left, ["entry.json", "body-new", "part-0.inc-1.0-5"])
  }

  func testAdoptableBlobOnlyWithoutEntry() throws {
    writeFile(store.fileURL("c", "blob-123"), "bytes")
    XCTAssertEqual(store.adoptableBlob("c"), "blob-123")
    try store.save(entry("c"))
    XCTAssertNil(store.adoptableBlob("c"))
  }

  func testSettingsRoundTripAndDefault() throws {
    XCTAssertEqual(store.loadSettings(), QueueSettings())
    var s = QueueSettings()
    s.wifiOnly = true
    s.headerGeneration = 4
    s.retry = RetryOverride(baseMs: 5, transient: [.init(status: 404, maxRetries: 48)], transientContentTypes: ["text/html"])
    try store.saveSettings(s)
    XCTAssertEqual(QueueStore(root: root).loadSettings(), s)
  }

  func testImportMarker() throws {
    XCTAssertFalse(store.isImported())
    try store.markImported()
    XCTAssertTrue(store.isImported())
  }

  func testWritePartFileTmpRenameAndReuse() throws {
    writeFile(store.fileURL("p", "blob"), bytes: 100)
    let url = try store.writePartFile(id: "p", blob: "blob", index: 1, start: 10, end: 30, incarnation: "i1")
    XCTAssertEqual(FileIO.size(url), 20)
    let bytes = try Data(contentsOf: url)
    XCTAssertEqual(bytes.first, UInt8(10 % 251))
    // Reuse by identity: the same call returns the same file untouched.
    let mtime = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    let again = try store.writePartFile(id: "p", blob: "blob", index: 1, start: 10, end: 30, incarnation: "i1")
    XCTAssertEqual(again, url)
    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, mtime)
    // Another incarnation sweeps the stale file of the same index.
    let other = try store.writePartFile(id: "p", blob: "blob", index: 1, start: 10, end: 30, incarnation: "i2")
    XCTAssertFalse(FileIO.exists(url))
    XCTAssertTrue(FileIO.exists(other))
    store.removePartFile("p", 1)
    XCTAssertFalse(FileIO.exists(other))
  }

  func testWritePartFileShortBlobThrows() {
    writeFile(store.fileURL("p", "blob"), bytes: 10)
    XCTAssertThrowsError(try store.writePartFile(id: "p", blob: "blob", index: 0, start: 0, end: 20, incarnation: "i"))
  }

  func testDormantManifestReadAndRemove() throws {
    let manifest = ChunkedManifestV9(
      id: "v9", parts: [.init(url: "https://s3.test/1", start: 0, end: 5, accepted: true)],
      incarnation: "old")
    writeFile(store.fileURL("v9", QueueStore.manifestName),
              String(data: try JSONEncoder().encode(manifest), encoding: .utf8)!)
    XCTAssertEqual(store.loadV9Manifest("v9"), manifest)
    XCTAssertEqual(store.allV9Manifests()["v9"], manifest)
    try store.save(entry("v9"))
    XCTAssertEqual(store.loadV9Manifest("v9"), manifest, "read with or without an entry.json")
    store.removeV9Manifest("v9")
    XCTAssertNil(store.loadV9Manifest("v9"))
  }

  func testV9ManifestFileDecodes() {
    // The exact shape a v9 build wrote (stalled, rejections, accepted flags).
    let json = """
    {"id":"cap","parts":[{"url":"https://s3.test/1","headers":{"Content-Range":"0-4/10"},"start":0,"end":5,\
    "accepted":true,"rejections":2},{"url":"https://s3.test/2","headers":{},"start":5,"end":10,"accepted":false}],\
    "accept":[{"status":409,"bodyIncludes":"already completed"}],"expiresAt":123,"wifiOnly":false,\
    "createdAt":1,"stalled":true,"incarnation":"inc"}
    """
    writeFile(store.fileURL("cap", QueueStore.manifestName), json)
    let m = store.loadV9Manifest("cap")
    XCTAssertEqual(m?.acceptedBytes, 5)
    XCTAssertEqual(m?.totalBytes, 10)
    XCTAssertEqual(m?.incarnation, "inc")
  }

  func testEntrySavedWithQueueAllPartsStillLoads() throws {
    // 10.1.0 saved ios.queueAllParts with the entry. The field is gone.
    var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: QueueStore.encode(entry("old"))) as? [String: Any])
    json["queueAllParts"] = true
    let back = try JSONDecoder().decode(QueueEntry.self, from: JSONSerialization.data(withJSONObject: json))
    XCTAssertEqual(back.id, "old")
  }
}
