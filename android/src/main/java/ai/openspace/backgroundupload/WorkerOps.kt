package ai.openspace.backgroundupload

import java.io.IOException
import java.util.UUID

sealed class Settlement {
  abstract val url: String
  abstract val method: String

  data class Completed(
    val response: UploadResponse?,
    override val url: String,
    override val method: String,
  ) : Settlement()

  data class Failed(
    val errorKind: String,
    val message: String,
    val response: UploadResponse?,
    val partIndex: Int?,
    override val url: String,
    override val method: String,
    val bytesSent: Long? = null,
  ) : Settlement()
}

class NotOwnedException(id: String) : Exception("entry '$id' is no longer owned by this run")

class WorkerOps(
  private val store: QueueStore,
  private val journal: EventJournal,
  private val settings: QueueSettingsStore,
  private val events: QueueEvents,
  private val scheduler: WorkScheduler,
  private val clock: () -> Long = System::currentTimeMillis,
) {
  enum class ParkResult { PARKED, REISSUE, NOT_OWNED }

  fun begin(id: String): QueueEntry? {
    val now = clock()
    var row: QueueEntry? = null
    var taken: QueueEntry? = null
    store.locked {
      val e = store.load(id) ?: return@locked
      if (e.legacy || (e.state != EntryState.QUEUED && e.state != EntryState.RUNNING)) return@locked
      val journaled = EntryTransitions.journaledSettle(e, journal.forEntry(id), now)
      if (journaled != null) {
        store.save(journaled.entry)
        journal.ack(journaled.extraEventIds)
        row = journaled.entry
        return@locked
      }
      val next = EntryTransitions.toRunning(e, now)
      store.save(next)
      row = next
      taken = next
    }
    row?.let { events.state(it.toRow()) }
    return taken
  }

  fun latest(id: String, generation: Int): QueueEntry {
    val e = store.load(id)
    if (!EntryTransitions.isOwnedRun(e, generation)) throw NotOwnedException(id)
    return e!!
  }

  fun recordAttempt(id: String, generation: Int, requestId: String): QueueEntry {
    val now = clock()
    var clearedBackoff = false
    val next = store.compute(id) { e ->
      if (EntryTransitions.isOwnedRun(e, generation)) {
        clearedBackoff = e!!.nextAttemptAt != null
        EntryTransitions.toAttempt(e, requestId, now)
      } else e
    }
    if (next == null || next.lastRequestId != requestId || !EntryTransitions.isOwnedRun(next, generation)) {
      throw NotOwnedException(id)
    }
    if (clearedBackoff) events.state(next.toRow())
    return next
  }

  fun backingOff(id: String, generation: Int, nextAttemptAt: Long) {
    val now = clock()
    var applied = false
    val next = store.update(id) { e ->
      if (EntryTransitions.isOwnedRun(e, generation)) {
        applied = true
        EntryTransitions.toBackingOff(e, nextAttemptAt, now)
      } else e
    }
    if (applied && next != null) events.state(next.toRow())
  }

  fun markAccepted(id: String, generation: Int, index: Int): QueueEntry? =
    store.update(id) { e ->
      val parts = e.descriptor?.parts
      if (e.generation != generation || parts == null || index !in parts.indices) e
      else {
        val next = ChunkedParts.withAccepted(parts, index)
        e.copy(
          descriptor = e.descriptor.copy(parts = next),
          bytesSent = ChunkedParts.acceptedBytes(next),
          backoffStreak = 0,
        )
      }
    }

  fun recordTransientHit(id: String, generation: Int, partStart: Long?, rule: UploadOutcome.TransientRule): Boolean {
    val key = rule.identity
    val cap = rule.maxRetries
    var within = true
    store.update(id) { e ->
      val parts = e.descriptor?.parts
      val partIndex = partStart?.let { start -> parts?.indexOfFirst { it.start == start } }
      val hits = when {
        e.generation != generation -> return@update e
        partStart == null -> e.transientHitsByRule
        parts == null || partIndex == null || partIndex < 0 -> return@update e
        else -> parts[partIndex].transientHitsByRule
      }
      if (cap != null && (hits?.get(key) ?: 0) >= cap) {
        within = false
        return@update e
      }
      if (partStart == null) {
        val map = hits ?: emptyMap()
        e.copy(transientHitsByRule = map + (key to (map[key] ?: 0) + 1))
      } else {
        e.copy(descriptor = e.descriptor!!.copy(parts = ChunkedParts.withTransientHit(parts!!, partIndex!!, key)))
      }
    }
    return within
  }

  fun settle(id: String, generation: Int, s: Settlement): Boolean {
    val now = clock()
    val completed = s is Settlement.Completed
    val failed = s as? Settlement.Failed
    var delivered: EventJournal.SettledRecord? = null
    var settled: QueueEntry? = null
    store.locked {
      val e = store.load(id)
      if (!EntryTransitions.canSettle(e, generation, completed)) return@locked
      e!!
      val journaled = EntryTransitions.journaledSettle(e, journal.forEntry(id), now)
      if (journaled != null) {
        try {
          store.save(journaled.entry)
          journal.ack(journaled.extraEventIds)
          settled = journaled.entry
        } catch (error: IOException) {
          Diag.error("settle could not apply the journaled outcome of '$id'; its ack or the boot sweep applies it", error)
        }
        return@locked
      }
      val state = if (completed) EntryState.COMPLETED else EntryState.ERROR
      val bytesSent = if (completed) e.totalBytes else failed?.bytesSent ?: e.bytesSent
      val record = EventJournal.SettledRecord(
        eventId = UUID.randomUUID().toString(),
        id = e.id,
        key = e.key,
        varsJson = e.varsJson,
        at = now,
        attempts = e.attempts,
        requestId = e.lastRequestId,
        deliveries = 0,
        state = state.wire,
        bytesSent = bytesSent,
        totalBytes = e.totalBytes,
        url = s.url,
        method = s.method,
        partIndex = failed?.partIndex,
        kind = if (completed) EventJournal.KIND_COMPLETED else EventJournal.KIND_ERROR,
        response = when (s) {
          is Settlement.Completed -> s.response?.let { EventJournal.Response.of(it) } ?: EventJournal.Response.NONE
          is Settlement.Failed -> s.response?.let { EventJournal.Response.of(it) }
        },
        errorKind = failed?.errorKind,
        message = failed?.message,
        cancelReason = null,
        generation = generation,
      )
      delivered = journal.appendOrHold(record) { store.referencedEventIds() + record.eventId }
      val next = EntryTransitions.toSettled(e, state, record.eventId, bytesSent, now)
      try {
        store.save(next)
        settled = next
      } catch (error: IOException) {
        Diag.error("settle could not save '$id'; its ack, the next run, or the boot sweep applies the record", error)
      }
    }
    val record = delivered
    if (record == null) {
      settled?.let { events.state(it.toRow()) }
      return false
    }
    if (record.deliveries > 0) journal.listener()?.let { events.settled(record, it) }
    settled?.let { events.state(it.toRow()) }
    return true
  }

  fun hasNewerHeaders(id: String, generation: Int, headerGeneration: Int): Boolean =
    latest(id, generation).headerGeneration > headerGeneration

  fun park(id: String, generation: Int, headerGeneration: Int): ParkResult {
    val now = clock()
    var result = ParkResult.NOT_OWNED
    val next = store.compute(id) { e ->
      when {
        !EntryTransitions.isOwnedRun(e, generation) -> e
        e!!.headerGeneration > headerGeneration -> {
          result = ParkResult.REISSUE
          e
        }
        else -> {
          result = ParkResult.PARKED
          EntryTransitions.toParked(e, headerGeneration, now)
        }
      }
    }
    if (result == ParkResult.PARKED && next != null) events.state(next.toRow())
    return result
  }

  fun release(id: String, generation: Int, nextAttemptAt: Long, streak: Int): Boolean {
    val now = clock()
    var applied = false
    val next = store.compute(id) { e ->
      if (EntryTransitions.isOwnedRun(e, generation)) {
        applied = true
        EntryTransitions.toReleased(e!!, nextAttemptAt, streak, now)
      } else e
    }
    if (!applied || next == null) return false
    events.state(next.toRow())
    scheduler.scheduleWake(next, nextAttemptAt, replace = true)
    return true
  }

  fun stopped(id: String, generation: Int) {
    val now = clock()
    var applied = false
    val next = runCatching {
      store.compute(id) { e ->
        if (EntryTransitions.isOwnedRun(e, generation)) {
          applied = true
          EntryTransitions.toStopped(e!!, now)
        } else e
      }
    }.getOrNull()
    if (applied && next != null) events.state(next.toRow())
  }

  fun settings(): QueueSettings = settings.load()
}
