import Foundation

struct EnqueueError: Error {
  let code: String
  let message: String

  static func storage(_ message: String) -> EnqueueError { EnqueueError(code: "E_STORAGE", message: message) }
  static func invalid(_ message: String) -> EnqueueError { EnqueueError(code: "E_INVALID", message: message) }
  static func running(_ id: String) -> EnqueueError {
    EnqueueError(code: "E_RUNNING", message: "enqueue: '\(id)' is running; a different body is accepted once it stops")
  }
  static func fileMissing(_ path: String) -> EnqueueError {
    EnqueueError(code: "E_FILE_MISSING", message: "enqueue: file does not exist: \(path)")
  }
}

enum Outcome {
  case completed(RawResponseRecord)
  case error(OutcomeErrorRecord)
  case cancelled(reason: String)

  static func fileError(_ message: String, partIndex: Int? = nil) -> Outcome {
    .error(OutcomeErrorRecord(errorKind: "file", message: message, partIndex: partIndex))
  }
}

final class AppActivity {
  private let lock = NSLock()
  private var active = false

  var isActive: Bool {
    get { lock.lock(); defer { lock.unlock() }; return active }
    set { lock.lock(); active = newValue; lock.unlock() }
  }
}

final class QueueCoordinator {
  static let queueLabel = "ai.openspace.rnbgupload.queue"
  static let replaceDelayMs = 2_000

  let queue: DispatchQueue
  let store: QueueStore
  let journal: EventJournal
  let taskMap: TaskMap
  let transport: Transport
  weak var sink: EventSink?
  let index = RequestIndex()
  let throttle = ProgressThrottle()
  let activity = AppActivity()

  let now: () -> Double
  let random: () -> Double
  let schedule: (_ delayMs: Int, _ block: @escaping () -> Void) -> Void

  var settings: QueueSettings
  var settingsBehind = false
  var ready = false
  var liveTasks: [String: (id: String, task: UploadTask)] = [:]
  var attemptStarts: [String: Double] = [:]
  var replaceGeneration = 0
  var graces: [String: Grace] = [:]
  var afterGrace: [() -> Void] = []
  var wakeTimeRemaining: (() -> TimeInterval)?
  static let wakeReserveSeconds: TimeInterval = 5
  var pendingJournal: [String: JournaledEvent] = [:]
  lazy var chunked = ChunkedCoordinator(self)
  let diagnostics: DiagnosticLog

  init(store: QueueStore, journal: EventJournal, taskMap: TaskMap, transport: Transport,
       sink: EventSink?, queue: DispatchQueue = DispatchQueue(label: QueueCoordinator.queueLabel),
       now: @escaping () -> Double = { Date().timeIntervalSince1970 * 1000 },
       random: @escaping () -> Double = { Double.random(in: 0..<1) },
       schedule: ((Int, @escaping () -> Void) -> Void)? = nil) {
    self.queue = queue
    self.store = store
    self.journal = journal
    self.taskMap = taskMap
    self.transport = transport
    self.sink = sink
    self.now = now
    diagnostics = DiagnosticLog(clock: now)
    self.random = random
    self.schedule = schedule ?? { ms, block in
      queue.asyncAfter(deadline: .now() + .milliseconds(ms), execute: block)
    }
    settings = store.loadSettings()
    store.promoteInterruptedSaves()
    finishSetAsideForgets()
    index.load(store.all())
    importLegacyIfNeeded()
    settings.headerGeneration = max(settings.headerGeneration,
                                    index.entries().map(\.headerGeneration).max() ?? 0,
                                    taskMap.maxHeaderGeneration() ?? 0)
    recordBootSnapshot()
  }

  private func recordBootSnapshot() {
    let legacyIds = index.entries().filter(\.legacy).map(\.id)
    let store = self.store
    let log = diagnostics
    let queue = self.queue
    let at = now()
    log.perform {
      let (found, warnings) = store.countLeftovers(legacyIds: legacyIds)
      for w in warnings { log.warn(w.message, error: w.error, at: at) }
      var orphans = found.orphans
      if !found.orphanDirs.isEmpty {
        let removed = queue.sync { store.removeOrphans(found.orphanDirs, now: at) }
        for w in removed.warnings { log.warn(w.message, error: w.error, at: at) }
        orphans = orphans.afterCleanup(removedDirs: removed.removedDirs, removedBytes: removed.removedBytes)
      }
      log.info(DiagnosticLog.bootMessage,
               data: ["v9Leftovers": found.v9.dictionary, "orphans": orphans.dictionary], at: at)
    }
  }

