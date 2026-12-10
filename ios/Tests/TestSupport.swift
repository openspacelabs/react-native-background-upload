import Foundation
import XCTest
@testable import RNBGUCore

func makeTempDir(_ name: String = #function) -> URL {
  let dir = FileManager.default.temporaryDirectory
    .appendingPathComponent("rnbgu-tests", isDirectory: true)
    .appendingPathComponent(UUID().uuidString, isDirectory: true)
  try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  return dir
}

func setReadOnly(_ dir: URL, _ readOnly: Bool) {
  try! FileManager.default.setAttributes([.posixPermissions: readOnly ? 0o555 : 0o755], ofItemAtPath: dir.path)
}

func jsonText(_ value: Any) -> String {
  String(data: try! JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]),
         encoding: .utf8)!
}

enum V9Journal {
  static func completed(eventId: String, id: String, timestamp: Int) -> String {
    #"{"eventId":"\#(eventId)","id":"\#(id)","type":"completed","timestamp":\#(timestamp),"#
      + #""responseCode":200,"responseBody":"{\"ok\":true}","responseHeaders":{"Content-Type":"application\/json"}}"#
  }

  static func error(eventId: String, id: String, timestamp: Int) -> String {
    #"{"eventId":"\#(eventId)","id":"\#(id)","type":"error","timestamp":\#(timestamp),"responseCode":404,"#
      + #""responseBody":"NoSuchUpload","error":"HTTP 404","errorKind":"http","partIndex":2}"#
  }

  static func cancelled(eventId: String, id: String, timestamp: Int) -> String {
    #"{"eventId":"\#(eventId)","id":"\#(id)","type":"cancelled","timestamp":\#(timestamp),"cancelReason":"user"}"#
  }

  static func write(_ json: String, eventId: String, into journalRoot: URL) {
    writeFile(journalRoot.appendingPathComponent(eventId + ".json"), json)
  }
}

func writeFile(_ url: URL, _ text: String) {
  try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
  try! Data(text.utf8).write(to: url)
}

func writeFile(_ url: URL, bytes: Int) {
  try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
  try! Data((0..<bytes).map { UInt8($0 % 251) }).write(to: url)
}

final class FakeTask: UploadTask {
  let key: String
  var taskDescription: String?
  var isLive = true
  var bytesSent: Int64 = 0
  var hasResponse = false
  private(set) var cancelled = false
  private(set) var resumed = false
  var onResume: ((FakeTask) -> Void)?
  let request: URLRequest
  let file: URL?
  let beginAt: Date?
  let wifiOnly: Bool

  init(key: String, description: String?, request: URLRequest = URLRequest(url: URL(string: "https://x.test")!),
       file: URL? = nil, beginAt: Date? = nil, wifiOnly: Bool = false) {
    self.key = key
    taskDescription = description
    self.request = request
    self.file = file
    self.beginAt = beginAt
    self.wifiOnly = wifiOnly
  }

  func cancel() {
    cancelled = true
    isLive = false
  }

  func resume() {
    resumed = true
    onResume?(self)
  }

  func header(_ name: String) -> String? { request.value(forHTTPHeaderField: name) }
}

final class FakeTransport: Transport {
  var daemonTasks: [FakeTask] = []
  private(set) var created: [FakeTask] = []
  private static var next = 1
  var deferAllTasks = false
  private var pendingAllTasks: (() -> Void)?

  var failUpload: ((URL) -> Error?)?
  var onResume: ((FakeTask) -> Void)?

  func upload(_ request: URLRequest, fromFile file: URL, wifiOnly: Bool, description: String,
              beginAt: Date?) throws -> UploadTask {
    if let error = failUpload?(file) { throw error }
    let task = FakeTask(key: "\(wifiOnly ? "wifi" : "any"):\(Self.next)", description: description,
                        request: request, file: file, beginAt: beginAt, wifiOnly: wifiOnly)
    Self.next += 1
    task.onResume = { [weak self] in self?.onResume?($0) }
    created.append(task)
    return task
  }

  func allTasks(_ completion: @escaping ([UploadTask]) -> Void) {
    let answer = { completion(self.daemonTasks + self.created) }
    if deferAllTasks { pendingAllTasks = answer } else { answer() }
  }

