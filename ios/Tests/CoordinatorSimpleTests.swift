import XCTest
@testable import RNBGUCore

/// State transitions of simple (one-body) entries, over the fake transport.
final class CoordinatorSimpleTests: XCTestCase {
  private var h: Harness!

  override func setUp() {
    h = Harness()
    h.boot()
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: h.root)
  }

  private func onlyTask(file: StaticString = #filePath, line: UInt = #line) -> FakeTask {
    XCTAssertEqual(h.transport.live.count, 1, file: file, line: line)
    return h.transport.live.last!
  }

  // MARK: - Create and complete

  func testEnqueueWritesAheadThenIssues() throws {
    XCTAssertEqual(try h.enqueue(h.dataRaw(id: "a", headers: ["Authorization": "t1"])).get(), "a")
    XCTAssertEqual(h.sink.stateNames, ["queued", "running"])
    let task = onlyTask()
    XCTAssertEqual(task.request.httpMethod, "POST")
    XCTAssertEqual(task.header("Authorization"), "t1")
    XCTAssertEqual(task.header("Content-Type"), "application/json")
    XCTAssertNotNil(task.header("X-Request-Id"))
    XCTAssertEqual(try String(contentsOf: task.file!), #"{"x":1}"#)
    let stored = try XCTUnwrap(h.store.load("a"))
    XCTAssertEqual(stored.state, .running)
    XCTAssertEqual(stored.attempts, 1)
    XCTAssertEqual(stored.lastRequestId, task.header("X-Request-Id"))
    XCTAssertEqual(h.map.meta(forKey: task.key)?.purpose, .attempt)
  }

  func testExistingContentTypeInAnyCaseIsKept() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", headers: ["content-type": "application/vnd.x+json"])).get()
    XCTAssertEqual(onlyTask().header("Content-Type"), "application/vnd.x+json")
  }

  func testCompletedJournalsThenEmitsAndAckForgets() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 201, body: #"{"ok":true}"#, headers: ["X-A": "1"])
    XCTAssertEqual(h.sink.stateNames.last, "completed")
    XCTAssertEqual(h.sink.attempts.last?["outcome"] as? String, "completed")
    let settled = try XCTUnwrap(h.sink.settled.last)
    XCTAssertEqual(settled["kind"] as? String, "completed")
    XCTAssertEqual(settled["deliveries"] as? Int, 1)
    XCTAssertEqual(settled["url"] as? String, "https://api.test/x")
    XCTAssertEqual(settled["method"] as? String, "POST")
    XCTAssertEqual(settled["attempts"] as? Int, 1)
    let response = try XCTUnwrap(settled["response"] as? [String: Any])
    XCTAssertEqual(response["status"] as? Int, 201)
    XCTAssertEqual(response["body"] as? String, #"{"ok":true}"#)
    let eventId = try XCTUnwrap(settled["eventId"] as? String)
    XCTAssertNotNil(h.journal.load(eventId), "journaled")
    XCTAssertEqual(h.row("a")?["state"] as? String, "completed", "row stays until the ack")

    h.ack([eventId, "unknown"])
    XCTAssertNil(h.row("a"))
    XCTAssertFalse(FileIO.exists(h.store.dir("a")), "row and bytes go after the ack")
    h.ack([eventId]) // idempotent
  }

  func testUnacknowledgedCountsDeliveries() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask())
    XCTAssertEqual(h.unacknowledged().first?["deliveries"] as? Int, 2)
    XCTAssertEqual(h.unacknowledged().first?["deliveries"] as? Int, 3)
  }

  func testSettleWithNoListenerIsJournaledAtZeroAndTheFirstDrainReturnsOne() throws {
    h.sink.listening = false // headless: no JS listener yet
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask())
    XCTAssertTrue(h.sink.settled.isEmpty, "not emitted live")
    let eventId = try XCTUnwrap(h.journal.unacknowledged().first?.eventId)
    XCTAssertEqual(h.journal.load(eventId)?.deliveries, 0)
    // Rule 7 with no listener: nothing emitted, nothing counted.
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertTrue(h.sink.settled.isEmpty)
    XCTAssertEqual(h.journal.load(eventId)?.deliveries, 0)
    XCTAssertEqual(h.unacknowledged().first?["deliveries"] as? Int, 1, "the first delivery")
    // The drain marks the listener: the next settle goes out live at 1.
    _ = try h.enqueue(h.dataRaw(id: "b")).get()
    h.complete(onlyTask())
    XCTAssertEqual(h.sink.settled.last?["id"] as? String, "b")
    XCTAssertEqual(h.sink.settled.last?["deliveries"] as? Int, 1)
  }

  func testFailedJournalWriteWithNoListenerKeepsZeroForTheDrain() throws {
    h.sink.listening = false
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    setReadOnly(h.journal.root, true)
    defer { setReadOnly(h.journal.root, false) }
    h.complete(onlyTask())
    XCTAssertTrue(h.sink.settled.isEmpty)
    XCTAssertEqual(h.coordinator.pendingJournal.values.first?.deliveries, 0)
    XCTAssertEqual(h.unacknowledged().first?["deliveries"] as? Int, 1)
  }

  // MARK: - Same-id rules

  func testRule7CompletedUnackedReemitsWithoutRunning() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask())
    let first = h.sink.settled.count
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertEqual(h.sink.settled.count, first + 1)
    XCTAssertEqual(h.sink.settled.last?["deliveries"] as? Int, 2)
    XCTAssertEqual(h.sink.settled.last?["eventId"] as? String, h.sink.settled[first - 1]["eventId"] as? String)
    XCTAssertTrue(h.transport.live.isEmpty, "no second run")
  }

  func testRule3SameBodyWhileRunningReplacesHeadersAndVars() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", headers: ["Authorization": "old"])).get()
    var raw = h.dataRaw(id: "a", headers: ["Authorization": "new"])
    raw["varsJson"] = #"{"n":2}"#
    _ = try h.enqueue(raw).get()
    XCTAssertEqual(h.transport.created.count, 1, "the in-flight task keeps its request")
    XCTAssertEqual(h.entry("a")?.headers["Authorization"], "new")
    XCTAssertEqual((h.row("a")?["vars"] as? [String: Int])?["n"], 2)
    XCTAssertEqual(h.entry("a")?.attempts, 1, "a live resume keeps the attempt ordinal")
  }

  func testADifferentUrlOrMethodIsADifferentBody() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    guard case .failure(let e) = h.enqueue(h.dataRaw(id: "a", url: "https://api.test/other")) else {
      return XCTFail("a new url on a running entry")
    }
    XCTAssertEqual(e.code, "E_RUNNING")
    h.complete(onlyTask(), status: 503) // now waiting, not running
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["method": "PUT"])).get()
    let entry = try XCTUnwrap(h.entry("a"))
    XCTAssertEqual(entry.generation, 2, "replaced, not resumed")
    XCTAssertEqual(entry.method, "PUT")
    XCTAssertEqual(onlyTask().request.httpMethod, "PUT")
  }

  func testSameBodyOnAWaitingRetryRetriesNowWithTheSameAttempt() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", headers: ["Authorization": "old"])).get()
    h.complete(onlyTask(), status: 503)
    let waiting = onlyTask()
    XCTAssertNotNil(waiting.beginAt)
    _ = try h.enqueue(h.dataRaw(id: "a", headers: ["Authorization": "new"])).get()
    XCTAssertTrue(waiting.cancelled)
    let now = onlyTask()
    XCTAssertNil(now.beginAt, "no wait")
    XCTAssertEqual(now.header("X-Request-Id"), waiting.header("X-Request-Id"), "the waiting attempt never ran")
    XCTAssertEqual(now.header("Authorization"), "new")
    XCTAssertEqual(h.entry("a")?.attempts, 2)
    XCTAssertEqual(h.entry("a")?.state, .running)
    XCTAssertNil(h.entry("a")?.nextAttemptAt)
    h.deliverCancel(waiting)
    XCTAssertEqual(h.entry("a")?.state, .running, "the replaced task's cancel does nothing")
  }

  func testRule5DifferentBodyWhileRunningRejects() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    guard case .failure(let e) = h.enqueue(h.dataRaw(id: "a", data: ["x": 2])) else { return XCTFail() }
    XCTAssertEqual(e.code, "E_RUNNING")
    XCTAssertEqual(h.entry("a")?.bodyFingerprint, h.store.load("a")?.bodyFingerprint, "entry untouched")
  }

  func testRule4DifferentBodyWhileWaitingReplacesAndSupersedes() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 503)
    let delayed = onlyTask()
    XCTAssertNotNil(delayed.beginAt)
    let oldBody = try XCTUnwrap(h.entry("a")?.bodyPath)
    _ = try h.enqueue(h.dataRaw(id: "a", data: ["x": 2])).get()
    XCTAssertTrue(delayed.cancelled)
    XCTAssertEqual(h.map.meta(forKey: delayed.key)?.purpose, .superseded)
    let e = try XCTUnwrap(h.entry("a"))
    XCTAssertEqual(e.generation, 2)
    XCTAssertEqual(e.attempts, 1)
    XCTAssertFalse(FileIO.exists(h.store.fileURL("a", oldBody)), "the old body is deleted after the save")
    let fresh = onlyTask()
    XCTAssertEqual(try String(contentsOf: fresh.file!), #"{"x":2}"#)
    // The superseded task's cancel callback produces nothing.
    let attempts = h.sink.attempts.count
    h.deliverCancel(delayed)
    XCTAssertEqual(h.sink.attempts.count, attempts)
    XCTAssertEqual(h.entry("a")?.state, .running)
  }

  func testRule6CancelledUnackedReopensUnderAFreshGeneration() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.cancel("a")
    let cancelled = try XCTUnwrap(h.sink.settled.last)
    XCTAssertEqual(cancelled["cancelReason"] as? String, "user")
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertEqual(h.entry("a")?.generation, 2)
    XCTAssertEqual(h.entry("a")?.state, .running)
    h.ack([cancelled["eventId"] as! String])
    XCTAssertNotNil(h.row("a"), "the old generation's ack does not forget the reopened entry")
  }

  func testErrorEntryReopensOnSameBody() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 400, body: "bad")
    XCTAssertEqual(h.entry("a")?.state, .error)
    let error = try XCTUnwrap(h.sink.settled.last?["error"] as? [String: Any])
    XCTAssertEqual(error["errorKind"] as? String, "http")
    XCTAssertEqual((error["response"] as? [String: Any])?["status"] as? Int, 400)
    h.ack([h.sink.settled.last!["eventId"] as! String])
    XCTAssertEqual(h.row("a")?["state"] as? String, "error", "an acked error keeps the row")
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertEqual(h.entry("a")?.state, .running)
    XCTAssertEqual(h.entry("a")?.generation, 2)
  }

  func testMissingFileRejectsFileMissingAndParseErrorRejectsInvalid() {
    guard case .failure(let missing) = h.enqueue(h.raw(id: "f", descriptor: [
      "url": "https://a.test", "file": "/does/not/exist"])) else { return XCTFail() }
    XCTAssertEqual(missing.code, "E_FILE_MISSING")
    XCTAssertNil(h.row("f"))
    guard case .failure(let bad) = h.enqueue(["id": "b", "key": "k", "descriptor": ["url": "https://a.test"]])
    else { return XCTFail() }
    XCTAssertEqual(bad.code, "E_INVALID", "no varsJson")
  }

  // MARK: - Cancel

  func testFailedEntrySaveDeletesTheStagedCopyAndKeepsTheSource() throws {
    let src = h.root.appendingPathComponent("photo.jpg")
    writeFile(src, bytes: 20)
    // A non-empty directory where entry.json goes: the save fails.
    let blocker = h.store.fileURL("f", QueueStore.entryName)
    writeFile(blocker.appendingPathComponent("x"), "x")
    guard case .failure(let rejected) = h.enqueue(h.raw(id: "f", descriptor: [
      "url": "https://a.test", "file": src.path])) else { return XCTFail("enqueue resolved") }
    XCTAssertEqual(rejected.code, "E_STORAGE")
    XCTAssertTrue(rejected.message.hasPrefix("enqueue: cannot save 'f': "), rejected.message)
    XCTAssertEqual(FileIO.size(src), 20, "the caller keeps its file")
    let bodies = try FileManager.default.contentsOfDirectory(atPath: h.store.dir("f").path)
      .filter { $0.hasPrefix(BodyStaging.bodyPrefix) }
    XCTAssertEqual(bodies, [], "the staged copy is deleted")
    XCTAssertNil(h.row("f"))
  }

  func testCancelLiveThenSettled() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    let task = onlyTask()
    h.cancel("a")
    XCTAssertTrue(task.cancelled)
    XCTAssertEqual(h.sink.stateNames.last, "cancelled")
    XCTAssertEqual(h.sink.settled.last?["kind"] as? String, "cancelled")
    let attempts = h.sink.attempts.count
    h.deliverCancel(task)
    XCTAssertEqual(h.sink.attempts.count, attempts, "the library's own cancel is not an attempt")
    XCTAssertEqual(h.sink.settled.count, 1, "one outcome")
    h.ack([h.sink.settled.last!["eventId"] as! String])
    XCTAssertNil(h.row("a"))
  }

  func testCancelSettledForgetsNowWithItsEvents() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 400)
    h.cancel("a")
    XCTAssertNil(h.row("a"))
    XCTAssertFalse(FileIO.exists(h.store.dir("a")))
    XCTAssertTrue(h.journal.unacknowledged().isEmpty)
    XCTAssertTrue(cancelResolves("unknown"))
    XCTAssertFalse(FileIO.exists(h.store.dir("unknown")))
  }

  /// True when cancel resolved; a rejection or no answer is false.
  private func cancelResolves(_ id: String) -> Bool {
    var resolved = false
    h.coordinator.cancel(id, resolve: { resolved = true }, reject: { _, _ in })
    h.drain()
    return resolved
  }

  private func writeV9Upload(_ id: String) throws {
    let manifest = ChunkedManifestV9(id: id, parts: [
      .init(url: "https://s3.test/part1", start: 0, end: 10, accepted: true),
      .init(url: "https://s3.test/part2", start: 10, end: 20, accepted: false),
    ], incarnation: "v9inc")
    writeFile(h.store.fileURL(id, QueueStore.manifestName),
              String(data: try JSONEncoder().encode(manifest), encoding: .utf8)!)
    writeFile(h.store.fileURL(id, ChunkedManifestV9.blobName), bytes: 20)
  }

  func testCancelOfAnIdWithOnlyV9FilesDeletesItsDirectory() throws {
    try writeV9Upload("cap")
    XCTAssertTrue(cancelResolves("cap"))
    XCTAssertFalse(FileIO.exists(h.store.dir("cap")))
    XCTAssertTrue(h.sink.states.isEmpty)
    XCTAssertTrue(h.sink.settled.isEmpty)
  }

  func testCancelOfAnIdWithOnlyABlobDeletesItsDirectory() {
    writeFile(h.store.fileURL("cap", ChunkedManifestV9.blobName), bytes: 20)
    XCTAssertTrue(cancelResolves("cap"))
    XCTAssertFalse(FileIO.exists(h.store.dir("cap")))
  }

  func testCancelOfAnIdWithOnlyAStagedV10BodyDeletesItsDirectory() {
    writeFile(h.store.fileURL("cap", BodyStaging.bodyPrefix + "left"), "{}")
    XCTAssertTrue(cancelResolves("cap"))
    XCTAssertFalse(FileIO.exists(h.store.dir("cap")))
  }

  func testCancelKeepsADirectoryWhoseEntryFileCannotBeRead() throws {
    try writeV9Upload("cap")
    writeFile(h.store.fileURL("cap", QueueStore.entryName), "{")
    XCTAssertTrue(cancelResolves("cap"))
    XCTAssertTrue(FileIO.exists(h.store.fileURL("cap", QueueStore.entryName)))
    XCTAssertTrue(FileIO.exists(h.store.fileURL("cap", QueueStore.manifestName)))
    XCTAssertTrue(FileIO.exists(h.store.fileURL("cap", ChunkedManifestV9.blobName)))
  }

  func testCancelOfAnEmptyIdDeletesNothingInTheStore() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    writeFile(h.store.fileURL("cap", ChunkedManifestV9.blobName), bytes: 20)
    h.setWifiOnly(true)
    XCTAssertTrue(h.store.isImported())
    let states = h.sink.states.count
    XCTAssertTrue(cancelResolves(""))
    XCTAssertNotNil(h.entry("a"))
    XCTAssertNotNil(h.store.load("a"))
    XCTAssertTrue(FileIO.exists(h.store.fileURL("cap", ChunkedManifestV9.blobName)))
    XCTAssertTrue(FileIO.exists(h.store.root.appendingPathComponent("settings.json")))
    XCTAssertTrue(h.store.isImported())
    XCTAssertEqual(h.sink.states.count, states)
  }

  func testCancelWhoseJournalWriteFailsRejectsStorageAndChangesNothing() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    let task = onlyTask()
    let states = h.sink.states.count, progress = h.sink.progress.count, timers = h.timers.count
    setReadOnly(h.journal.root, true)
    defer { setReadOnly(h.journal.root, false) }
    let rejected = try XCTUnwrap(h.cancel("a"))
    XCTAssertEqual(rejected.code, "E_STORAGE")
    XCTAssertTrue(rejected.message.contains("'a'"), rejected.message)
    XCTAssertEqual(h.entry("a")?.state, .running)
    XCTAssertEqual(h.store.load("a")?.state, .running)
    XCTAssertNil(h.entry("a")?.settledEventId)
    XCTAssertFalse(task.cancelled, "the work keeps running")
    XCTAssertEqual(h.sink.states.count, states)
    XCTAssertEqual(h.sink.progress.count, progress)
    XCTAssertTrue(h.sink.settled.isEmpty)
    XCTAssertTrue(h.coordinator.pendingJournal.isEmpty)
    XCTAssertEqual(h.timers.count, timers, "no journal retry is scheduled")
    XCTAssertTrue(h.unacknowledged().isEmpty)
  }

  func testCancelAgainAfterTheJournalIsWritableSettlesWithOneRecord() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    let task = onlyTask()
    setReadOnly(h.journal.root, true)
    XCTAssertEqual(h.cancel("a")?.code, "E_STORAGE")
    setReadOnly(h.journal.root, false)
    XCTAssertNil(h.cancel("a"))
    XCTAssertTrue(task.cancelled)
    XCTAssertEqual(h.entry("a")?.state, .cancelled)
    XCTAssertEqual(h.sink.settled.count, 1)
    let records = h.journal.unacknowledged()
    XCTAssertEqual(records.count, 1, "one record")
    XCTAssertEqual(records.first?.kind, .cancelled)
    XCTAssertEqual(records.first?.eventId, h.sink.settled.first?["eventId"] as? String)
    XCTAssertTrue(h.coordinator.pendingJournal.isEmpty)
  }

  func testCancelSettledWhoseDirectoryCannotMoveRejectsStorageAndKeepsAll() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 400)
    setReadOnly(h.store.root, true)
    defer { setReadOnly(h.store.root, false) }
    XCTAssertEqual(h.cancel("a")?.code, "E_STORAGE")
    XCTAssertEqual(h.row("a")?["state"] as? String, "error")
    XCTAssertEqual(h.store.load("a")?.state, .error)
    XCTAssertEqual(h.journal.unacknowledged().count, 1)
  }

  func testCancelSettledWhoseEventsCannotBeDeletedPutsTheRowBack() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 400)
    setReadOnly(h.journal.root, true)
    XCTAssertEqual(h.cancel("a")?.code, "E_STORAGE")
    XCTAssertEqual(h.row("a")?["state"] as? String, "error")
    XCTAssertEqual(h.store.load("a")?.state, .error, "the directory is back")
    XCTAssertEqual(h.journal.unacknowledged().count, 1)
    setReadOnly(h.journal.root, false)
    XCTAssertNil(h.cancel("a"))
    XCTAssertNil(h.row("a"))
    XCTAssertFalse(FileIO.exists(h.store.dir("a")))
    XCTAssertTrue(h.journal.unacknowledged().isEmpty)
    XCTAssertTrue(h.store.setAsideDirectories().isEmpty, "nothing left aside")
  }

  // MARK: - Retry and backoff

  func testTransientSchedulesADelayedTask() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 503)
    XCTAssertEqual(h.sink.attempts.last?["outcome"] as? String, "error")
    XCTAssertEqual(h.sink.attempts.last?["httpCode"] as? Int, 503)
    let e = try XCTUnwrap(h.entry("a"))
    XCTAssertEqual(e.state, .queued)
    XCTAssertEqual(e.nextAttemptAt, h.clock + 1_000)
    XCTAssertEqual(h.row("a")?["nextAttemptAt"] as? Double, h.clock + 1_000)
    let retry = onlyTask()
    XCTAssertEqual(retry.beginAt, Date(timeIntervalSince1970: (h.clock + 1_000) / 1000))
    XCTAssertEqual(e.attempts, 2)
    // The daemon begins the retry once its delay has passed.
    h.advance(1_000)
    h.complete(retry, status: 503)
    XCTAssertEqual(h.entry("a")?.nextAttemptAt, h.clock + 2_000, "backoff doubles")
    h.complete(onlyTask(), status: 200)
    XCTAssertEqual(h.sink.settled.last?["attempts"] as? Int, 3)
  }

  private let html = ["Content-Type": "text/html; charset=utf-8"]

  func testA2xxBlockPageRetriesARequestThatListsItsContentTypeThenCompletes() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["retry": ["transientContentTypes": ["text/html"]]])).get()
    h.complete(onlyTask(), status: 200, body: "<html>blocked</html>", headers: html)
    XCTAssertTrue(h.sink.settled.isEmpty, "not completed")
    XCTAssertEqual(h.sink.attempts.last?["outcome"] as? String, "error")
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(h.entry("a")?.nextAttemptAt, h.clock + 1_000, "the normal backoff")
    h.advance(1_000)
    h.complete(onlyTask(), status: 200, body: #"{"ok":true}"#, headers: ["Content-Type": "application/json"])
    XCTAssertEqual(h.sink.settled.last?["kind"] as? String, "completed")
    XCTAssertEqual(h.sink.settled.last?["attempts"] as? Int, 2)
  }

  func testWithoutTransientContentTypesA2xxBlockPageCompletesAsBefore() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 200, body: "<html>blocked</html>", headers: html)
    XCTAssertEqual(h.sink.settled.last?["kind"] as? String, "completed")
  }

  func testTheConfigureDefaultAppliesToARequestWithoutItsOwn() throws {
    h.coordinator.configure(["retry": ["transientContentTypes": ["text/html"]]])
    h.drain()
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 200, body: "<html>blocked</html>", headers: html)
    XCTAssertTrue(h.sink.settled.isEmpty)
    XCTAssertEqual(h.entry("a")?.state, .queued)
  }

  func testDelayedBeginMovesToRunningWithCurrentHeaders() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", headers: ["Authorization": "old"])).get()
    h.complete(onlyTask(), status: 500)
    let delayed = onlyTask()
    h.updateHeaders(["authorization": "fresh"])
    let request = try XCTUnwrap(h.coordinator.taskWillBegin(key: delayed.key, description: delayed.taskDescription))
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "fresh")
    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Request-Id"), delayed.header("X-Request-Id"))
    XCTAssertEqual(h.entry("a")?.state, .running)
    XCTAssertNil(h.entry("a")?.nextAttemptAt)
    XCTAssertEqual(h.map.meta(forKey: delayed.key)?.headerGeneration, 1)
  }

  func testDelayedBeginIsCancelledWhenTheEntryMovedOn() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 500)
    let delayed = onlyTask()
    h.pause()
    XCTAssertNil(h.coordinator.taskWillBegin(key: delayed.key, description: delayed.taskDescription))
  }

  func testFirstProgressOfADelayedTaskMovesItToRunning() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 500)
    let delayed = onlyTask()
    h.coordinator.taskProgress(key: delayed.key, description: delayed.taskDescription, sent: 3, expected: 7)
    h.drain()
    XCTAssertEqual(h.entry("a")?.state, .running)
    XCTAssertEqual(h.sink.progress.last?["bytesSent"] as? Int64, 3)
    XCTAssertEqual(h.sink.progress.last?["totalBytes"] as? Int64, 7)
  }

  func testSystemCancelIsNoAttemptAndARetry() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.deliverCancel(onlyTask())
    XCTAssertTrue(h.sink.attempts.isEmpty, "a cancel is not an attempt")
    XCTAssertTrue(h.sink.settled.isEmpty, "never a cancelled outcome")
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertNotNil(onlyTask().beginAt)
  }

  // MARK: - Delayed tasks that never reach the daemon

  /// NSURLErrorDomain -1, as nsurlsessiond reports a connection it refused.
  private let refused = NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown)

  /// What a simulator build with no entitlements sees: nsurlsessiond refuses
  /// the app's connection, so every task ends at once with -1, no response
  /// and no byte sent. Fails when one refusal makes another task at once,
  /// over and over.
  private func refuseEveryTask(file: StaticString = #filePath, line: UInt = #line) {
    var count = 0
    while let task = h.transport.live.first {
      h.complete(task, error: refused)
      count += 1
      if count > 10 { return XCTFail("refused tasks retry in a tight loop", file: file, line: line) }
    }
  }

  func testRefusedTasksRetryAtTheBackoffRateNotInATightLoop() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    for _ in 0..<100 { // 10 s in steps of 100 ms
      refuseEveryTask()
      h.advance(100)
    }
    // Attempts at 0, 1, 3 and 7 s (backoff 1, 2 and 4 s). The fifth waits for 15 s.
    XCTAssertEqual(h.sink.attempts.count, 4)
    XCTAssertEqual(h.entry("a")?.attempts, 5)
    XCTAssertEqual(h.transport.created.count, 8, "each retry: the refused delayed task, then its re-issue")
  }

  func testARefusedDelayedTaskIsNoAttemptAndKeepsItsOrdinal() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 503)
    let delayed = onlyTask()
    let beginAt = h.clock + 1_000
    h.complete(delayed, error: refused)
    XCTAssertEqual(h.sink.attempts.count, 1, "no attempt event")
    XCTAssertEqual(h.entry("a")?.attempts, 2)
    XCTAssertEqual(h.store.load("a")?.attempts, 2)
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(h.entry("a")?.nextAttemptAt, beginAt, "the wait stands")
    h.advance(999)
    XCTAssertTrue(h.transport.live.isEmpty, "no task before the begin date")
    h.advance(1)
    let again = onlyTask()
    XCTAssertNil(again.beginAt)
    XCTAssertEqual(again.header("X-Request-Id"), delayed.header("X-Request-Id"))
    XCTAssertEqual(h.entry("a")?.attempts, 2)
    XCTAssertEqual(h.entry("a")?.state, .running)
  }

  func testADelayedTaskThatFailsAfterItsBeginDateCounts() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 503)
    h.advance(1_000)
    h.complete(onlyTask(), error: refused)
    XCTAssertEqual(h.sink.attempts.count, 2)
    XCTAssertEqual(h.entry("a")?.attempts, 3)
    XCTAssertEqual(h.entry("a")?.nextAttemptAt, h.clock + 2_000, "backoff doubles")
    XCTAssertEqual(onlyTask().beginAt, Date(timeIntervalSince1970: (h.clock + 2_000) / 1000))
  }

  /// A task that sent bytes or got a response reached the daemon, even if
  /// it ended before its begin date (a clock that moved). It counts. The
  /// floor holds its successor's task back for baseMs; the begin date keeps
  /// the backoff.
  func testADelayedTaskThatRanCountsEvenBeforeItsBeginDate() throws {
    for ran in ["bytes", "response"] {
      h = Harness()
      h.boot()
      _ = try h.enqueue(h.dataRaw(id: "a")).get()
      h.complete(onlyTask(), status: 503)
      let delayed = onlyTask()
      let start = h.clock
      if ran == "bytes" {
        delayed.bytesSent = 3
        h.complete(delayed, error: refused)
      } else {
        h.complete(delayed, status: 503)
      }
      XCTAssertEqual(h.sink.attempts.count, 2, ran)
      XCTAssertEqual(h.entry("a")?.state, .queued, ran)
      XCTAssertTrue(h.transport.live.isEmpty, "\(ran): the floor")
      h.advance(1_000)
      XCTAssertEqual(h.entry("a")?.attempts, 3, ran)
      XCTAssertEqual(onlyTask().beginAt, Date(timeIntervalSince1970: (start + 2_000) / 1000), ran)
    }
  }

  // MARK: - No deadline

  // The library never expires a request. A descriptor may still carry
  // `expiresAt`; native ignores it.

  func testAnEntryWithAPastExpiresAtIsSent() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["expiresAt": h.clock - 1])).get()
    XCTAssertEqual(h.entry("a")?.state, .running)
    h.complete(onlyTask(), status: 201)
    XCTAssertEqual(h.entry("a")?.state, .completed)
  }

  func testATransientFailurePastExpiresAtRetriesOnTheNormalBackoff() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["expiresAt": h.clock + 500])).get()
    h.complete(onlyTask(), status: 503)
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(h.entry("a")?.nextAttemptAt, h.clock + 1_000)
    h.advance(1_000)
    h.complete(onlyTask(), status: 503)
    XCTAssertEqual(h.entry("a")?.nextAttemptAt, h.clock + 2_000, "backoff doubles")
    let waiting = onlyTask()
    h.advance(2 * 86_400_000)
    h.advance(2 * 86_400_000)
    XCTAssertEqual(h.entry("a")?.state, .queued, "no timer settles a waiting entry")
    XCTAssertFalse(waiting.cancelled)
    XCTAssertTrue(h.sink.settled.isEmpty)
  }

  func testAnAttemptRunningPastExpiresAtRunsToItsOwnResult() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["expiresAt": h.clock + 60_000])).get()
    let task = onlyTask()
    h.advance(60_200)
    XCTAssertEqual(h.entry("a")?.state, .running)
    XCTAssertFalse(task.cancelled)
    h.complete(task, status: 503)
    XCTAssertEqual(h.entry("a")?.state, .queued, "a transient result retries")
    XCTAssertTrue(h.sink.settled.isEmpty)
  }

  /// A parked entry has no retry of its own. With no deadline it waits
  /// until the app pushes headers, calls mutate() with the same id, or
  /// cancels it.
  func testAParkedEntryPastExpiresAtStaysParkedUntilNewHeaders() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["expiresAt": h.clock + 60_000])).get()
    let task = onlyTask()
    h.advance(60_200) // passes while running
    h.complete(task, status: 401)
    XCTAssertEqual(h.entry("a")?.state, .awaitingAuth)
    h.advance(2 * 86_400_000)
    h.advance(2 * 86_400_000)
    XCTAssertEqual(h.entry("a")?.state, .awaitingAuth)
    XCTAssertTrue(h.transport.live.isEmpty, "it waits with no task")
    XCTAssertTrue(h.sink.settled.isEmpty)
    h.updateHeaders(["Authorization": "new"])
    XCTAssertEqual(h.entry("a")?.state, .running)
    XCTAssertEqual(onlyTask().header("Authorization"), "new")
  }

  func testAPausedEntryPastExpiresAtIsSentAtResume() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["expiresAt": h.clock + 60_000])).get()
    _ = try h.enqueue(h.dataRaw(id: "b", extra: ["expiresAt": h.clock + 60_000])).get()
    h.complete(h.transport.live.first { $0.taskDescription?.contains("\"b\"") == true }!, status: 401)
    h.pause()
    h.advance(60_200)
    XCTAssertEqual(h.entry("a")?.state, .paused)
    XCTAssertEqual(h.entry("b")?.state, .paused)
    h.resume()
    XCTAssertEqual(h.entry("a")?.state, .running)
    XCTAssertEqual(h.transport.live.count, 1, "a is sent")
    XCTAssertEqual(h.entry("b")?.state, .awaitingAuth, "a parked entry goes back to its park")
    XCTAssertTrue(h.sink.settled.isEmpty)
  }

  // An entry an earlier version stored keeps its expiresAt until it is
  // queued again. These tests write a past one into the stored entry.

  func testAStoredPastExpiresAtDoesNotEndTheBackoff() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.storeExpiresAt("a", h.clock - 1)
    h.complete(onlyTask(), status: 503)
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(onlyTask().beginAt, Date(timeIntervalSince1970: (h.clock + 1_000) / 1000))
    h.advance(2 * 86_400_000)
    h.advance(2 * 86_400_000)
    XCTAssertEqual(h.entry("a")?.state, .queued, "no timer settles the waiting entry")
    XCTAssertTrue(h.sink.settled.isEmpty)
  }

  func testAStoredPastExpiresAtIsSentAtResume() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.pause()
    h.storeExpiresAt("a", h.clock - 1)
    h.resume()
    XCTAssertEqual(h.entry("a")?.state, .running)
    XCTAssertEqual(h.transport.live.count, 1)
    XCTAssertTrue(h.sink.settled.isEmpty)
  }

  func testAStoredPastExpiresAtDoesNotSettleAParkedEntry() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 401)
    h.storeExpiresAt("a", h.clock - 1)
    h.advance(2 * 86_400_000)
    h.advance(2 * 86_400_000)
    XCTAssertEqual(h.entry("a")?.state, .awaitingAuth)
    XCTAssertTrue(h.sink.settled.isEmpty)
  }

  /// A new entry, and an entry queued again by a same-id call, stores the
  /// largest JS Date. 10.0.0 to 11.3.0 never reach it, so an app that goes
  /// back to one of them does not expire the entry.
  func testNewAndRequeuedEntriesStoreAnExpiresAtOlderVersionsNeverReach() throws {
    func stored(_ id: String) -> Double? { h.store.load(id)?.expiresAt }
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["expiresAt": h.clock - 1])).get()
    XCTAssertEqual(stored("a"), QueueEntry.noDeadline, "create")
    h.storeExpiresAt("a", h.clock - 1)
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["expiresAt": h.clock + 5])).get()
    XCTAssertEqual(stored("a"), QueueEntry.noDeadline, "same body, live")
    XCTAssertEqual(h.transport.created.count, 1, "the same body: expiresAt takes no part in the decision")
    h.complete(onlyTask(), status: 401)
    h.storeExpiresAt("a", h.clock - 1)
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertEqual(stored("a"), QueueEntry.noDeadline, "same body, parked")
    h.complete(onlyTask(), status: 400)
    XCTAssertEqual(h.entry("a")?.state, .error)
    h.storeExpiresAt("a", h.clock - 1)
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertEqual(stored("a"), QueueEntry.noDeadline, "reopen")
    h.complete(onlyTask(), status: 400)
    h.storeExpiresAt("a", h.clock - 1)
    _ = try h.enqueue(h.dataRaw(id: "a", data: ["x": 2])).get()
    XCTAssertEqual(stored("a"), QueueEntry.noDeadline, "a different body")
  }

  /// An `expired` outcome that 11.3.0 journaled and the app has not acked
  /// is delivered as it was.
  func testAStoredExpiredOutcomeIsDelivered() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.queue.sync {
      h.coordinator.settle("a", .error(OutcomeErrorRecord(
        errorKind: "expired", message: "expiresAt passed before the request completed")))
    }
    let fresh = Harness(root: h.root)
    fresh.boot()
    let event = try XCTUnwrap(fresh.unacknowledged().first)
    let error = try XCTUnwrap(event["error"] as? [String: Any])
    XCTAssertEqual(error["errorKind"] as? String, "expired")
    XCTAssertEqual(error["message"] as? String, "expiresAt passed before the request completed")
    XCTAssertEqual(fresh.row("a")?["state"] as? String, "error")
  }

  func testFileMissingAtCompletionIsTerminal() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    let task = onlyTask()
    try FileManager.default.removeItem(at: task.file!)
    h.complete(task, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
    XCTAssertEqual((h.sink.settled.last?["error"] as? [String: Any])?["errorKind"] as? String, "file")
  }

  func testUnreadableFileIsTransient() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNoPermissionsToReadFile))
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(h.sink.attempts.last?["errorKind"] as? String, "file")
  }

  // The session raises an exception for a file it cannot open. The
  // transport turns it into an error; these check what the queue does next.

  func testSessionCannotOpenAMissingBodySettlesFile() throws {
    h.transport.failUpload = { file in
      try? FileManager.default.removeItem(at: file) // deleted after the check
      return NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotOpenFile)
    }
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertEqual(h.entry("a")?.state, .error)
    XCTAssertEqual((h.sink.settled.last?["error"] as? [String: Any])?["errorKind"] as? String, "file")
    XCTAssertTrue(h.transport.live.isEmpty)
  }

  func testSessionCannotOpenAReadableBodyTriesAgainLater() throws {
    h.transport.failUpload = { _ in NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotOpenFile) }
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(h.store.load("a")?.state, .queued, "the disk does not say running")
    XCTAssertTrue(h.transport.live.isEmpty)
    XCTAssertTrue(h.sink.settled.isEmpty)
    h.transport.failUpload = nil
    h.advance(4 * 3_600_000)
    XCTAssertEqual(h.transport.live.count, 1)
    XCTAssertEqual(h.entry("a")?.state, .running)
  }

  func testAcceptRuleWithBodyIncludes() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["accept": [["status": 409, "bodyIncludes": "already completed"]]])).get()
    h.complete(onlyTask(), status: 409, body: "upload already completed")
    XCTAssertEqual(h.entry("a")?.state, .completed)
  }

  func testDefault404IsTransientAndExemptOverride() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 404)
    XCTAssertEqual(h.entry("a")?.state, .queued)
    h.coordinator.configure(["retry": ["terminalHttp": ["exempt": []]]])
    h.drain()
    _ = try h.enqueue(h.dataRaw(id: "b")).get()
    h.complete(h.transport.live.last!, status: 404)
    XCTAssertEqual(h.entry("b")?.state, .error)
  }

  // MARK: - Transient rules

  private let bodyStoppedRules: [String: Any] =
    ["retry": ["transient": [["status": 400, "bodyIncludes": "Bad Request", "maxRetries": 2]]]]
  private let bodyStopped = #"{"status":400,"error":"Bad Request"}"#

  func testATransientRuleRetriesAMatching400AndCountsThenSettles() throws {
    h.coordinator.configure(bodyStoppedRules)
    h.drain()
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 400, body: bodyStopped)
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(h.entry("a")?.transientHitsByRule, ["400|Bad Request": 1])
    XCTAssertEqual(h.sink.attempts.last?["outcome"] as? String, "error")
    XCTAssertEqual(h.sink.attempts.last?["httpCode"] as? Int, 400)
    h.advance(1_000)
    h.complete(onlyTask(), status: 400, body: bodyStopped)
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(h.entry("a")?.transientHitsByRule, ["400|Bad Request": 2])
    h.advance(2_000)
    h.complete(onlyTask(), status: 400, body: bodyStopped)
    XCTAssertEqual(h.entry("a")?.state, .error, "the third matching response is past the cap")
    let error = try XCTUnwrap(h.sink.settled.last?["error"] as? [String: Any])
    XCTAssertEqual(error["errorKind"] as? String, "http")
    XCTAssertEqual((error["response"] as? [String: Any])?["status"] as? Int, 400)
    XCTAssertEqual(h.sink.settled.last?["attempts"] as? Int, 3)
  }

  func testA400WhoseBodyDoesNotMatchTheRuleIsTerminalAtOnce() throws {
    h.coordinator.configure(bodyStoppedRules)
    h.drain()
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 400, body: #"{"message":"doc.comment: must not be blank"}"#)
    XCTAssertEqual(h.entry("a")?.state, .error)
    XCTAssertNil(h.entry("a")?.transientHitsByRule)
  }

  func testExemptAloneRetriesWithoutCounting() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 404)
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertNil(h.entry("a")?.transientHitsByRule)
  }

  func testAMatchedRulePastItsCapSettlesEvenWhenExemptListsTheStatus() throws {
    h.coordinator.configure(["retry": ["transient": [["status": 404, "maxRetries": 1]]]])
    h.drain()
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 404)
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(h.entry("a")?.transientHitsByRule, ["404": 1])
    h.complete(onlyTask(), status: 404)
    XCTAssertEqual(h.entry("a")?.state, .error, "exempt [404] does not rescue a rule past its cap")
  }

  func testADescriptorRuleOverridesTheDefaultsAndAReopenStartsOver() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", extra: bodyStoppedRules)).get()
    h.complete(onlyTask(), status: 400, body: bodyStopped)
    XCTAssertEqual(h.entry("a")?.state, .queued, "the descriptor's own rule applies with no defaults")
    h.advance(1_000)
    h.complete(onlyTask(), status: 400, body: bodyStopped)
    h.advance(2_000)
    h.complete(onlyTask(), status: 400, body: bodyStopped)
    XCTAssertEqual(h.entry("a")?.state, .error)
    XCTAssertEqual(h.entry("a")?.transientHitsByRule, ["400|Bad Request": 2])
    _ = try h.enqueue(h.dataRaw(id: "a", extra: bodyStoppedRules)).get()
    XCTAssertEqual(h.entry("a")?.isLive, true, "reopened and issued again")
    XCTAssertNil(h.entry("a")?.transientHitsByRule, "a same-id mutate on a settled entry resets the count")
  }

  /// Sets the stored and in-memory counts of a live entry, as an earlier run would have left them.
  private func seedHits(_ id: String, _ hits: [String: Int]) throws {
    try h.queue.sync {
      var e = try XCTUnwrap(h.entry(id))
      e.transientHitsByRule = hits
      try h.store.save(e)
      h.coordinator.index.upsert(e)
    }
  }

  private let notFound48: [String: Any] = ["status": 404, "maxRetries": 48]
  private let stopped3: [String: Any] = ["status": 400, "bodyIncludes": "Bad Request", "maxRetries": 3]

  func testAnAppUpdateThatPutsARuleInFrontKeepsEachRulesCount() throws {
    h.coordinator.configure(["retry": ["transient": [notFound48]]])
    h.drain()
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    try seedHits("a", ["404": 40])
    h.coordinator.configure(["retry": ["transient": [stopped3, notFound48]]])
    h.drain()
    h.complete(onlyTask(), status: 400, body: bodyStopped)
    XCTAssertEqual(h.entry("a")?.state, .queued, "the 400 rule has its own count, not the 404 rule's 40")
    h.complete(onlyTask(), status: 404)
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(h.entry("a")?.transientHitsByRule, ["404": 41, "400|Bad Request": 1])
  }

  func testALiveSameIdMutateThatReordersItsRulesKeepsEachRulesCount() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["retry": ["transient": [notFound48]]])).get()
    try seedHits("a", ["404": 40])
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["retry": ["transient": [stopped3, notFound48]]])).get()
    XCTAssertEqual(h.entry("a")?.transientHitsByRule, ["404": 40], "a live re-mutate keeps the counts")
    h.complete(onlyTask(), status: 400, body: bodyStopped)
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(h.entry("a")?.transientHitsByRule, ["404": 40, "400|Bad Request": 1])
  }

  func testAChangedCapAppliesToTheCountSoFar() throws {
    h.coordinator.configure(["retry": ["transient": [["status": 404, "maxRetries": 5]]]])
    h.drain()
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    try seedHits("a", ["404": 2])
    h.complete(onlyTask(), status: 404)
    XCTAssertEqual(h.entry("a")?.state, .queued, "a raised cap retries again")
    XCTAssertEqual(h.entry("a")?.transientHitsByRule, ["404": 3])
    h.coordinator.configure(["retry": ["transient": [["status": 404, "maxRetries": 2]]]])
    h.drain()
    h.complete(onlyTask(), status: 404)
    XCTAssertEqual(h.entry("a")?.state, .error, "a lowered cap applies to the count so far")
    let error = try XCTUnwrap(h.sink.settled.last?["error"] as? [String: Any])
    XCTAssertEqual((error["response"] as? [String: Any])?["status"] as? Int, 404)
  }

  func testTheCountSurvivesARelaunch() throws {
    h.coordinator.configure(bodyStoppedRules)
    h.drain()
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 400, body: bodyStopped)
    XCTAssertEqual(h.store.load("a")?.transientHitsByRule, ["400|Bad Request": 1], "persisted")
    // A new process over the same disk, with no task left in the daemon.
    let second = Harness(root: h.root)
    second.boot()
    second.advance(Double(QueueCoordinator.graceMs)) // a replay of the lost task may be pending
    XCTAssertEqual(second.entry("a")?.transientHitsByRule, ["400|Bad Request": 1])
    second.complete(try XCTUnwrap(second.transport.live.last), status: 400, body: bodyStopped)
    XCTAssertEqual(second.entry("a")?.state, .queued)
    let third = Harness(root: h.root)
    third.boot()
    third.advance(Double(QueueCoordinator.graceMs)) // a replay of the lost task may be pending
    XCTAssertEqual(third.entry("a")?.transientHitsByRule, ["400|Bad Request": 2])
    third.complete(try XCTUnwrap(third.transport.live.last), status: 400, body: bodyStopped)
    XCTAssertEqual(third.entry("a")?.state, .error, "the third matching response is past the cap of 2")
  }

  // MARK: - Auth

  func testAuthParksAndUpdateHeadersResumes() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", headers: ["Authorization": "expired"])).get()
    _ = try h.enqueue(h.dataRaw(id: "b", headers: ["Authorization": "expired"])).get()
    let tasks = h.transport.live
    let statesBefore = h.sink.states.count
    tasks.forEach { h.complete($0, status: 401) }
    XCTAssertEqual(h.sink.states.count, statesBefore + 2, "one state event per parked entry")
    XCTAssertEqual(h.entry("a")?.state, .awaitingAuth)
    XCTAssertTrue(h.transport.live.isEmpty, "no retry while parked")
    h.updateHeaders(["authorization": "fresh"])
    XCTAssertEqual(h.transport.live.count, 2)
    XCTAssertTrue(h.transport.live.allSatisfy { $0.header("Authorization") == "fresh" })
    XCTAssertEqual(h.entry("a")?.headers, ["authorization": "fresh"], "the old spelling is replaced")
    XCTAssertEqual(h.entry("a")?.state, .running)
  }

  func testSameBodyOnAParkedEntryKeepsCountingAttempts() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", headers: ["Authorization": "expired"])).get()
    h.complete(onlyTask(), status: 401)
    XCTAssertEqual(h.entry("a")?.attempts, 1)
    _ = try h.enqueue(h.dataRaw(id: "a", headers: ["Authorization": "fresh"])).get()
    XCTAssertEqual(h.entry("a")?.attempts, 2, "the same generation: no reset")
    XCTAssertEqual(ChunkedEngine.parseRequestDescription(onlyTask().taskDescription)?.attempt, 2)
  }

  func testAuthUnderAnOlderGenerationReissuesAtOnce() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", headers: ["Authorization": "old"])).get()
    let first = onlyTask()
    h.updateHeaders(["Authorization": "new"])
    h.complete(first, status: 401)
    XCTAssertEqual(h.entry("a")?.state, .running, "not parked")
    let second = onlyTask()
    XCTAssertEqual(second.header("Authorization"), "new")
    XCTAssertNil(second.beginAt, "no backoff")
  }

  // MARK: - Pause, resume, wifi

  func testPauseProducesNoOutcomeAndResumeReissues() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    let task = onlyTask()
    h.pause()
    XCTAssertTrue(task.cancelled)
    XCTAssertEqual(h.map.meta(forKey: task.key)?.purpose, .pause)
    XCTAssertEqual(h.entry("a")?.state, .paused)
    h.deliverCancel(task)
    XCTAssertTrue(h.sink.settled.isEmpty)
    XCTAssertEqual(h.sink.attempts.count, 0)
    // A new enqueue while paused is created paused and issues nothing.
    _ = try h.enqueue(h.dataRaw(id: "b")).get()
    XCTAssertEqual(h.entry("b")?.state, .paused)
    XCTAssertTrue(h.transport.live.isEmpty)
    h.resume()
    XCTAssertEqual(h.transport.live.count, 2)
    XCTAssertEqual(h.entry("a")?.attempts, 2)
  }

  func testPausedSettingSurvivesRelaunch() throws {
    h.pause()
    h.relaunch()
    h.boot()
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertEqual(h.entry("a")?.state, .paused)
  }

  func testPauseKeepsAuthParkingAcrossResume() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 403)
    h.pause()
    XCTAssertEqual(h.entry("a")?.state, .paused)
    h.resume()
    XCTAssertEqual(h.entry("a")?.state, .awaitingAuth)
    XCTAssertTrue(h.transport.live.isEmpty)
  }

  func testAcceptedCompletionRacingAPauseSettles() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    let task = onlyTask()
    h.pause()
    h.complete(task, status: 200) // the response landed before the cancel took effect
    XCTAssertEqual(h.entry("a")?.state, .completed)
  }

  func testWifiOnlyPicksTheSessionAndMovesAWaitingRetry() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertFalse(onlyTask().wifiOnly)
    h.complete(onlyTask(), status: 503)
    let waiting = onlyTask()
    h.setWifiOnly(true)
    XCTAssertTrue(waiting.cancelled)
    XCTAssertTrue(onlyTask().wifiOnly)
    XCTAssertNotNil(onlyTask().beginAt, "the wait carries over")
    _ = try h.enqueue(h.dataRaw(id: "b")).get()
    XCTAssertTrue(h.transport.live.last!.wifiOnly)
  }

  func testWifiToggleKeepsTheWaitingAttemptOrdinalAndBackoff() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 503)
    let waiting = onlyTask()
    XCTAssertEqual(h.entry("a")?.attempts, 2)
    h.setWifiOnly(true)
    h.setWifiOnly(false)
    XCTAssertEqual(h.entry("a")?.attempts, 2, "no HTTP attempt ran")
    XCTAssertEqual(h.store.load("a")?.attempts, 2)
    XCTAssertEqual(onlyTask().header("X-Request-Id"), waiting.header("X-Request-Id"))
    h.advance(1_000)
    h.complete(onlyTask(), status: 503)
    XCTAssertEqual(h.entry("a")?.nextAttemptAt, h.clock + 2_000, "the exponent follows real attempts")
  }

  func testSupersededTaskThatBeginsLateIsCancelled() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask(), status: 503)
    let waiting = onlyTask()
    h.setWifiOnly(true)
    XCTAssertNil(h.coordinator.taskWillBegin(key: waiting.key, description: waiting.taskDescription),
                 "same ordinal, but replaced")
    XCTAssertEqual(h.entry("a")?.state, .queued)
  }

  // MARK: - Per-entry wifiOnly

  private func liveTask(_ id: String) -> FakeTask? {
    h.transport.live.first { $0.taskDescription?.contains("\"\(id)\"") == true }
  }

  func testEntryWifiOnlyOverridesTheQueueSetting() throws {
    _ = try h.enqueue(h.dataRaw(id: "cap", extra: ["wifiOnly": true])).get()
    XCTAssertEqual(liveTask("cap")?.wifiOnly, true)
    h.setWifiOnly(true)
    _ = try h.enqueue(h.dataRaw(id: "note", extra: ["wifiOnly": false])).get()
    XCTAssertEqual(liveTask("note")?.wifiOnly, false, "false pins cellular too")
    _ = try h.enqueue(h.dataRaw(id: "plain")).get()
    XCTAssertEqual(liveTask("plain")?.wifiOnly, true, "no field follows the queue")
  }

  func testEntryWifiOnlyIsPersistedAndUsedForEachRetry() throws {
    _ = try h.enqueue(h.dataRaw(id: "cap", extra: ["wifiOnly": true])).get()
    XCTAssertEqual(h.store.load("cap")?.wifiOnly, true)
    _ = try h.enqueue(h.dataRaw(id: "b")).get()
    XCTAssertNil(h.store.load("b")?.wifiOnly)
    h.relaunch()
    h.boot()
    h.complete(try XCTUnwrap(liveTask("cap")), status: 503)
    XCTAssertEqual(liveTask("cap")?.wifiOnly, true, "the retry after a relaunch keeps it")
  }

  func testSetWifiOnlyMovesOnlyEntriesThatFollowIt() throws {
    _ = try h.enqueue(h.dataRaw(id: "pinned", extra: ["wifiOnly": false])).get()
    _ = try h.enqueue(h.dataRaw(id: "follows")).get()
    h.complete(try XCTUnwrap(liveTask("pinned")), status: 503)
    h.complete(try XCTUnwrap(liveTask("follows")), status: 503)
    let pinnedWait = try XCTUnwrap(liveTask("pinned"))
    let followsWait = try XCTUnwrap(liveTask("follows"))
    h.setWifiOnly(true)
    XCTAssertFalse(pinnedWait.cancelled, "a pinned entry keeps its task")
    XCTAssertTrue(followsWait.cancelled)
    XCTAssertEqual(liveTask("follows")?.wifiOnly, true)
    XCTAssertEqual(liveTask("pinned")?.key, pinnedWait.key)
  }

  func testSameIdEnqueueReplacesTheEntryWifiOnly() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", extra: ["wifiOnly": true])).get()
    h.complete(try XCTUnwrap(liveTask("a")), status: 503)
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertNil(h.entry("a")?.wifiOnly)
    XCTAssertEqual(liveTask("a")?.wifiOnly, false, "the retry re-issued under the queue setting")
  }

  // MARK: - Key-scoped pause

  func testKeyPauseStopsOnlyThatKeyAndItsFutureEntries() throws {
    _ = try h.enqueue(h.dataRaw(id: "cap", key: "capture")).get()
    _ = try h.enqueue(h.dataRaw(id: "note", key: "fieldNote")).get()
    let capTask = try XCTUnwrap(liveTask("cap"))
    h.sink.states = []
    h.pause(keys: ["capture"])
    XCTAssertTrue(capTask.cancelled)
    XCTAssertEqual(h.map.meta(forKey: capTask.key)?.purpose, .pause)
    XCTAssertEqual(h.entry("cap")?.state, .paused)
    XCTAssertEqual(h.entry("note")?.state, .running)
    XCTAssertEqual(h.sink.states.map { $0["id"] as? String }, ["cap"], "one state event, for the paused row")
    h.deliverCancel(capTask)
    XCTAssertTrue(h.sink.settled.isEmpty)
    XCTAssertTrue(h.sink.attempts.isEmpty)

    _ = try h.enqueue(h.dataRaw(id: "cap2", key: "capture")).get()
    XCTAssertEqual(h.entry("cap2")?.state, .paused, "a future entry of the key starts paused")
    XCTAssertNil(liveTask("cap2"))
    _ = try h.enqueue(h.dataRaw(id: "note2", key: "fieldNote")).get()
    XCTAssertNotNil(liveTask("note2"))

    h.sink.states = []
    h.resume(keys: ["capture"])
    XCTAssertEqual(h.entry("cap")?.state, .running)
    XCTAssertEqual(h.entry("cap2")?.state, .running)
    XCTAssertEqual(h.entry("cap")?.attempts, 2)
    XCTAssertEqual(Set(h.sink.states.compactMap { $0["id"] as? String }), ["cap", "cap2"])
  }

  func testAKeyResumeKeepsEntriesTheGlobalGatePauses() throws {
    _ = try h.enqueue(h.dataRaw(id: "cap", key: "capture")).get()
    _ = try h.enqueue(h.dataRaw(id: "note", key: "fieldNote")).get()
    h.pause(keys: ["capture"])
    h.pause()
    h.sink.states = []
    h.resume(keys: ["capture"])
    XCTAssertEqual(h.entry("cap")?.state, .paused, "the global gate still pauses it")
    XCTAssertTrue(h.sink.states.isEmpty)
    XCTAssertTrue(h.transport.live.isEmpty)
    h.resume()
    XCTAssertEqual(h.entry("cap")?.state, .running)
    XCTAssertEqual(h.entry("note")?.state, .running)
  }

  func testAGlobalResumeKeepsEntriesAKeyPauses() throws {
    _ = try h.enqueue(h.dataRaw(id: "cap", key: "capture")).get()
    _ = try h.enqueue(h.dataRaw(id: "note", key: "fieldNote")).get()
    h.pause()
    h.pause(keys: ["capture"])
    h.resume()
    XCTAssertEqual(h.entry("cap")?.state, .paused, "the key still pauses it")
    XCTAssertEqual(h.entry("note")?.state, .running)
    XCTAssertNil(liveTask("cap"))
  }

  func testPausedKeysSurviveRelaunch() throws {
    h.pause(keys: ["capture"])
    XCTAssertEqual(h.store.loadSettings().pausedKeys, ["capture"])
    h.relaunch()
    h.boot()
    _ = try h.enqueue(h.dataRaw(id: "cap", key: "capture")).get()
    _ = try h.enqueue(h.dataRaw(id: "note", key: "fieldNote")).get()
    XCTAssertEqual(h.entry("cap")?.state, .paused)
    XCTAssertEqual(h.entry("note")?.state, .running)
  }

  func testEmptyKeysChangeNothing() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.pause(keys: [])
    XCTAssertEqual(h.entry("a")?.state, .running, "an empty list never means the whole queue")
    XCTAssertEqual(h.store.loadSettings(), QueueSettings())
  }

  func testKeysThatAreNotAStringListReject() throws {
    var code: String?
    h.coordinator.pause(["keys": "capture"], resolve: { XCTFail("resolved") }, reject: { c, _ in code = c })
    h.drain()
    XCTAssertEqual(code, "E_INVALID")
    XCTAssertEqual(h.store.loadSettings(), QueueSettings())
  }

  func testAKeyPausedEntryPastExpiresAtIsSentAtItsResume() throws {
    _ = try h.enqueue(h.dataRaw(id: "cap", key: "capture", extra: ["expiresAt": h.clock + 60_000])).get()
    h.pause(keys: ["capture"])
    h.advance(60_200)
    XCTAssertEqual(h.entry("cap")?.state, .paused)
    h.resume(keys: ["capture"])
    XCTAssertEqual(h.entry("cap")?.state, .running)
    XCTAssertEqual(h.transport.live.count, 1)
  }

  func testKeyPauseKeepsAuthParkingAcrossResume() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", key: "capture")).get()
    h.complete(try XCTUnwrap(liveTask("a")), status: 403)
    h.pause(keys: ["capture"])
    XCTAssertEqual(h.entry("a")?.state, .paused)
    h.resume(keys: ["capture"])
    XCTAssertEqual(h.entry("a")?.state, .awaitingAuth)
    XCTAssertTrue(h.transport.live.isEmpty)
  }

  func testSameIdEnqueueUnderAPausedKeyPausesTheEntry() throws {
    h.pause(keys: ["capture"])
    _ = try h.enqueue(h.dataRaw(id: "a", key: "fieldNote")).get()
    let task = try XCTUnwrap(liveTask("a"))
    _ = try h.enqueue(h.dataRaw(id: "a", key: "capture")).get()
    XCTAssertTrue(task.cancelled)
    XCTAssertEqual(h.entry("a")?.state, .paused)
    _ = try h.enqueue(h.dataRaw(id: "a", key: "fieldNote")).get()
    XCTAssertEqual(h.entry("a")?.state, .running, "back under a key nothing pauses")
    XCTAssertNotNil(liveTask("a"))
  }

  func testSameIdEnqueueOffAPausedKeyLeavesAuthParking() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", key: "capture")).get()
    h.complete(try XCTUnwrap(liveTask("a")), status: 403)
    h.pause(keys: ["capture"])
    XCTAssertEqual(h.entry("a")?.state, .paused)
    XCTAssertEqual(h.entry("a")?.authParked, true)
    _ = try h.enqueue(h.dataRaw(id: "a", key: "fieldNote")).get()
    XCTAssertEqual(h.entry("a")?.state, .running, "the fresh headers are tried, not parked")
    XCTAssertEqual(h.entry("a")?.authParked, false)
    XCTAssertEqual(h.store.load("a")?.authParked, false)
    XCTAssertNotNil(liveTask("a"))
  }

  func testSameIdEnqueueOnAGloballyPausedParkedEntryResumesToQueued() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(try XCTUnwrap(liveTask("a")), status: 401)
    h.pause()
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    XCTAssertEqual(h.entry("a")?.state, .paused, "the gate still pauses it")
    XCTAssertNil(liveTask("a"))
    h.resume()
    XCTAssertEqual(h.entry("a")?.state, .running, "the fresh headers are tried at the resume")
    XCTAssertNotNil(liveTask("a"))
  }

  func testRelaunchMatchesRowsThatAPauseDidNotReach() throws {
    _ = try h.enqueue(h.dataRaw(id: "cap", key: "capture")).get()
    let task = try XCTUnwrap(liveTask("cap"))
    // A crash after the settings save, before the entry save.
    var s = h.store.loadSettings()
    s.pausedKeys = ["capture"]
    try h.store.saveSettings(s)
    h.relaunch()
    h.boot()
    XCTAssertEqual(h.entry("cap")?.state, .paused)
    XCTAssertTrue(task.cancelled)
    XCTAssertTrue(h.transport.live.isEmpty)
  }

  // MARK: - Write-ahead failures

  func testFailedAttemptSaveCreatesNoTaskAndIssuesAfterABackoff() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    let dir = h.store.dir("a")
    setReadOnly(dir, true)
    defer { setReadOnly(dir, false) }
    let created = h.transport.created.count
    h.complete(onlyTask(), status: 503)
    XCTAssertEqual(h.transport.created.count, created, "no task without the saved attempt")
    XCTAssertEqual(h.entry("a")?.state, .queued)
    XCTAssertEqual(h.entry("a")?.attempts, 1, "the index matches the disk")
    XCTAssertEqual(h.store.load("a")?.attempts, 1)
    setReadOnly(dir, false)
    h.advance(1_000)
    let retry = onlyTask()
    XCTAssertEqual(h.store.load("a")?.attempts, 2)
    XCTAssertEqual(h.store.load("a")?.lastRequestId, retry.header("X-Request-Id"))
  }

  // MARK: - Outcomes whose journal file is missing

  func testFailedJournalWriteStillEmitsAndTheAckForgets() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    setReadOnly(h.journal.root, true)
    defer { setReadOnly(h.journal.root, false) }
    h.complete(onlyTask())
    let settled = try XCTUnwrap(h.sink.settled.last)
    let eventId = try XCTUnwrap(settled["eventId"] as? String)
    XCTAssertNil(h.journal.load(eventId))
    XCTAssertEqual(settled["deliveries"] as? Int, 1)
    XCTAssertEqual(h.unacknowledged().first?["eventId"] as? String, eventId, "kept in memory")
    h.ack([eventId])
    XCTAssertNil(h.row("a"))
    XCTAssertFalse(FileIO.exists(h.store.dir("a")))
  }

  func testFailedJournalWriteIsRetriedUntilItLands() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    setReadOnly(h.journal.root, true)
    h.complete(onlyTask())
    let eventId = try XCTUnwrap(h.sink.settled.last?["eventId"] as? String)
    h.advance(Double(QueueCoordinator.journalRetryMs)) // still read-only: waits twice as long
    XCTAssertNil(h.journal.load(eventId))
    setReadOnly(h.journal.root, false)
    h.advance(Double(QueueCoordinator.journalRetryMs * 2))
    XCTAssertEqual(h.journal.load(eventId)?.deliveries, 1)
    XCTAssertTrue(h.coordinator.pendingJournal.isEmpty)
  }

  func testRelaunchForgetsSettledRowsWhoseOutcomeFileIsGone() throws {
    _ = try h.enqueue(h.dataRaw(id: "done")).get()
    h.complete(onlyTask())
    _ = try h.enqueue(h.dataRaw(id: "gone")).get()
    h.cancel("gone")
    _ = try h.enqueue(h.dataRaw(id: "bad")).get()
    h.complete(h.transport.live.last!, status: 400)
    // A crash between the ack's delete and the forget, for each row.
    h.journal.ack(h.sink.settled.compactMap { $0["eventId"] as? String })
    h.relaunch()
    h.boot()
    XCTAssertNil(h.row("done"))
    XCTAssertFalse(FileIO.exists(h.store.dir("done")), "its bytes go too")
    XCTAssertNil(h.row("gone"))
    XCTAssertEqual(h.row("bad")?["state"] as? String, "error", "an error row stays until cancel()")
  }

  func testAckOfAPrunedEventStillForgetsTheRow() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    h.complete(onlyTask())
    let eventId = try XCTUnwrap(h.sink.settled.last?["eventId"] as? String)
    h.journal.ack([eventId]) // the file is gone, as a prune would leave it
    h.ack([eventId])
    XCTAssertNil(h.row("a"))
  }

  func testInvalidInputRejectsInvalidAndStoresNothing() {
    for d: [String: Any] in [
      ["url": "ftp://a.test/x"],
      ["url": "https://a.test/x", "headers": ["Authorization": "t\r\nX: 1"]],
      ["url": "https://a.test/x", "method": "GET", "dataJson": "{}"],
    ] {
      guard case .failure(let e) = h.enqueue(h.raw(id: "bad", descriptor: d)) else { return XCTFail("\(d)") }
      XCTAssertEqual(e.code, "E_INVALID")
    }
    XCTAssertNil(h.row("bad"))
    XCTAssertFalse(FileIO.exists(h.store.dir("bad")))
  }

  func testUpdateHeadersRejectsALineBreakAndChangesNothing() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", headers: ["Authorization": "old"])).get()
    var code: String?
    h.coordinator.updateHeaders(["Authorization": "new\r\n"], resolve: {}, reject: { c, _ in code = c })
    h.drain()
    XCTAssertEqual(code, "E_INVALID")
    XCTAssertEqual(h.entry("a")?.headers["Authorization"], "old")
    XCTAssertEqual(h.coordinator.settings.headerGeneration, 0)
  }

  func testNullValuedKeysSurviveOnTheBodyTheRowAndTheOutcome() throws {
    _ = try h.enqueue(h.raw(id: "a", vars: ["status": NSNull(), "n": 1], descriptor: [
      "url": "https://api.test/x", "dataJson": #"{"status":null}"#])).get()
    let task = onlyTask()
    XCTAssertEqual(try String(contentsOf: task.file!), #"{"status":null}"#)
    let vars = try XCTUnwrap(h.row("a")?["vars"] as? [String: Any])
    XCTAssertTrue(vars["status"] is NSNull, "the key is there, as JS null")
    h.complete(task)
    let settledVars = try XCTUnwrap(h.sink.settled.last?["vars"] as? [String: Any])
    XCTAssertTrue(settledVars["status"] is NSNull)
    XCTAssertEqual(settledVars["n"] as? Int, 1)
  }

  func testDataNullSendsTheJSONNullBody() throws {
    _ = try h.enqueue(h.dataRaw(id: "a", data: NSNull())).get()
    let task = onlyTask()
    XCTAssertEqual(try String(contentsOf: task.file!), "null")
    XCTAssertEqual(task.header("Content-Type"), "application/json")
  }

  func testRowsCarryLiveBytesAndAFailureKeepsThem() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    let task = onlyTask()
    h.coordinator.taskProgress(key: task.key, description: task.taskDescription, sent: 3, expected: 7)
    h.drain()
    XCTAssertEqual(h.row("a")?["bytesSent"] as? Int64, 3)
    XCTAssertEqual(h.store.load("a")?.bytesSent, 0, "progress is memory only")
    h.complete(task, status: 503)
    XCTAssertEqual(h.row("a")?["bytesSent"] as? Int64, 0, "a new attempt starts from 0")
    let retry = onlyTask()
    h.coordinator.taskProgress(key: retry.key, description: retry.taskDescription, sent: 5, expected: 7)
    h.drain()
    h.complete(retry, status: 400)
    XCTAssertEqual(h.sink.settled.last?["bytesSent"] as? Int64, 5, "the failed attempt's live bytes")
  }

  // MARK: - Rows  // MARK: - Rows

  func testGetRequestsRows() throws {
    _ = try h.enqueue(h.dataRaw(id: "a")).get()
    let row = try XCTUnwrap(h.row("a"))
    XCTAssertEqual(row["key"] as? String, "k")
    XCTAssertEqual(row["state"] as? String, "running")
    XCTAssertEqual(row["attempts"] as? Int, 1)
    XCTAssertNil(row["nextAttemptAt"])
    XCTAssertEqual((row["vars"] as? [String: Int])?["n"], 1)
    XCTAssertEqual(row["totalBytes"] as? Int64, 7)
  }
}