  func takeDiagnostics(_ completion: @escaping ([[String: Any]]) -> Void) {
    diagnostics.take(completion)
  }

  func configure(_ options: [String: Any]) {
    queue.async {
      var next = self.settings
      next.apply(configure: options)
      guard next != self.settings else { return self.retrySettingsSave() }
      self.applySettings(next)
    }
  }

  func enqueue(_ raw: [String: Any], resolve: @escaping (String) -> Void,
               reject: @escaping (String, String) -> Void) {
    queue.async {
      let result: (id: String, issue: Bool)
      do {
        result = try self.enqueueLocked(raw)
      } catch let e as EnqueueError {
        reject(e.code, e.message)
        return
      } catch {
        reject("E_STORAGE", error.localizedDescription + FileIO.cause(error, description: false))
        return
      }
      resolve(result.id)
      if result.issue { self.issue(result.id) }
    }
  }

  func pause(_ scope: [String: Any], resolve: @escaping () -> Void,
             reject: @escaping (String, String) -> Void) {
    changeGate(scope, method: "pause", resolve: resolve, reject: reject) { next, keys in
      if let keys { next.pausedKeys.formUnion(keys) } else { next.paused = true }
    }
  }

  func resume(_ scope: [String: Any], resolve: @escaping () -> Void,
              reject: @escaping (String, String) -> Void) {
    changeGate(scope, method: "resume", resolve: resolve, reject: reject) { next, keys in
      if let keys { next.pausedKeys.subtract(keys) } else { next.paused = false }
    }
  }

  private func changeGate(_ scope: [String: Any], method: String, resolve: @escaping () -> Void,
                          reject: @escaping (String, String) -> Void,
                          change: @escaping (inout QueueSettings, Set<String>?) -> Void) {
    queue.async {
      var keys: Set<String>?
      if let raw = scope["keys"], !(raw is NSNull) {
        guard let list = raw as? [String] else {
          reject("E_INVALID", "\(method): 'keys' must be a list of strings")
          return
        }
        keys = Set(list)
      }
      var next = self.settings
      change(&next, keys)
      if next != self.settings { self.applySettings(next) } else { self.retrySettingsSave() }
      self.applyPauseGates()
      resolve()
    }
  }

  func applyPauseGates() {
    for e in index.entries() { applyPauseGate(e) }
  }

  func applyPauseGate(_ e: QueueEntry) {
    guard e.isLive, !e.legacy else { return }
    let gated = settings.isPaused(e.key)
    if gated, e.state != .paused {
      cancelTasks(e.id, purpose: .pause)
      chunked.stop(e.id)
      var n = e
      n.state = .paused
      n.nextAttemptAt = nil
      commit(n)
    } else if !gated, e.state == .paused {
      var n = e
      n.state = e.authParked ? .awaitingAuth : .queued
      commit(n)
      if n.state == .queued { issue(n.id) }
    }
  }

  func cancel(_ id: String, resolve: @escaping () -> Void, reject: @escaping (String, String) -> Void) {
    queue.async {
      guard let e = self.index.entry(id) else {
        if let error = self.store.removeUnowned(id) {
          self.diagnostics.warn("could not delete the unowned files of '\(id)'", error: error)
        }
        return resolve()
      }
      if e.isLive && !e.legacy {
        do {
          try self.settle(id, .cancelled(reason: "user"), requireJournal: true)
        } catch {
          return reject("E_STORAGE", "cancel: cannot journal the outcome of '\(id)'; nothing changed"
                          + FileIO.cause(error))
        }
      } else {
        do {
          try self.forgetWithEvents(id)
        } catch {
          return reject("E_STORAGE", "cancel: cannot delete '\(id)': \(error.localizedDescription)"
                          + FileIO.cause(error, description: false))
        }
      }
      resolve()
    }
  }

