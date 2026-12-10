import Foundation

extension QueueCoordinator {
  static let graceMs = 10_000

  func reconcileAll(completion: @escaping () -> Void) {
    queue.async {
      self.transport.allTasks { tasks in
        self.queue.async {
          self.reconcile(tasks)
          self.whenIdleLocked(completion)
        }
      }
    }
  }

  func whenIdle(_ block: @escaping () -> Void) {
    queue.async { self.whenIdleLocked(block) }
  }

  struct Grace {
    let token: UUID
    var keys: Set<String>
    let resolve: () -> Void
  }

  func whenIdleLocked(_ block: @escaping () -> Void) {
    if isIdle {
      block()
    } else {
      afterGrace.append(block)
    }
  }

  private var isIdle: Bool {
    graces.isEmpty && (chunked.queuedSlices.isEmpty || wakeIsShort)
  }

  private var wakeIsShort: Bool {
    guard !activity.isActive, let remaining = wakeTimeRemaining?() else { return false }
    return remaining < Self.wakeReserveSeconds
  }

  func releaseIfIdle() {
    guard !afterGrace.isEmpty, isIdle else { return }
    let blocks = afterGrace
    afterGrace = []
    blocks.forEach { $0() }
  }

  func openGrace(_ name: String, keys: Set<String>, resolve: @escaping () -> Void) {
    guard graces[name] == nil else { return }
    let token = UUID()
    graces[name] = Grace(token: token, keys: keys, resolve: resolve)
    schedule(Self.graceMs) { [weak self] in self?.endGrace(name, token: token) }
  }

  func replayHandled(_ key: String) {
    for (name, grace) in graces where grace.keys.contains(key) {
      graces[name]?.keys.remove(key)
      if graces[name]?.keys.isEmpty == true { endGrace(name, token: grace.token) }
    }
  }

  private func endGrace(_ name: String, token: UUID) {
    guard let grace = graces[name], grace.token == token else { return }
    graces[name] = nil
    grace.resolve()
    releaseIfIdle()
  }

  func reconcile(_ tasks: [UploadTask]) {
    ready = true
    repairLostSettles()
    sweepOrphanedOutcomes()
    var simpleLive: Set<String> = []
    var partTasks: [String: [ChunkedCoordinator.LiveTask]] = [:]
    let liveKeys = Set(tasks.filter(\.isLive).map(\.key))

    for task in tasks where task.isLive {
      let meta = taskMap.meta(forKey: task.key)
      if meta?.purpose == .superseded {
        task.cancel()
        continue
      }
      let owner = TaskOwner.resolve(description: task.taskDescription, meta: meta)
      let entry = owner.flatMap { index.entry($0.id) }
      let runnable = entry.map { !$0.legacy && ($0.state == .queued || $0.state == .running) } ?? false
      switch owner {
      case .part(let id, let part, let incarnation)? where runnable && entry?.isChunked == true:
        partTasks[id, default: []].append(.init(task: task, part: part, incarnation: incarnation))
      case .request(let id, let generation, let attempt, let incarnation)?
        where runnable && entry?.isChunked == false && entry?.ownsSimpleTask(incarnation: incarnation) == true
          && entry?.generation == generation && entry?.attempts == attempt && !simpleLive.contains(id):
        simpleLive.insert(id)
        liveTasks[task.key] = (id, task)
      default:
        taskMap.setPurpose(.superseded, forKey: task.key, id: owner?.id ?? "")
        task.cancel()
      }
    }
    taskMap.removeAll { key, meta in
      guard !liveKeys.contains(key) else { return false }
      guard let e = index.entry(meta.id) else { return true }
      return meta.partIndex == nil && meta.generation != nil && !e.ownsSimpleTask(incarnation: meta.incarnation)
    }

    for e in index.entries() where e.isLive && !e.legacy {
      guard e.state == .queued || e.state == .running else { continue }
      if e.isChunked {
        chunked.reconcile(e.id, tasks: partTasks[e.id] ?? [])
      } else if !simpleLive.contains(e.id) {
        withoutTask(e)
      }
    }
    applyPauseGates()
    for task in tasks where task.isLive && liveTasks[task.key] != nil {
      task.resume()
    }
    scheduleReplace()
  }

  private func withoutTask(_ e: QueueEntry) {
    let pending = taskMap.keys(where: {
      $0.id == e.id && e.ownsSimpleTask(incarnation: $0.incarnation)
        && $0.generation == e.generation && $0.attempt == e.attempts
    })
    guard !pending.isEmpty else {
      reissue(e, advanceAttempt: false)
      return
    }
    openGrace(e.id, keys: Set(pending)) { [weak self] in
      guard let self, let current = self.index.entry(e.id), current.state == e.state,
            current.generation == e.generation, current.attempts == e.attempts,
            !self.liveTasks.values.contains(where: { $0.id == e.id }) else { return }
      self.taskMap.removeAll { _, m in
        m.id == e.id && m.generation == e.generation && m.attempt == e.attempts
      }
      self.reissue(current, advanceAttempt: true)
    }
  }

  private func reissue(_ e: QueueEntry, advanceAttempt: Bool) {
    var n = e
    n.state = .queued
    index.upsert(n)
    let remaining = e.nextAttemptAt.map { Int($0 - now()) }.flatMap { $0 > 0 ? $0 : nil }
    issue(n.id, delayMs: remaining, advanceAttempt: advanceAttempt)
  }

  func importLegacyIfNeeded() {
    guard !store.isImported() else { return }
    let events = journal.legacyEvents()
    let manifests = store.allV9Manifests()
    for e in LegacyImport.plan(events: events, manifests: manifests) {
      if let existing = index.entry(e.id), !existing.legacy { continue }
      do {
        try store.save(e)
      } catch {
        NSLog("[RNFileUploader] v9 import: cannot save \(e.id): \(error.localizedDescription)")
        return
      }
      index.upsert(e)
    }
    for event in events { journal.removeLegacy(event.eventId) }
    taskMap.removeAll { _, meta in meta.generation == nil }
    do {
      try store.markImported()
    } catch {
      NSLog("[RNFileUploader] v9 import: cannot write the marker: \(error.localizedDescription)")
    }
  }
}