  func releaseAllTasks() {
    let answer = pendingAllTasks
    pendingAllTasks = nil
    answer?()
  }

  var live: [FakeTask] { created.filter(\.isLive) }
}

final class FakeSink: EventSink {
  var states: [[String: Any]] = []
  var progress: [[String: Any]] = []
  var attempts: [[String: Any]] = []
  var settled: [[String: Any]] = []

  func emitState(_ body: [String: Any]) { states.append(body) }
  func emitProgress(_ body: [String: Any]) { progress.append(body) }
  func emitAttempt(_ body: [String: Any]) { attempts.append(body) }
  func emitSettled(_ body: [String: Any]) { settled.append(body) }
  var listening = true
  func canDeliver() -> Bool { listening }
  func listenerReady() { listening = true }

  var stateNames: [String] { states.compactMap { $0["state"] as? String } }
}

final class Harness {
  let root: URL
  let store: QueueStore
  let journal: EventJournal
  let taskMap: TaskMap
  let transport = FakeTransport()
  let sink = FakeSink()
  var clock: Double = 1_700_000_000_000
  var timers: [(delayMs: Int, block: () -> Void)] = []
  private(set) var coordinator: QueueCoordinator!
  let queue = DispatchQueue(label: "test.queue")
  var sliceBytes: Int64? {
    didSet { applySliceHooks() }
  }
  var holdSlices = false {
    didSet { applySliceHooks() }
  }
  private(set) var heldSlices: [() -> Void] = []

  init(root: URL = makeTempDir()) {
    self.root = root
    store = QueueStore(root: root.appendingPathComponent("queue"))
    journal = EventJournal(root: root.appendingPathComponent("events"))
    taskMap = TaskMap(fileURL: root.appendingPathComponent("taskmap.json"))
    relaunch()
  }

  func relaunch(daemonTasks: [FakeTask] = []) {
    transport.daemonTasks = daemonTasks
    timers = []
    coordinator = QueueCoordinator(
      store: store, journal: journal, taskMap: TaskMap(fileURL: taskMap.fileURL),
      transport: transport, sink: sink, queue: queue, now: { [unowned self] in self.clock },
      random: { 0.5 }, schedule: { [unowned self] ms, block in self.timers.append((ms, block)) })
    heldSlices = []
    applySliceHooks()
  }

  private func applySliceHooks() {
    guard let coordinator else { return }
    if let sliceBytes { coordinator.chunked.sliceBytes = sliceBytes }
    coordinator.chunked.dispatchSlice = holdSlices ? { [unowned self] in self.heldSlices.append($0) } : nil
  }

  @discardableResult
  func runHeldSlice() -> Bool {
    guard !heldSlices.isEmpty else { return false }
    let block = heldSlices.removeFirst()
    queue.sync { block() }
    return true
  }

  func runHeldSlices() {
    while runHeldSlice() {}
  }

  func requeueHeldSlices() {
    let blocks = heldSlices
    heldSlices = []
    blocks.forEach { queue.async(execute: $0) }
  }

  var map: TaskMap { coordinator.taskMap }

  func boot() {
    coordinator.reconcileAll {}
    drain()
    drain()
  }

  func drain() { queue.sync {} }

  func drainAll() {
    repeat { drain() } while queue.sync { !coordinator.chunked.queuedSlices.isEmpty }
  }

  func advance(_ ms: Double) {
    clock += ms
    let due = timers
    timers = []
    for t in due {
      if Double(t.delayMs) <= ms { queue.sync { t.block() } } else { timers.append((t.delayMs - Int(ms), t.block)) }
    }
  }

  @discardableResult
  func enqueue(_ raw: [String: Any]) -> Result<String, EnqueueError> {
    var result: Result<String, EnqueueError>?
    coordinator.enqueue(raw, resolve: { result = .success($0) },
                        reject: { result = .failure(EnqueueError(code: $0, message: $1)) })
    drain()
    return result!
  }

  @discardableResult
  func cancel(_ id: String) -> EnqueueError? {
    var rejected: EnqueueError?
    coordinator.cancel(id, resolve: {}, reject: { rejected = EnqueueError(code: $0, message: $1) })
    drain()
    return rejected
  }