  func setWifiOnly(_ enabled: Bool, resolve: @escaping () -> Void,
                   reject: @escaping (String, String) -> Void) {
    queue.async {
      guard self.settings.wifiOnly != enabled else {
        self.retrySettingsSave()
        return resolve()
      }
      var next = self.settings
      next.wifiOnly = enabled
      self.applySettings(next)
      if self.ready {
        for e in self.index.entries() where e.state == .queued && !e.isChunked && !e.legacy
          && e.wifiOnly == nil {
          let remaining = e.nextAttemptAt.map { Int($0 - self.now()) }
          self.cancelTasks(e.id, purpose: .superseded)
          self.issue(e.id, delayMs: remaining.flatMap { $0 > 0 ? $0 : nil }, advanceAttempt: false)
        }
      }
      resolve()
    }
  }

  func updateHeaders(_ patch: [String: Any], resolve: @escaping () -> Void,
                     reject: @escaping (String, String) -> Void) {
    queue.async {
      let headers: [String: String]
      do {
        headers = try EnqueueParser.headers(patch, field: "patch")
      } catch {
        reject("E_INVALID", "updateHeaders: \(error.localizedDescription)")
        return
      }
      var next = self.settings
      next.headerGeneration += 1
      self.applySettings(next)
      for e in self.index.entries() where !e.legacy {
        var n = e
        n.headers = HeaderMerge.merge(e.headers, headers)
        for i in n.parts.indices {
          n.parts[i].headers = HeaderMerge.replaceExisting(n.parts[i].headers, headers)
        }
        n.headerGeneration = self.settings.headerGeneration
        if n.state == .awaitingAuth {
          n.authParked = false
          n.state = self.settings.isPaused(n.key) ? .paused : .queued
          self.commit(n)
          self.issue(n.id)
        } else {
          n.authParked = false
          self.commit(n, emit: false)
        }
      }
      resolve()
    }
  }

  func appBecameActive() {
    activity.isActive = true
    queue.async {
      self.retrySettingsSave()
      self.scheduleReplace()
    }
  }

  func scheduleReplace() {
    guard activity.isActive else { return }
    replaceGeneration += 1
    let generation = replaceGeneration
    schedule(Self.replaceDelayMs) { [weak self] in
      guard let self, generation == self.replaceGeneration else { return }
      self.replaceBackgroundTasks()
    }
  }

  func appResignedActive() {
    activity.isActive = false
    queue.async { self.retrySettingsSave() }
  }

  func replaceBackgroundTasks() {
    guard ready, activity.isActive else { return }
    var parts: [String: [ChunkedCoordinator.Replaced]] = [:]
    for (key, owner) in liveTasks {
      let meta = taskMap.meta(forKey: key)
      guard meta?.foreground != true, meta?.purpose != .superseded, owner.task.isLive,
            owner.task.bytesSent == 0, !owner.task.hasResponse,
            let resolved = TaskOwner.resolve(description: owner.task.taskDescription, meta: meta) else { continue }
      switch resolved {
      case .part(let id, let part, let incarnation):
        parts[id, default: []].append(.init(part: part, incarnation: incarnation, key: key))
      case .request(let id, let generation, let attempt, let incarnation):
        replaceRequestTask(id, generation: generation, attempt: attempt, incarnation: incarnation, key: key)
      }
    }
    for (id, replaced) in parts {
      chunked.replace(id, replaced.sorted { $0.part < $1.part })
    }
  }

  private func replaceRequestTask(_ id: String, generation: Int, attempt: Int, incarnation: String?,
                                  key: String) {
    guard var e = index.entry(id), !e.legacy, !e.isChunked, e.ownsSimpleTask(incarnation: incarnation),
          e.generation == generation,
          e.attempts == attempt, e.state == .queued || e.state == .running, e.totalBytes > 0,
          !settings.isPaused(e.key) else { return }
    let remaining = e.nextAttemptAt.map { Int($0 - now()) }.flatMap { $0 > 0 ? $0 : nil }
    cancelTask(key, purpose: .superseded)
    e.state = .queued
    index.upsert(e)
    issue(id, delayMs: remaining, replacing: true)
  }

  func rows() -> [[String: Any]] {
    index.rows()
  }

