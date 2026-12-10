import Foundation

extension QueueCoordinator {

  func issue(_ id: String, delayMs: Int? = nil, advanceAttempt: Bool = true, replacing: Bool = false) {
    Signpost.interval("issue", id) {
      issueLocked(id, delayMs: delayMs, advanceAttempt: advanceAttempt, replacing: replacing)
    }
  }

  private func issueLocked(_ id: String, delayMs: Int?, advanceAttempt: Bool, replacing: Bool) {
    guard var e = index.entry(id), !e.legacy, e.state == .queued,
          !settings.isPaused(e.key) else { return }
    let t = now()
    guard ready else {
      if let delayMs {
        if advanceAttempt {
          e.attempts += 1
          e.lastRequestId = UUID().uuidString
        }
        e.nextAttemptAt = t + Double(delayMs)
      }
      commit(e)
      return
    }
    if e.isChunked {
      chunked.start(id)
      return
    }
    guard let body = store.bodyURL(e), FileIO.exists(body) else {
      settle(id, .fileError("the staged body is missing"))
      return
    }
    guard let urlString = e.url, let url = URL(string: urlString) else {
      settle(id, .error(OutcomeErrorRecord(errorKind: "unknown", message: "the url is not valid")))
      return
    }

    let before = e
    let reuse = (replacing || (!advanceAttempt && e.nextAttemptAt != nil)) && e.attempts > 0
      && e.lastRequestId != nil
    let requestId = reuse ? e.lastRequestId! : UUID().uuidString
    if !reuse {
      e.attempts += 1
      e.bytesSent = 0
    }
    e.lastRequestId = requestId
    e.lastUrl = urlString
    e.lastPartIndex = nil
    let beginAt = delayMs.map { t + Double($0) }
    if let beginAt {
      e.nextAttemptAt = beginAt
    } else {
      e.state = .running
      e.nextAttemptAt = nil
    }
    guard commitAhead(e) else {
      deferIssue(before, delayMs: delayMs)
      return
    }

    let meta = TaskMap.Meta(
      id: id, incarnation: e.incarnation, attempt: e.attempts, requestId: requestId,
      headerGeneration: settings.headerGeneration, generation: e.generation, purpose: .attempt,
      foreground: activity.isActive)
    let task: UploadTask
    do {
      task = try transport.upload(
        buildRequest(e, url: url, requestId: requestId), fromFile: body,
        wifiOnly: settings.wifiOnly(e.wifiOnly),
        description: ChunkedEngine.taskDescription(
          id: id, attempt: e.attempts, generation: e.generation, incarnation: e.incarnation),
        beginAt: beginAt.map { Date(timeIntervalSince1970: $0 / 1000) })
    } catch {
      guard FileIO.exists(body) else {
        settle(id, .fileError("cannot read the staged body: \(error.localizedDescription)"))
        return
      }
      var waiting = e
      waiting.state = .queued
      waiting.nextAttemptAt = nil
      commit(waiting)
      deferIssue(waiting, delayMs: delayMs)
      return
    }
    taskMap.set(meta, forKey: task.key)
    task.resume()
    liveTasks[task.key] = (id, task)
    attemptStarts[id] = beginAt ?? t
    throttle.reset(id)
  }

  private func deferIssue(_ e: QueueEntry, delayMs: Int?) {
    let backoff = RetryClassifier.backoffMs(attempt: max(e.attempts, 1), policy: policy(e), random: random)
    let generation = e.generation
    let attempts = e.attempts
    schedule(max(delayMs ?? 0, backoff)) { [weak self] in
      guard let self, let current = self.index.entry(e.id), current.generation == generation,
            current.attempts == attempts else { return }
      self.issue(e.id)
    }
  }

  private func waitOutNeverStarted(_ e: QueueEntry, beginAt: Double) {
    let generation = e.generation
    let attempts = e.attempts
    schedule(Int((beginAt - now()).rounded(.up))) { [weak self] in
      guard let self, let current = self.index.entry(e.id), current.generation == generation,
            current.attempts == attempts, current.nextAttemptAt == beginAt,
            !self.liveTasks.values.contains(where: { $0.id == e.id }) else { return }
      self.issue(e.id, advanceAttempt: false)
    }
  }

  func taskCompleted(_ c: TaskCompletion) {
    queue.sync { taskCompletedLocked(c) }
  }

