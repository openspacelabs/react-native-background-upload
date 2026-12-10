package ai.openspace.backgroundupload

object EntryTransitions {

  fun toRunning(e: QueueEntry, now: Long) =
    e.copy(state = EntryState.RUNNING, nextAttemptAt = null, updatedAt = now)

  fun toParked(e: QueueEntry, headerGeneration: Int, now: Long) = e.copy(
    state = EntryState.AWAITING_AUTH,
    parkedGeneration = headerGeneration,
    backoffStreak = 0,
    updatedAt = now,
  )

  fun toBackingOff(e: QueueEntry, nextAttemptAt: Long, now: Long) =
    e.copy(nextAttemptAt = nextAttemptAt, updatedAt = now)

  fun toAttempt(e: QueueEntry, requestId: String, now: Long) = e.copy(
    attempts = e.attempts + 1,
    lastRequestId = requestId,
    nextAttemptAt = null,
    updatedAt = now,
  )

  fun toReleased(e: QueueEntry, nextAttemptAt: Long, streak: Int, now: Long) = e.copy(
    state = EntryState.QUEUED,
    nextAttemptAt = nextAttemptAt,
    backoffStreak = streak,
    updatedAt = now,
  )

  fun toSettled(e: QueueEntry, state: EntryState, eventId: String, bytesSent: Long, now: Long) = e.copy(
    state = state,
    settledEventId = eventId,
    bytesSent = bytesSent,
    nextAttemptAt = null,
    parkedGeneration = null,
    updatedAt = now,
  )

  fun toPaused(e: QueueEntry, now: Long) =
    e.copy(state = EntryState.PAUSED, nextAttemptAt = null, updatedAt = now)

  fun toResumed(e: QueueEntry, now: Long): QueueEntry =
    if (e.parkedGeneration != null && e.parkedGeneration == e.headerGeneration) {
      e.copy(state = EntryState.AWAITING_AUTH, updatedAt = now)
    } else {
      e.copy(state = EntryState.QUEUED, parkedGeneration = null, updatedAt = now)
    }

  fun toStopped(e: QueueEntry, now: Long) = e.copy(state = EntryState.QUEUED, updatedAt = now)

  fun toUnparked(e: QueueEntry, paused: Boolean, now: Long) = e.copy(
    state = if (paused) EntryState.PAUSED else EntryState.QUEUED,
    parkedGeneration = null,
    updatedAt = now,
  )

  fun canSettle(e: QueueEntry?, generation: Int, accepted: Boolean) =
    e != null && e.generation == generation && e.isLive && (accepted || e.state != EntryState.PAUSED)

  fun stateOf(record: EventJournal.SettledRecord): EntryState =
    EntryState.values().firstOrNull { it.wire == record.state } ?: EntryState.ERROR

  data class Journaled(val entry: QueueEntry, val extraEventIds: List<String>)

  fun journaledSettle(e: QueueEntry, records: List<EventJournal.SettledRecord>, now: Long): Journaled? {
    if (!e.isLive || e.legacy) return null
    val own = records.filter { it.id == e.id && it.generation == e.generation }
    val latest = own.maxByOrNull { it.at } ?: return null
    return Journaled(
      toSettled(e, stateOf(latest), latest.eventId, latest.bytesSent, now),
      own.filter { it !== latest }.map { it.eventId },
    )
  }

  fun isOwnedRun(e: QueueEntry?, generation: Int) =
    e != null && e.generation == generation && e.state == EntryState.RUNNING
}
