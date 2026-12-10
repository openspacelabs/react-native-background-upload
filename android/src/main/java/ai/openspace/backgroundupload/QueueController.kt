package ai.openspace.backgroundupload

import java.io.IOException
import java.util.UUID

class QueueController(
  private val store: QueueStore,
  private val journal: EventJournal,
  private val settings: QueueSettingsStore,
  private val events: QueueEvents,
  private val scheduler: WorkScheduler,
  private val isWorkerRunning: (id: String) -> Boolean = WorkerGate::isRunning,
  private val clock: () -> Long = System::currentTimeMillis,
) {

  private class Enqueued(val entry: QueueEntry?, val reEmit: EventJournal.SettledRecord?)

  private class PreStaged(val generation: Int, val staged: BodyStaging.Staged)

  internal var afterPreStage: () -> Unit = {}

  fun enqueue(p: EntryParsing.Parsed): String {
    val pre = preStage(p)
    var preUsed = false
    fun preFor(generation: Int): BodyStaging.Staged? =
      pre?.takeIf { it.generation == generation }?.staged?.also { preUsed = true }
    val result = try {
      store.locked { decideAndCommit(p, ::preFor) }
    } finally {
      if (pre != null && !preUsed) discard(p.id, pre)
    }
    result.reEmit?.let { record -> journal.listener()?.let { events.settled(record, it) } }
    result.entry?.let { entry ->
      scheduleRun(entry)
      events.state(entry.toRow())
    }
    return p.id
  }

  private fun preStage(p: EntryParsing.Parsed): PreStaged? {
    val generation = store.locked {
      val existing = store.load(p.id)
      val v9 = v9ManifestFor(existing, p.id)
      val action = EnqueueRules.decide(existing, v9, p.descriptor) { journal.find(it) != null }
      EnqueueRules.preStageGeneration(existing, action, p.descriptor)
    } ?: return null
    val staged = stageOrThrow(p.descriptor, store.entryDir(p.id), generation)
    afterPreStage()
    return PreStaged(generation, staged)
  }

  private fun discard(id: String, pre: PreStaged) {
    val file = pre.staged.body.fileName?.let { java.io.File(store.entryDir(id), it) } ?: return
    val current = store.load(id)
    if (current == null || store.bodyFile(current) != file) file.delete()
  }

  private fun decideAndCommit(p: EntryParsing.Parsed, preStaged: (generation: Int) -> BodyStaging.Staged?): Enqueued {
    val existing = store.load(p.id)
    val v9 = v9ManifestFor(existing, p.id)
    val s = settings.load()
    val now = clock()
    val dir = store.entryDir(p.id)
    return when (val action = EnqueueRules.decide(existing, v9, p.descriptor) { journal.find(it) != null }) {
      EnqueueRules.Action.RejectRunning -> throw QueueException(
        QueueException.E_RUNNING,
        "entry '${p.id}' is running; a different body is accepted once it stops",
      )
      is EnqueueRules.Action.ReEmit -> Enqueued(null, journal.redeliver(action.eventId))
      EnqueueRules.Action.Resume -> {
        val next = EnqueueRules.resumed(existing!!, p, s.isPaused(p.key), s.headerGeneration, now)
        saveOrThrow(next)
        Enqueued(next, null)
      }
      EnqueueRules.Action.Create -> {
        val staged = preStaged(1) ?: stageOrThrow(p.descriptor, dir, 1)
        commit(EnqueueRules.created(p, staged, null, s.isPaused(p.key), s.headerGeneration, now))
      }
      is EnqueueRules.Action.AdoptV9 -> {
        val incoming = p.descriptor.parts
        val parts = incoming?.let { EnqueueRules.adoptedParts(action.manifest, it) }
        val keepOwned = incoming != null && ChunkedParts.sameParts(action.manifest.parts, incoming)
        val staged = stageOrThrow(p.descriptor.copy(parts = parts), dir, action.generation, store.blobFile(p.id), keepOwned)
        commit(EnqueueRules.adopted(p, staged, parts, existing, action.generation, s.isPaused(p.key), s.headerGeneration, now))
      }
      EnqueueRules.Action.Replace -> {
        val old = existing!!
        val ownedBlob = when {
          old.legacy -> store.blobFile(p.id)
          old.body?.kind == StagedBody.CHUNKED -> store.bodyFile(old)
          else -> null
        }
        val staged = preStaged(old.generation + 1)
          ?: stageOrThrow(p.descriptor, dir, old.generation + 1, ownedBlob)
        commit(EnqueueRules.replaced(old, p, staged, s.isPaused(p.key), s.headerGeneration, now))
      }
    }
  }

  private fun v9ManifestFor(existing: QueueEntry?, id: String): LegacyManifest? =
    if (existing == null || existing.legacy) store.legacyManifest(id) else null

  private fun stageOrThrow(
    d: Descriptor,
    dir: java.io.File,
    generation: Int,
    ownedBlob: java.io.File? = null,
    keepOwned: Boolean = false,
  ): BodyStaging.Staged =
    try {
      BodyStaging.stage(d, dir, generation, ownedBlob, keepOwned)
    } catch (e: QueueException) {
      throw e
    } catch (e: IOException) {
      throw QueueException(
        QueueException.E_STORAGE,
        "could not stage the body: ${e.message}" + StorageCause.suffix(e, withMessage = false),
        e,
      )
    }

  private fun commit(next: QueueEntry): Enqueued {
    try {
      store.save(next)
    } catch (e: IOException) {
      if (next.body?.kind != StagedBody.CHUNKED) store.bodyFile(next)?.delete()
      throw QueueException(
        QueueException.E_STORAGE,
        "could not save the entry: ${e.message}" + StorageCause.suffix(e, withMessage = false),
        e,
      )
    }
    store.pruneUnreferenced(next)
    return Enqueued(next, null)
  }

  private fun saveOrThrow(next: QueueEntry) {
    try {
      store.save(next)
    } catch (e: IOException) {
      throw QueueException(
        QueueException.E_STORAGE,
        "could not save the entry: ${e.message}" + StorageCause.suffix(e, withMessage = false),
        e,
      )
    }
  }

  fun pause(keys: List<String>? = null) {
    if (keys != null && keys.isEmpty()) return
    val s = settings.update {
      if (keys == null) it.copy(paused = true) else it.copy(pausedKeys = it.pausedKeys + keys)
    }
    val now = clock()
    val result = transformAll { e ->
      if (e.isLive && e.state != EntryState.PAUSED && s.isPaused(e.key)) EntryTransitions.toPaused(e, now) else e
    }
    result.changed.forEach { scheduler.cancel(it.id) }
    result.changed.forEach { events.state(it.toRow()) }
    result.throwIfFailed("pause")
  }

  fun resume(keys: List<String>? = null) {
    if (keys != null && keys.isEmpty()) return
    val s = settings.update {
      if (keys == null) it.copy(paused = false) else it.copy(pausedKeys = it.pausedKeys - keys.toSet())
    }
    val now = clock()
    val result = transformAll { e ->
      if (e.state == EntryState.PAUSED && !s.isPaused(e.key)) EntryTransitions.toResumed(e, now) else e
    }
    result.changed.forEach { events.state(it.toRow()) }
    store.all().forEach { scheduleRun(it) }
    result.throwIfFailed("resume")
  }

  fun cancel(id: String) {
    var stop = false
    var journaled: EventJournal.SettledRecord? = null
    var saved: QueueEntry? = null
    try {
      store.locked {
        stop = true
        val e = store.load(id) ?: run {
          store.removeUnowned(id)
          return@locked
        }
        if (!e.isLive || e.legacy) {
          journal.ackEntry(id)
          store.remove(id)
          return@locked
        }
        stop = false
        val now = clock()
        EntryTransitions.journaledSettle(e, journal.forEntry(id), now)?.let {
          stop = true
          saveOrThrow(it.entry)
          journal.ack(it.extraEventIds)
          saved = it.entry
          return@locked
        }
        val record = cancelledRecord(e, now)
        journaled = try {
          journal.append(record) { store.referencedEventIds() + record.eventId }
        } catch (error: IOException) {
          throw QueueException(
            QueueException.E_STORAGE,
            "could not journal the cancel: ${error.message}" + StorageCause.suffix(error, withMessage = false),
            error,
          )
        }
        stop = true
        val next = EntryTransitions.toSettled(e, EntryState.CANCELLED, record.eventId, e.bytesSent, now)
        try {
          store.save(next)
          saved = next
        } catch (error: IOException) {
          Diag.error("cancel journaled '$id' but could not save it; the record is applied later", error)
        }
      }
    } finally {
      if (stop) scheduler.cancel(id)
      journaled?.let { record ->
        if (record.deliveries > 0) journal.listener()?.let { events.settled(record, it) }
      }
      saved?.let { events.state(it.toRow()) }
    }
  }

  private fun cancelledRecord(e: QueueEntry, now: Long) = EventJournal.SettledRecord(
    eventId = UUID.randomUUID().toString(),
    id = e.id,
    key = e.key,
    varsJson = e.varsJson,
    at = now,
    attempts = e.attempts,
    requestId = e.lastRequestId,
    deliveries = 0,
    state = EntryState.CANCELLED.wire,
    bytesSent = e.bytesSent,
    totalBytes = e.totalBytes,
    url = e.descriptor?.reportUrl ?: "",
    method = e.descriptor?.method ?: "POST",
    partIndex = null,
    kind = EventJournal.KIND_CANCELLED,
    response = null,
    errorKind = null,
    message = null,
    cancelReason = "user",
    generation = e.generation,
  )

  fun setWifiOnly(enabled: Boolean) {
    settings.update { it.copy(wifiOnly = enabled) }
  }

  fun configureRetry(defaults: RetryDefaults) {
    settings.update { it.copy(retry = defaults) }
  }

  fun updateHeaders(patch: Map<String, String>) {
    val entriesMax = store.all().maxOfOrNull { it.headerGeneration } ?: 0
    val s = settings.update { it.copy(headerGeneration = maxOf(it.headerGeneration, entriesMax) + 1) }
    val now = clock()
    val unparkedIds = mutableSetOf<String>()
    val result = transformAll { e ->
      val patched = e.withHeadersPatched(patch, s.headerGeneration)
      if (patched.state != EntryState.AWAITING_AUTH) return@transformAll patched
      unparkedIds += e.id
      EntryTransitions.toUnparked(patched, s.isPaused(patched.key), now)
    }
    result.changed.filter { it.id in unparkedIds }.forEach { entry ->
      scheduleRun(entry)
      events.state(entry.toRow())
    }
    result.throwIfFailed("updateHeaders")
  }

  fun unacknowledged(listener: Any, isActive: () -> Boolean = { true }): List<EventJournal.SettledRecord> =
    journal.drain(listener, isActive)

  fun ack(eventIds: List<String>) {
    val forgotten = mutableListOf<String>()
    val repaired = mutableListOf<QueueEntry>()
    store.locked {
      eventIds.forEach { eventId ->
        val record = journal.find(eventId) ?: return@forEach
        var e = store.load(record.id)
        if (e != null && e.isLive && !e.legacy && e.generation == record.generation) {
          val next = EntryTransitions.toSettled(e, EntryTransitions.stateOf(record), record.eventId, record.bytesSent, clock())
          if (!trySave(next)) return@forEach
          repaired += next
          e = next
        }
        journal.ack(listOf(eventId))
        if (record.kind == EventJournal.KIND_ERROR || e == null) return@forEach
        if (e.generation == record.generation && e.settledEventId == record.eventId) {
          store.remove(record.id)
          forgotten += record.id
        }
      }
    }
    forgotten.forEach { scheduler.cancel(it) }
    repaired.filter { it.id !in forgotten }.forEach { events.state(it.toRow()) }
  }

  fun sweep() {
    val now = clock()
    val changed = mutableListOf<QueueEntry>()
    val toForget = mutableListOf<String>()
    val toSchedule = mutableListOf<QueueEntry>()
    val found = mutableListOf<QueueEntry>()
    val legacyIds = mutableListOf<String>()
    val s = settings.load()
    store.locked {
      val records = journal.unacknowledged().groupBy { it.id }
      for (e in store.all()) {
        if (e.legacy) legacyIds += e.id
        if (e.legacy || isWorkerRunning(e.id)) continue
        val own = records[e.id].orEmpty().filter { it.generation == e.generation }
        if (e.isLive) {
          val journaled = EntryTransitions.journaledSettle(e, own, now)
          if (journaled != null) {
            if (trySave(journaled.entry)) {
              journal.ack(journaled.extraEventIds)
              changed += journaled.entry
            }
            continue
          }
          var cur = e
          if (e.state == EntryState.RUNNING) {
            cur = EntryTransitions.toStopped(e, now)
          }
          val paused = s.isPaused(e.key)
          if (paused && cur.state != EntryState.PAUSED) {
            cur = EntryTransitions.toPaused(cur, now)
          } else if (!paused && cur.state == EntryState.PAUSED) {
            cur = EntryTransitions.toResumed(cur, now)
          }
          if (cur !== e) {
            if (trySave(cur)) changed += cur else continue
          }
          if (!paused) {
            toSchedule += cur
            found += e
          }
        } else {
          val orphans = own.filter { it.eventId != e.settledEventId }
          if (orphans.isNotEmpty()) journal.ack(orphans.map { it.eventId })
          val forgettable = e.state == EntryState.COMPLETED || e.state == EntryState.CANCELLED
          if (forgettable && own.none { it.eventId == e.settledEventId }) {
            store.remove(e.id)
            toForget += e.id
          }
        }
      }
    }
    val runs = runCatching { scheduler.libraryRuns() }.getOrNull()
    toForget.forEach { scheduler.cancel(it) }
    toSchedule.forEach { scheduleRun(it, keepWake = true) }
    val counted = store.countLeftovers(legacyIds)
    val removed = store.removeOrphans(counted.orphanDirs, now)
    Diag.info(
      BootSnapshot.MESSAGE,
      BootSnapshot.of(found, runs, now, counted.afterCleanup(removed)),
      replaceUntaken = true,
    )
    changed.forEach { events.state(it.toRow()) }
  }

  private fun trySave(entry: QueueEntry): Boolean = try {
    store.save(entry)
    true
  } catch (e: IOException) {
    Diag.error("could not save '${entry.id}'", e)
    false
  }

  private fun scheduleRun(entry: QueueEntry, keepWake: Boolean = false) {
    val now = clock()
    when (entry.state) {
      EntryState.QUEUED -> {
        val at = entry.nextAttemptAt
        if (at != null && at - now > RetryClassifier.IN_WORKER_BACKOFF_MAX_MS) {
          scheduler.scheduleWake(entry, at, replace = !keepWake)
        } else {
          cancelStaleWake(entry.id)
          scheduler.schedule(entry)
        }
      }
      EntryState.AWAITING_AUTH -> cancelStaleWake(entry.id)
      else -> Unit
    }
  }

  private fun cancelStaleWake(id: String) {
    if (!isWorkerRunning(id)) scheduler.cancelWake(id)
  }

  private class Transformed(val changed: List<QueueEntry>, val failures: Int, val firstFailure: IOException?) {
    fun throwIfFailed(method: String) {
      val e = firstFailure ?: return
      throw QueueException(
        QueueException.E_STORAGE,
        "$method: could not save $failures entries: ${e.message}" + StorageCause.suffix(e, withMessage = false),
        e,
      )
    }
  }

  private fun transformAll(transform: (QueueEntry) -> QueueEntry): Transformed {
    val changed = mutableListOf<QueueEntry>()
    var failures = 0
    var first: IOException? = null
    store.locked {
      store.all().filter { !it.legacy }.forEach { e ->
        try {
          var next: QueueEntry? = null
          store.compute(e.id) { cur ->
            if (cur == null) null else transform(cur).also { if (it !== cur) next = it }
          }
          next?.let { changed += it }
        } catch (error: IOException) {
          failures++
          if (first == null) first = error
        }
      }
    }
    return Transformed(changed, failures, first)
  }
}