  func taskCompletedLocked(_ c: TaskCompletion) {
    let meta = taskMap.meta(forKey: c.key)
    taskMap.removeKey(c.key)
    liveTasks[c.key] = nil
    defer { replayHandled(c.key) }
    guard let owner = TaskOwner.resolve(description: c.description, meta: meta) else { return }
    if case .part(let id, let part, let incarnation) = owner {
      chunked.partCompleted(id: id, part: part, incarnation: incarnation, key: c.key, meta: meta,
                            completion: c)
      return
    }
    guard case .request(let id, let generation, let attempt, let incarnation) = owner,
          var e = index.entry(id), !e.legacy, !e.isChunked, e.ownsSimpleTask(incarnation: incarnation),
          e.generation == generation,
          e.attempts == attempt || (meta?.purpose == .superseded && attempt < e.attempts) else { return }

    let cancelled = RetryClassifier.isCancellation(c.error)
    if cancelled, meta?.purpose == .pause || meta?.purpose == .superseded { return }
    let accepted = c.error == nil
      && c.statusCode.map { UploadOutcome.isAccepted($0, body: c.body, accept: e.accept) } == true
    if meta?.purpose == .superseded && (!accepted || !e.isLive) { return }
    if e.state == .queued, let beginAt = e.nextAttemptAt, now() < beginAt, c.statusCode == nil,
       c.bytesSent == 0 {
      waitOutNeverStarted(e, beginAt: beginAt)
      return
    }
    if !cancelled {
      emitAttempt(e, requestId: meta?.requestId ?? e.lastRequestId, attempt: attempt, completion: c,
                  partIndex: nil, accepted: accepted)
    }

    guard e.state == .running || e.state == .queued else {
      if accepted && (e.state == .paused || e.state == .awaitingAuth) { settle(id, .completed(response(c))) }
      return
    }
    if cancelled {
      scheduleRetry(e)
      return
    }
    let fileExists = store.bodyURL(e).map(FileIO.exists) ?? false
    let verdict = RetryClassifier.classify(RetryClassifier.Input(
      statusCode: c.statusCode, body: c.body, error: c.error, accept: e.accept, policy: policy(e),
      fileExists: fileExists, hits: e.transientHits(part: nil)))
    switch verdict {
    case .accepted:
      settle(id, .completed(response(c)))
    case .transient(let rule):
      if let rule { e.recordTransientHit(rule, part: nil) }
      scheduleRetry(e)
    case .auth:
      if let g = meta?.headerGeneration, g < settings.headerGeneration {
        e.state = .queued
        index.upsert(e)
        issue(id)
      } else {
        park(e)
      }
    case .terminalHttp:
      settle(id, .error(OutcomeErrorRecord(
        errorKind: "http", message: "HTTP \(c.statusCode ?? 0)", response: response(c))))
    case .fileMissing:
      settle(id, .fileError("the staged body is missing"))
    }
  }

  func taskWillBegin(key: String, description: String?) -> URLRequest? {
    queue.sync {
      let meta = taskMap.meta(forKey: key)
      guard let owner = TaskOwner.resolve(description: description, meta: meta) else {
        taskMap.setPurpose(.superseded, forKey: key, id: "")
        return nil
      }
      if case .part(let id, let part, let incarnation) = owner {
        return chunked.partWillBegin(id: id, part: part, incarnation: incarnation, key: key, meta: meta)
      }
      guard meta?.purpose != .superseded,
            case .request(let id, let generation, let attempt, let incarnation) = owner,
            var e = index.entry(id), !e.isChunked, e.ownsSimpleTask(incarnation: incarnation),
            e.generation == generation,
            e.attempts == attempt, e.state == .queued || e.state == .running, !settings.isPaused(e.key),
            let url = e.url.flatMap(URL.init(string:)) else {
        taskMap.setPurpose(.superseded, forKey: key, id: owner.id)
        liveTasks[key] = nil
        return nil
      }
      if e.state == .queued {
        e.state = .running
        e.nextAttemptAt = nil
        commit(e)
      }
      taskMap.setHeaderGeneration(settings.headerGeneration, forKey: key)
      return buildRequest(e, url: url, requestId: meta?.requestId ?? e.lastRequestId ?? UUID().uuidString)
    }
  }

  func taskProgress(key: String, description: String?, sent: Int64, expected: Int64) {
    let meta = taskMap.meta(forKey: key)
    guard meta?.purpose != .superseded, let owner = TaskOwner.resolve(description: description, meta: meta),
          throttle.shouldEmit(owner.id, now: now()) else { return }
    queue.async {
      switch owner {
      case .part(let id, let part, let incarnation):
        self.chunked.partProgress(id: id, part: part, incarnation: incarnation, key: key, sent: sent)
      case .request(let id, let generation, let attempt, let incarnation):
        guard !self.ready || self.liveTasks[key] != nil,
              var e = self.index.entry(id), e.ownsSimpleTask(incarnation: incarnation),
              e.generation == generation, e.attempts == attempt,
              e.state == .queued || e.state == .running else { return }
        if e.state == .queued {
          e.state = .running
          e.nextAttemptAt = nil
          self.commit(e)
        }
        self.index.setBytes(id, sent)
        self.emitProgress(id, sent: sent, total: expected > 0 ? expected : e.totalBytes)
      }
    }
  }

  func scheduleRetry(_ e: QueueEntry) {
    let base = RetryClassifier.atLeastMinimum(policy(e).baseMs)
    var delay = RetryClassifier.backoffMs(attempt: max(e.attempts, 1), policy: policy(e), random: random)
    let start = attemptStarts[e.id]
    let endedBeforeStart = start.map { now() < $0 } ?? false
    if let start {
      delay = max(delay, endedBeforeStart ? Int(base) : Int((start + base - now()).rounded(.up)))
    }
    var n = e
    n.state = .queued
    guard endedBeforeStart else {
      index.upsert(n)
      issue(n.id, delayMs: delay)
      return
    }
    n.nextAttemptAt = nil
    index.upsert(n)
    let beginAt = now() + Double(delay)
    let generation = e.generation
    let attempts = e.attempts
    schedule(Int(base)) { [weak self] in
      guard let self, let current = self.index.entry(e.id), current.generation == generation,
            current.attempts == attempts, !self.liveTasks.values.contains(where: { $0.id == e.id }) else { return }
      let remaining = Int((beginAt - self.now()).rounded(.up))
      self.issue(e.id, delayMs: remaining > 0 ? remaining : nil)
    }
  }

  func park(_ e: QueueEntry) {
    cancelTasks(e.id, purpose: .superseded)
    chunked.stop(e.id)
    var n = e
    n.state = .awaitingAuth
    n.authParked = true
    n.nextAttemptAt = nil
    commit(n)
  }

  func response(_ c: TaskCompletion) -> RawResponseRecord {
    RawResponseRecord(status: c.statusCode, headers: c.headers, body: c.body ?? "",
                      bodyTruncated: c.bodyTruncated)
  }
}
