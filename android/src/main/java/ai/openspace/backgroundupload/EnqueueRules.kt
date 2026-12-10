package ai.openspace.backgroundupload

object EnqueueRules {

  sealed class Action {
    object Create : Action()
    data class AdoptV9(val manifest: LegacyManifest, val generation: Int) : Action()
    data class ReEmit(val eventId: String) : Action()
    object Resume : Action()
    object Replace : Action()
    object RejectRunning : Action()
  }

  fun decide(
    existing: QueueEntry?,
    v9: LegacyManifest?,
    incoming: Descriptor,
    hasRecord: (eventId: String) -> Boolean,
  ): Action {
    if (existing == null) return if (v9 != null) Action.AdoptV9(v9, 1) else Action.Create
    if (existing.legacy) return if (v9 != null) Action.AdoptV9(v9, existing.generation + 1) else Action.Replace
    if (existing.sameBodyAs(incoming)) {
      if (existing.state == EntryState.COMPLETED) {
        val eventId = existing.settledEventId
        return if (eventId != null && hasRecord(eventId)) Action.ReEmit(eventId) else Action.Replace
      }
      return Action.Resume
    }
    return if (existing.state == EntryState.RUNNING) Action.RejectRunning else Action.Replace
  }

  fun preStageGeneration(existing: QueueEntry?, action: Action, incoming: Descriptor): Int? {
    val copied = incoming.bodyKind.let {
      it == StagedBody.JSON || it == StagedBody.MULTIPART || it == StagedBody.FILE
    }
    if (!copied) return null
    return when (action) {
      Action.Create -> 1
      Action.Replace -> existing
        ?.takeIf { it.state != EntryState.QUEUED && it.state != EntryState.RUNNING }
        ?.let { it.generation + 1 }
      else -> null
    }
  }

  fun adoptedParts(v9: LegacyManifest, incoming: List<Part>): List<Part> =
    if (ChunkedParts.sameParts(v9.parts, incoming)) ChunkedParts.carryAccepted(v9.parts, incoming)
    else incoming

  private fun initialState(paused: Boolean) = if (paused) EntryState.PAUSED else EntryState.QUEUED

  fun created(
    p: EntryParsing.Parsed,
    staged: BodyStaging.Staged,
    parts: List<Part>?,
    paused: Boolean,
    headerGeneration: Int,
    now: Long,
  ): QueueEntry {
    val runParts = parts ?: p.descriptor.parts
    return QueueEntry(
      id = p.id,
      key = p.key,
      varsJson = p.varsJson,
      descriptor = p.descriptor.copy(headers = staged.headers, parts = runParts),
      body = staged.body,
      state = initialState(paused),
      attempts = 0,
      bytesSent = runParts?.let { ChunkedParts.acceptedBytes(it) } ?: 0L,
      totalBytes = staged.body.totalBytes,
      createdAt = now,
      updatedAt = now,
      headerGeneration = headerGeneration,
      generation = 1,
    )
  }

  fun adopted(
    p: EntryParsing.Parsed,
    staged: BodyStaging.Staged,
    parts: List<Part>?,
    legacyRow: QueueEntry?,
    generation: Int,
    paused: Boolean,
    headerGeneration: Int,
    now: Long,
  ): QueueEntry = created(p, staged, parts, paused, headerGeneration, now).copy(
    createdAt = legacyRow?.createdAt ?: now,
    generation = generation,
  )

  fun resumed(
    existing: QueueEntry,
    p: EntryParsing.Parsed,
    paused: Boolean,
    headerGeneration: Int,
    now: Long,
  ): QueueEntry {
    val stored = existing.descriptor!!
    val body = existing.body!!
    val running = existing.state == EntryState.RUNNING
    val reopen = existing.isSettled
    val parts = stored.parts?.let { ChunkedParts.carryAccepted(it, p.descriptor.parts!!, keepHits = !reopen) }
    return existing.copy(
      key = p.key,
      varsJson = p.varsJson,
      descriptor = stored.copy(
        headers = BodyStaging.headersFor(p.descriptor.headers, body),
        parts = parts,
        accept = p.descriptor.accept,
        retry = p.descriptor.retry,
        noNotification = p.descriptor.noNotification,
        wifiOnly = p.descriptor.wifiOnly,
        highPriority = p.descriptor.highPriority,
      ),
      state = if (running) EntryState.RUNNING else initialState(paused),
      attempts = if (reopen) 0 else existing.attempts,
      bytesSent = parts?.let { ChunkedParts.acceptedBytes(it) } ?: if (running) existing.bytesSent else 0L,
      expiresAt = QueueEntry.NO_DEADLINE,
      updatedAt = now,
      nextAttemptAt = null,
      backoffStreak = 0,
      headerGeneration = headerGeneration,
      parkedGeneration = null,
      generation = if (reopen) existing.generation + 1 else existing.generation,
      settledEventId = if (reopen) null else existing.settledEventId,
      transientHitsByRule = if (reopen) null else existing.transientHitsByRule,
    )
  }

  fun replaced(
    existing: QueueEntry,
    p: EntryParsing.Parsed,
    staged: BodyStaging.Staged,
    paused: Boolean,
    headerGeneration: Int,
    now: Long,
  ): QueueEntry = created(p, staged, null, paused, headerGeneration, now).copy(
    createdAt = existing.createdAt,
    generation = existing.generation + 1,
  )
}