  func unacknowledgedEvents(resolve: @escaping ([[String: Any]]) -> Void) {
    queue.async {
      self.sink?.listenerReady()
      resolve(self.unacknowledgedLocked().map(\.bridged))
    }
  }

  func ack(_ eventIds: [String], resolve: @escaping () -> Void) {
    queue.async {
      for eventId in eventIds { self.ackLocked(eventId) }
      resolve()
    }
  }

  @discardableResult
  func commit(_ entry: QueueEntry, emit: Bool = true) -> Bool {
    let (e, saved) = save(entry)
    publish(e, emit: emit)
    return saved
  }

  func commitAhead(_ entry: QueueEntry, emit: Bool = true) -> Bool {
    let (e, saved) = save(entry)
    if saved { publish(e, emit: emit) }
    return saved
  }

  private func save(_ entry: QueueEntry) -> (QueueEntry, Bool) {
    var e = entry
    e.updatedAt = now()
    do {
      try store.save(e)
      return (e, true)
    } catch {
      NSLog("[RNFileUploader] cannot save entry \(e.id): \(error.localizedDescription)")
      return (e, false)
    }
  }

  func publish(_ entry: QueueEntry, emit: Bool = true) {
    index.upsert(entry)
    guard emit, let row = index.row(entry.id) else { return }
    sink?.emitState(row)
  }

  func cancelTasks(_ id: String, purpose: TaskMap.Purpose) {
    cancelTasks(keys: liveTasks.filter { $0.value.id == id }.map { $0.key }, purpose: purpose)
  }

  func cancelTask(_ key: String, purpose: TaskMap.Purpose) {
    cancelTasks(keys: [key], purpose: purpose)
  }

  func cancelTasks(keys: [String], purpose: TaskMap.Purpose) {
    let held = keys.compactMap { key in liveTasks[key].map { (key: key, owner: $0) } }
    guard !held.isEmpty else { return }
    taskMap.setPurpose(purpose, for: held.map { (key: $0.key, id: $0.owner.id) })
    for (key, owner) in held {
      owner.task.cancel()
      liveTasks[key] = nil
    }
  }

  func emitProgress(_ id: String, sent: Int64, total: Int64) {
    sink?.emitProgress(["id": id, "bytesSent": sent, "totalBytes": total])
  }

  func policy(_ e: QueueEntry) -> RetryPolicy {
    RetryPolicy.resolve([settings.retry, e.retry])
  }

  func buildRequest(_ e: QueueEntry, url: URL, requestId: String,
                    partHeaders: [String: String] = [:]) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = e.method
    let headers = HeaderMerge.merge(e.headers, partHeaders)
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    if let contentType = e.bodyContentType,
       e.forceContentType || HeaderMerge.value("Content-Type", in: headers) == nil {
      request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    }
    request.setValue(requestId, forHTTPHeaderField: "X-Request-Id")
    return request
  }

  func emitAttempt(_ e: QueueEntry, requestId: String?, attempt: Int, completion c: TaskCompletion,
                   partIndex: Int?, accepted: Bool) {
    let url = c.url ?? partIndex.flatMap { e.parts.indices.contains($0) ? e.parts[$0].url : nil }
      ?? e.url ?? ""
    sink?.emitAttempt(AttemptEvent.build(AttemptEvent.Input(
      id: e.id, key: e.key, requestId: requestId ?? "", attempt: attempt, url: url,
      method: e.method, partIndex: partIndex, statusCode: c.statusCode, headers: c.headers,
      body: c.body, error: c.error, accepted: accepted, at: now())))
  }

  func applySettings(_ next: QueueSettings) {
    settings = next
    persistSettings()
  }

  func retrySettingsSave() {
    if settingsBehind { persistSettings() }
  }

  private func persistSettings() {
    do {
      try store.saveSettings(settings)
      settingsBehind = false
    } catch {
      if !settingsBehind { reportSettingsSaveFailure(error) }
      settingsBehind = true
    }
  }

  private func reportSettingsSaveFailure(_ error: Error) {
    NSLog("[RNFileUploader] cannot save the queue settings; this session uses the new value, and the next "
            + "settings call or app activation tries again" + FileIO.cause(error))
  }
}
