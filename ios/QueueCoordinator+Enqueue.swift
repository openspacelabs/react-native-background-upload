import Foundation

extension QueueCoordinator {

  func enqueueLocked(_ raw: [String: Any]) throws -> (id: String, issue: Bool) {
    try Signpost.interval("enqueue", raw["id"] as? String ?? "") { try enqueueRaw(raw) }
  }

  private func enqueueRaw(_ raw: [String: Any]) throws -> (id: String, issue: Bool) {
    let p: ParsedEnqueue
    do {
      p = try EnqueueParser.parse(raw)
    } catch {
      throw EnqueueError.invalid("enqueue: \(error.localizedDescription)")
    }
    if let existing = index.entry(p.id) {
      if existing.legacy {
        if case .parts = p.body, store.loadV9Manifest(p.id) != nil { return try create(p) }
        return try enqueueExisting(existing, p)
      }
      if existing.state == .completed, settledEvent(existing) == nil {
        forget(existing.id, dropEvents: true)
      } else {
        return try enqueueExisting(existing, p)
      }
    }
    return try create(p)
  }

  private func create(_ p: ParsedEnqueue) throws -> (id: String, issue: Bool) {
    let dir = store.dir(p.id)
    var fallback = store.adoptableBlob(p.id)
    var adopted: ChunkedManifestV9?
    if case .parts = p.body, let manifest = store.loadV9Manifest(p.id),
       FileIO.exists(store.fileURL(p.id, ChunkedManifestV9.blobName)) {
      fallback = ChunkedManifestV9.blobName
      if manifest.sameParts(as: p.parts) { adopted = manifest }
    }

    let staged: StagedBody
    if adopted != nil {
      let size = FileIO.size(store.fileURL(p.id, ChunkedManifestV9.blobName)) ?? 0
      try mapStaging { try BodyStaging.requireTiling(p.parts, size: size) }
      staged = StagedBody(kind: .parts, relativePath: ChunkedManifestV9.blobName, contentType: nil,
                          forceContentType: false, totalBytes: size, adopted: true)
    } else {
      staged = try mapStaging {
        try BodyStaging.stage(p.body, parts: p.parts, into: dir, fallbackBlob: fallback)
      }
    }

    var e = QueueEntry.created(from: p, staged: staged, headerGeneration: settings.headerGeneration,
                               paused: settings.isPaused(p.key), now: now())
    if let manifest = adopted {
      e.incarnation = manifest.incarnation
      for i in e.parts.indices { e.parts[i].accepted = manifest.parts[i].accepted }
      e.bytesSent = e.acceptedBytes
    }
    try saveOrDiscard(e, staged: staged)
    store.removeV9Manifest(p.id)
    store.sweep(e)
    publish(e)
    return (p.id, !settings.isPaused(p.key))
  }

  private func enqueueExisting(_ existing: QueueEntry, _ p: ParsedEnqueue) throws
    -> (id: String, issue: Bool) {
    let paused = settings.isPaused(p.key)
    if existing.bodyFingerprint == p.fingerprint && !existing.legacy {
      switch existing.state {
      case .completed:
        if sink?.canDeliver() == true, let eventId = existing.settledEventId,
           let event = redeliver(eventId) {
          sink?.emitSettled(event.bridged)
        }
        return (p.id, false)

      case .error, .cancelled:
        var n = existing.resumed(with: p, resetBudget: true, now: now())
        n.generation += 1
        n.state = paused ? .paused : .queued
        n.settledEventId = nil
        n.authParked = false
        n.nextAttemptAt = nil
        n.bytesSent = n.isChunked ? n.acceptedBytes : 0
        try saveOrThrow(n)
        publish(n)
        return (p.id, !paused)

      case .awaitingAuth:
        var n = existing.resumed(with: p, resetBudget: false, now: now())
        n.authParked = false
        n.state = paused ? .paused : .queued
        try saveOrThrow(n)
        publish(n)
        return (p.id, !paused)

      case .queued, .running, .paused:
        var n = existing.resumed(with: p, resetBudget: false, now: now())
        n.authParked = false
        try saveOrThrow(n)
        publish(n)
        if paused != (n.state == .paused) {
          applyPauseGate(n)
          return (p.id, false)
        }
        if ready, !paused, n.state == .queued, !n.isChunked, let at = n.nextAttemptAt, at > now() {
          cancelTasks(n.id, purpose: .superseded)
          issue(n.id, delayMs: nil, advanceAttempt: false)
        }
        return (p.id, false)
      }
    }

    guard existing.state != .running else { throw EnqueueError.running(p.id) }
    cancelTasks(existing.id, purpose: .superseded)
    chunked.stop(existing.id)
    var fallback: String?
    if let path = existing.bodyPath, existing.isChunked || existing.legacy,
       path == ChunkedManifestV9.blobName || path.hasPrefix(BodyStaging.blobPrefix) {
      fallback = path
    } else if existing.legacy, existing.bodyPath == nil {
      fallback = ChunkedManifestV9.blobName
    }
    let staged = try mapStaging {
      try BodyStaging.stage(p.body, parts: p.parts, into: store.dir(p.id), fallbackBlob: fallback)
    }
    var n = existing.replaced(with: p, staged: staged, now: now())
    n.headerGeneration = settings.headerGeneration
    n.state = paused ? .paused : .queued
    try saveOrDiscard(n, staged: staged)
    store.removeV9Manifest(p.id)
    store.sweep(n)
    publish(n)
    return (p.id, !paused)
  }

  private func saveOrThrow(_ e: QueueEntry) throws {
    do {
      try store.save(e)
    } catch {
      throw EnqueueError.storage(
        "enqueue: cannot save '\(e.id)': \(error.localizedDescription)" + FileIO.cause(error, description: false))
    }
  }

  private func saveOrDiscard(_ e: QueueEntry, staged: StagedBody) throws {
    do {
      try store.save(e)
    } catch {
      if staged.kind != .parts { try? FileManager.default.removeItem(at: store.fileURL(e.id, staged.relativePath)) }
      throw EnqueueError.storage(
        "enqueue: cannot save '\(e.id)': \(error.localizedDescription)" + FileIO.cause(error, description: false))
    }
  }

  private func mapStaging<T>(_ body: () throws -> T) throws -> T {
    do {
      return try body()
    } catch StagingError.fileMissing(let path) {
      throw EnqueueError.fileMissing(path)
    } catch StagingError.invalid(let message) {
      throw EnqueueError.invalid("enqueue: \(message)")
    } catch StagingError.io(let message) {
      throw EnqueueError.storage("enqueue: \(message)")
    }
  }
}
