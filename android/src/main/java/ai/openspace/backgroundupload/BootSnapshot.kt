package ai.openspace.backgroundupload

internal object BootSnapshot {
  const val MESSAGE = "boot sweep"

  const val FAR_DELAY_MS = 24L * 60 * 60 * 1000

  fun of(
    entries: List<QueueEntry>,
    runs: List<PendingRun>?,
    now: Long,
    leftovers: Leftovers,
  ): Map<String, Any?> {
    val base = mapOf(
      "entries" to entries.size,
      "entriesByState" to entries.groupingBy { it.state.wire }.eachCount(),
      "entriesByKey" to entries.groupingBy { it.key }.eachCount(),
      "oldestUpdatedAt" to entries.minOfOrNull { it.updatedAt },
      "v9Leftovers" to leftovers.v9.toMap(),
      "orphans" to leftovers.orphans.toMap(),
    )
    if (runs == null) return base + ("runsUnavailable" to true)
    val withRun = runs.mapNotNull { it.entryId }.toSet()
    return base + mapOf(
      "entriesWithoutRun" to entries.count {
        (it.state == EntryState.QUEUED || it.state == EntryState.RUNNING) && it.id !in withRun
      },
      "runs" to runs.size,
      "runsByState" to runs.groupingBy { it.state }.eachCount(),
      "delayedRuns" to runs.count { it.delayed },
      "delayedPastHorizon" to runs.count { run ->
        run.delayed && run.nextScheduleAt != null && run.nextScheduleAt - now > FAR_DELAY_MS
      },
      "maxRunAttemptCount" to runs.maxOfOrNull { it.runAttemptCount },
    )
  }
}
