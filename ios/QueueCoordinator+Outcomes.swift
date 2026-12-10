import Foundation

extension QueueCoordinator {
  static let journalRetryMs = 5_000
  static let journalRetryMaxMs = 600_000

  func settle(_ id: String, _ outcome: Outcome) {
    try? settle(id, outcome, requireJournal: false)
  }

  func settle(_ id: String, _ outcome: Outcome, requireJournal: Bool) throws {
    guard var e = index.entry(id) else { return }
    switch outcome {
    case .completed: e.bytesSent = e.totalBytes
    default: if e.isChunked { e.bytesSent = e.acceptedBytes }
    }

    var event = JournaledEvent(
      eventId: UUID().uuidString, id: id, key: e.key, varsJSON: e.varsJSON, at: now(),
      attempts: e.attempts, requestId: e.lastRequestId, deliveries: 0, bytesSent: e.bytesSent,
      totalBytes: e.totalBytes, url: e.targetURL, method: e.method, partIndex: e.lastPartIndex,
      generation: e.generation, kind: .completed)
    switch outcome {
    case .completed(let response):
      event.kind = .completed
      event.response = response
      e.state = .completed
    case .error(let error):
      event.kind = .error
      event.error = error
      event.partIndex = error.partIndex ?? e.lastPartIndex
      e.state = .error
    case .cancelled(let reason):
      event.kind = .cancelled
      event.cancelReason = reason
      event.partIndex = nil
      e.state = .cancelled
    }
    let journaled: Bool
    do {
      try journal.appendOrThrow(event, keeping: referencedEventIds().union([event.eventId]))
      journaled = true
    } catch {
      if requireJournal { throw error }
      journaled = false
    }
    cancelTasks(id, purpose: .superseded)
    chunked.stop(id)
    emitProgress(id, sent: e.bytesSent, total: e.totalBytes)
    e.settledEventId = event.eventId
    e.nextAttemptAt = nil
    e.authParked = false
    commit(e)
    let live = sink?.canDeliver() == true
    if journaled {
      if live {
        var delivered = journal.markDelivered([event.eventId]).first ?? event
        delivered.deliveries = max(delivered.deliveries, 1)
        sink?.emitSettled(delivered.bridged)
      }
    } else {
      event.deliveries = live ? 1 : 0
      pendingJournal[event.eventId] = event
      retryJournal(event.eventId, delayMs: Self.journalRetryMs)
      if live { sink?.emitSettled(event.bridged) }
    }
    throttle.reset(id)
    attemptStarts[id] = nil
  }

  @discardableResult
  func applyJournaled(_ event: JournaledEvent, to e: QueueEntry) -> QueueEntry? {
    guard e.isLive, !e.legacy, event.id == e.id, event.generation == e.generation else { return nil }
    var n = e
    switch event.kind {
    case .completed: n.state = .completed
    case .error: n.state = .error
    case .cancelled: n.state = .cancelled
    }
    n.settledEventId = event.eventId
    n.bytesSent = event.bytesSent
    n.nextAttemptAt = nil
    n.authParked = false
    cancelTasks(e.id, purpose: .superseded)
    chunked.stop(e.id)
    commit(n, emit: false)
    return n
  }

  func repairLostSettles() {
    let byId = Dictionary(grouping: journal.unacknowledged(), by: \.id)
    for e in index.entries() where e.isLive && !e.legacy {
      guard let event = byId[e.id]?.last(where: { $0.generation == e.generation }) else { continue }
      applyJournaled(event, to: e)
    }
  }

  func forget(_ id: String, dropEvents: Bool) {
    cancelTasks(id, purpose: .superseded)
    chunked.stop(id)
    store.remove(id)
    index.remove(id)
    if dropEvents {
      try? journal.removeForId(id)
      pendingJournal = pendingJournal.filter { $0.value.id != id }
    }
    throttle.reset(id)
    attemptStarts[id] = nil
  }

  func forgetWithEvents(_ id: String) throws {
    let aside = try store.setAside(id)
    do {
      try journal.removeForId(id)
    } catch {
      if let aside {
        do {
          try store.restore(aside, id)
        } catch let restore {
          NSLog("[RNFileUploader] cannot restore \(id) after a failed cancel: \(restore.localizedDescription)")
        }
      }
      throw error
    }
    pendingJournal = pendingJournal.filter { $0.value.id != id }
    cancelTasks(id, purpose: .superseded)
    chunked.stop(id)
    index.remove(id)
    throttle.reset(id)
    attemptStarts[id] = nil
    if let aside { store.discard(aside) }
  }

  func finishSetAsideForgets() {
    for (aside, id) in store.setAsideDirectories() {
      guard let id, !FileIO.exists(store.dir(id)) else {
        store.discard(aside)
        continue
      }
      do {
        try journal.removeForId(id)
        store.discard(aside)
      } catch {
        try? store.restore(aside, id)
      }
    }
  }

  func ackLocked(_ eventId: String) {
    let event = journal.load(eventId) ?? pendingJournal[eventId]
    pendingJournal[eventId] = nil
    journal.ack([eventId])
    var owner = event.flatMap { index.entry($0.id) }
      ?? index.entries().first { $0.settledEventId == eventId }
    if let event, let e = owner, let settled = applyJournaled(event, to: e) { owner = settled }
    guard let e = owner, e.isSettled, !e.legacy, e.state != .error else { return }
    if let event {
      guard event.kind != .error, event.generation == e.generation else { return }
    } else {
      guard e.settledEventId == eventId else { return }
    }
    forget(e.id, dropEvents: false)
  }

  func unacknowledgedLocked() -> [JournaledEvent] {
    let stored = journal.markDelivered(journal.unacknowledged().map(\.eventId))
    for (eventId, var event) in pendingJournal {
      event.deliveries += 1
      pendingJournal[eventId] = event
    }
    return (stored + pendingJournal.values).sorted { ($0.at, $0.eventId) < ($1.at, $1.eventId) }
  }

  func redeliver(_ eventId: String) -> JournaledEvent? {
    if let event = journal.markDelivered([eventId]).first { return event }
    guard var event = pendingJournal[eventId] else { return nil }
    event.deliveries += 1
    pendingJournal[eventId] = event
    return event
  }

  func settledEvent(_ e: QueueEntry) -> JournaledEvent? {
    e.settledEventId.flatMap { journal.load($0) ?? pendingJournal[$0] }
  }

  func sweepOrphanedOutcomes() {
    for e in index.entries() where e.isSettled && !e.legacy && e.state != .error {
      guard let eventId = e.settledEventId, pendingJournal[eventId] == nil,
            journal.load(eventId) == nil else { continue }
      forget(e.id, dropEvents: false)
    }
  }

  func referencedEventIds() -> Set<String> {
    Set(index.entries().compactMap(\.settledEventId))
  }

  private func retryJournal(_ eventId: String, delayMs: Int) {
    schedule(delayMs) { [weak self] in
      guard let self, let event = self.pendingJournal[eventId] else { return }
      guard self.index.entry(event.id)?.settledEventId == eventId else {
        self.pendingJournal[eventId] = nil
        return
      }
      if self.journal.append(event, keeping: self.referencedEventIds()) {
        self.pendingJournal[eventId] = nil
      } else {
        self.retryJournal(eventId, delayMs: min(delayMs * 2, Self.journalRetryMaxMs))
      }
    }
  }
}
