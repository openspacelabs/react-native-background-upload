package ai.openspace.backgroundupload

import kotlinx.coroutines.CancellationException
import okhttp3.RequestBody
import java.io.IOException
import java.util.UUID
import kotlin.math.min

internal class EntryRun(
  val entryId: String,
  val store: QueueStore,
  val ops: WorkerOps,
  val host: TransferHost,
) {
  class ParkException(val headerGeneration: Int) : Exception("awaiting auth")

  class BackoffException(val nextAttemptAt: Long, val streak: Int) : Exception("released for backoff")

  class PausedException : Exception("paused")

  sealed class AttemptResult {
    data class Accepted(val response: UploadResponse) : AttemptResult()

    data class Auth(val headerGeneration: Int, val reissue: Boolean) : AttemptResult()

    object Transient : AttemptResult()

    data class Terminal(val errorKind: String, val message: String, val response: UploadResponse?) : AttemptResult()
  }

  class Attempt(
    val entry: QueueEntry,
    val url: String,
    val policy: RetryClassifier.Policy,
    val result: AttemptResult,
  ) {
    val method: String get() = entry.descriptor!!.method
  }

  companion object {
    const val CONNECTIVITY_POLL_MS = 10_000L

    private const val WAIT_POLL_MS = 10_000L

    fun headersFor(d: Descriptor, part: Part?, requestId: String): Map<String, String> {
      val withPart = if (part == null) d.headers else HeaderMap.merge(d.headers, part.headers)
      return HeaderMap.merge(withPart, mapOf("X-Request-Id" to requestId))
    }
  }

  var generation = 0
    private set

  @Volatile
  var liveBytes = 0L
    private set

  suspend fun run() {
    val initial = store.load(entryId) ?: return
    if (initial.legacy) return
    if (initial.state != EntryState.QUEUED && initial.state != EntryState.RUNNING) return
    if (ops.settings().isPaused(initial.key)) return
    if (!waitUntilDue(initial)) return
    val entry = ops.begin(entryId) ?: return
    generation = entry.generation

    var current = entry
    var first = true
    while (true) {
      try {
        if (!first) current = ops.latest(entryId, generation)
        first = false
        host.foreground(current)
        val settlement = transfer(current)
        endProgress(completed = settlement is Settlement.Completed)
        ops.settle(entryId, generation, settlement)
        return
      } catch (park: ParkException) {
        endProgress(completed = false)
        if (ops.park(entryId, generation, park.headerGeneration) != WorkerOps.ParkResult.REISSUE) return
      } catch (backoff: BackoffException) {
        endProgress(completed = false)
        ops.release(entryId, generation, backoff.nextAttemptAt, backoff.streak)
        return
      } catch (error: NotOwnedException) {
        endProgress(completed = false)
        return
      } catch (error: PausedException) {
        endProgress(completed = false)
        return
      } catch (error: CancellationException) {
        endProgress(completed = false)
        if (host.stoppedByTimeout()) releaseAfterTimeout() else ops.stopped(entryId, generation)
        throw error
      } catch (error: IOException) {
        endProgress(completed = false)
        ops.stopped(entryId, generation)
        throw error
      } catch (error: Throwable) {
        endProgress(completed = false)
        val d = current.descriptor
        ops.settle(
          entryId,
          generation,
          Settlement.Failed(
            errorKind = "unknown",
            message = error.message ?: error.javaClass.simpleName,
            response = null,
            partIndex = null,
            url = d?.reportUrl ?: "",
            method = d?.method ?: "POST",
            bytesSent = liveBytesOf(current),
          ),
        )
        return
      }
    }
  }

  private suspend fun transfer(entry: QueueEntry): Settlement =
    if (entry.body?.kind == StagedBody.CHUNKED) ChunkedTransfer(this).run(entry)
    else SimpleTransfer(this).run(entry)

  private fun liveBytesOf(entry: QueueEntry): Long? =
    if (entry.body?.kind == StagedBody.CHUNKED) null else liveBytes

  private fun releaseAfterTimeout() {
    runCatching {
      val e = store.load(entryId)
      if (!EntryTransitions.isOwnedRun(e, generation)) return
      val streak = e!!.backoffStreak + 1
      val backoff = RetryClassifier.backoffMs(policy(e), streak)
      ops.release(entryId, generation, host.now() + backoff, streak)
    }.onFailure { Diag.error("could not release '$entryId' after a timeout stop", it) }
  }

  private suspend fun waitUntilDue(initial: QueueEntry): Boolean {
    var e = initial
    while (true) {
      val at = e.nextAttemptAt ?: return true
      val remaining = at - host.now()
      if (remaining <= 0) return true
      if (remaining > RetryClassifier.IN_WORKER_BACKOFF_MAX_MS) return false
      host.sleep(min(remaining, WAIT_POLL_MS))
      e = store.load(entryId) ?: return false
      if (e.state != EntryState.QUEUED && e.state != EntryState.RUNNING) return false
    }
  }

  suspend fun waitForNetwork() {
    while (true) {
      val s = ops.settings()
      val entry = ops.latest(entryId, generation)
      if (s.isPaused(entry.key)) throw PausedException()
      if (host.connectivity(s.wifiOnlyFor(entry)) == Connectivity.Ok) return
      host.sleep(CONNECTIVITY_POLL_MS)
    }
  }

  fun policy(entry: QueueEntry) =
    RetryClassifier.policy(ops.settings().retry, entry.descriptor?.retry)

  suspend fun attempt(
    partIndex: Int?,
    body: (Descriptor, Part?) -> RequestBody?,
    onProgress: (Long) -> Unit,
    fileExists: () -> Boolean,
  ): Attempt {
    val requestId = UUID.randomUUID().toString()
    val entry = ops.recordAttempt(entryId, generation, requestId)
    val headerGeneration = entry.headerGeneration
    val d = entry.descriptor!!
    val part = partIndex?.let { d.parts!![it] }
    val url = part?.url ?: d.url!!
    val policy = policy(entry)

    val response = try {
      host.send(TransferRequest(url, d.method, headersFor(d, part, requestId), body(d, part), d.highPriority), onProgress)
    } catch (error: CancellationException) {
      throw error
    } catch (error: Throwable) {
      val verdict = RetryClassifier.classifyFailure(error, runCatching(fileExists).getOrDefault(true))
      host.attempt(
        AttemptEvent.ofFailure(
          entry, requestId, url, partIndex, RetryClassifier.failureKind(verdict),
          error.message ?: error.javaClass.simpleName, host.now(),
        ),
      )
      val result = if (verdict is RetryClassifier.Verdict.Terminal) {
        AttemptResult.Terminal(verdict.errorKind, verdict.message, null)
      } else AttemptResult.Transient
      return Attempt(entry, url, policy, result)
    }

    val hits = (if (part != null) part.transientHitsByRule else entry.transientHitsByRule) ?: emptyMap()
    var verdict = RetryClassifier.classifyResponse(
      response.code, response.body, d.accept, policy.exempt, policy.transient, hits,
    )
    val rule = (verdict as? RetryClassifier.Verdict.Transient)?.rule
    if (rule != null) {
      if (!ops.recordTransientHit(entryId, generation, part?.start, rule)) {
        verdict = RetryClassifier.Verdict.Terminal("http", "HTTP ${response.code}")
      }
    }
    host.attempt(
      AttemptEvent.ofResponse(
        entry, requestId, url, partIndex, response, verdict == RetryClassifier.Verdict.Accepted, host.now(),
      ),
    )
    val result = when (verdict) {
      RetryClassifier.Verdict.Accepted -> AttemptResult.Accepted(response)
      RetryClassifier.Verdict.Auth ->
        AttemptResult.Auth(headerGeneration, ops.hasNewerHeaders(entryId, generation, headerGeneration))
      is RetryClassifier.Verdict.Transient -> AttemptResult.Transient
      is RetryClassifier.Verdict.Terminal -> AttemptResult.Terminal("http", verdict.message, response)
    }
    return Attempt(entry, url, policy, result)
  }

  suspend fun backoffOrRelease(policy: RetryClassifier.Policy, streak: Int) {
    val backoff = RetryClassifier.backoffMs(policy, streak)
    val now = host.now()
    if (backoff <= RetryClassifier.IN_WORKER_BACKOFF_MAX_MS) {
      ops.backingOff(entryId, generation, now + backoff)
      host.sleep(backoff)
      return
    }
    throw BackoffException(now + backoff, streak)
  }

  fun progressStarted(total: Long, sent: Long) {
    liveBytes = sent
    host.progressStarted(entryId, total, sent)
  }

  fun reportProgress(sent: Long, total: Long) {
    liveBytes = sent
    host.progress(entryId, sent, total)
  }

  private fun endProgress(completed: Boolean) = host.progressEnded(entryId, completed)
}