  func ack(_ eventIds: [String]) {
    coordinator.ack(eventIds) {}
    drain()
  }

  func pause(keys: [String]? = nil) {
    coordinator.pause(keys.map { ["keys": $0] } ?? [:], resolve: {},
                      reject: { _, _ in XCTFail("pause rejected") })
    drain()
  }

  func resume(keys: [String]? = nil) {
    coordinator.resume(keys.map { ["keys": $0] } ?? [:], resolve: {},
                       reject: { _, _ in XCTFail("resume rejected") })
    drain()
  }

  func updateHeaders(_ patch: [String: Any]) {
    coordinator.updateHeaders(patch, resolve: {}, reject: { _, _ in XCTFail("updateHeaders rejected") })
    drain()
  }

  func becomeActive() {
    coordinator.appBecameActive()
    drain()
  }

  func resignActive() {
    coordinator.appResignedActive()
  }

  func setWifiOnly(_ on: Bool) {
    coordinator.setWifiOnly(on, resolve: {}, reject: { _, _ in XCTFail("setWifiOnly rejected") })
    drain()
  }

  func takeDiagnostics() -> [[String: Any]] {
    let done = DispatchSemaphore(value: 0)
    var out: [[String: Any]] = []
    coordinator.takeDiagnostics {
      out = $0
      done.signal()
    }
    done.wait()
    return out
  }

  func unacknowledged() -> [[String: Any]] {
    var out: [[String: Any]] = []
    coordinator.unacknowledgedEvents { out = $0 }
    drain()
    return out
  }

  func complete(_ task: FakeTask, status: Int? = 200, body: String = "", headers: [String: String] = [:],
                error: NSError? = nil) {
    task.isLive = false
    coordinator.taskCompleted(TaskCompletion(
      key: task.key, description: task.taskDescription, url: task.request.url?.absoluteString,
      statusCode: error == nil ? status : nil, headers: headers, body: error == nil ? body : nil,
      bodyTruncated: false, error: error, bytesSent: task.bytesSent))
  }

  func deliverCancel(_ task: FakeTask) {
    complete(task, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
  }

  func entry(_ id: String) -> QueueEntry? { coordinator.index.entry(id) }

  func storeExpiresAt(_ id: String, _ value: Double) {
    queue.sync {
      guard var e = coordinator.index.entry(id) else { return XCTFail("no entry \(id)") }
      e.expiresAt = value
      do { try store.save(e) } catch { XCTFail("cannot save \(id): \(error)") }
      coordinator.index.upsert(e)
    }
  }
  func row(_ id: String) -> [String: Any]? { coordinator.rows().first { $0["id"] as? String == id } }

  func raw(id: String, key: String = "k", vars: Any = ["n": 1], descriptor: [String: Any]) -> [String: Any] {
    ["id": id, "key": key, "varsJson": jsonText(vars), "descriptor": descriptor]
  }

  func dataRaw(id: String, key: String = "k", data: Any = ["x": 1], url: String = "https://api.test/x",
               headers: [String: Any] = [:], extra: [String: Any] = [:]) -> [String: Any] {
    var d: [String: Any] = ["url": url, "dataJson": jsonText(data), "headers": headers]
    for (k, v) in extra { d[k] = v }
    return raw(id: id, key: key, descriptor: d)
  }

  func chunkedRaw(id: String, key: String = "k", size: Int = 30, parts: Int = 3, source: URL? = nil,
                  urlPrefix: String = "https://s3.test/part", extra: [String: Any] = [:]) -> [String: Any] {
    let file = source ?? root.appendingPathComponent("src-\(UUID().uuidString)")
    if source == nil { writeFile(file, bytes: size) }
    let step = size / parts
    let list: [[String: Any]] = (0..<parts).map { i in
      let start = i * step
      let end = i == parts - 1 ? size : start + step
      return ["url": "\(urlPrefix)\(i + 1)", "headers": ["Content-Range": "\(start)-\(end - 1)/\(size)"],
              "range": ["start": start, "end": end]]
    }
    var d: [String: Any] = ["file": file.path, "parts": list, "method": "PUT",
                            "headers": ["Content-Type": "video/mp4"]]
    for (k, v) in extra { d[k] = v }
    return raw(id: id, key: key, descriptor: d)
  }
}
