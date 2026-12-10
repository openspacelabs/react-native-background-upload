package ai.openspace.backgroundupload

import android.content.Context
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequest
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.workDataOf
import java.util.concurrent.TimeUnit

interface WorkScheduler {
  fun schedule(entry: QueueEntry)

  fun scheduleWake(entry: QueueEntry, at: Long, replace: Boolean)

  fun cancel(id: String)

  fun cancelWake(id: String)

  fun libraryRuns(): List<PendingRun>
}

data class PendingRun(
  val entryId: String?,
  val state: String,
  val runAttemptCount: Int,
  val nextScheduleAt: Long?,
  val delayed: Boolean,
)

class WorkManagerScheduler(context: Context) : WorkScheduler {
  companion object {
    const val WORK_TAG = "RNFileUploader.v10"
    const val ID_TAG_PREFIX = "RNFileUploaderId:"
    const val ENTRY_ID_KEY = "entryId"
    const val V9_WORK_TAG = "RNFileUploader"

    fun wakeName(id: String) = "$id#wake"

    fun initialDelayMs(at: Long?, now: Long): Long = if (at == null) 0L else (at - now).coerceAtLeast(0L)

    fun hasQueuedSuccessor(states: List<WorkInfo.State>): Boolean =
      states.any { !it.isFinished && it != WorkInfo.State.RUNNING }
  }

  private val workManager = WorkManager.getInstance(context)

  override fun schedule(entry: QueueEntry) {
    val states = workManager.getWorkInfosForUniqueWork(entry.id).get().map { it.state }
    if (hasQueuedSuccessor(states)) return
    workManager
      .beginUniqueWork(entry.id, ExistingWorkPolicy.APPEND_OR_REPLACE, request(entry, 0L))
      .enqueue()
  }

  override fun scheduleWake(entry: QueueEntry, at: Long, replace: Boolean) {
    val delay = initialDelayMs(at, System.currentTimeMillis())
    workManager.enqueueUniqueWork(
      wakeName(entry.id),
      if (replace) ExistingWorkPolicy.REPLACE else ExistingWorkPolicy.KEEP,
      request(entry, delay),
    )
  }

  override fun cancel(id: String) {
    workManager.cancelUniqueWork(id)
    workManager.cancelUniqueWork(wakeName(id))
  }

  override fun cancelWake(id: String) {
    val states = workManager.getWorkInfosForUniqueWork(wakeName(id)).get().map { it.state }
    if (states.any { !it.isFinished }) workManager.cancelUniqueWork(wakeName(id))
  }

  override fun libraryRuns(): List<PendingRun> =
    workManager.getWorkInfosByTag(WORK_TAG).get()
      .filter { !it.state.isFinished }
      .map { info ->
        PendingRun(
          entryId = info.tags.firstOrNull { it.startsWith(ID_TAG_PREFIX) }?.removePrefix(ID_TAG_PREFIX),
          state = info.state.name,
          runAttemptCount = info.runAttemptCount,
          nextScheduleAt = info.nextScheduleTimeMillis.takeIf { it != Long.MAX_VALUE },
          delayed = info.initialDelayMillis > 0,
        )
      }

  fun cancelV9Work() {
    workManager.cancelAllWorkByTag(V9_WORK_TAG)
  }

  private fun request(entry: QueueEntry, delayMs: Long): OneTimeWorkRequest {
    val builder = if (entry.body?.kind == StagedBody.CHUNKED) {
      OneTimeWorkRequestBuilder<ChunkedUploadWorker>()
    } else {
      OneTimeWorkRequestBuilder<UploadWorker>()
    }
    return builder
      .addTag(WORK_TAG)
      .addTag(ID_TAG_PREFIX + entry.id)
      .setInputData(workDataOf(ENTRY_ID_KEY to entry.id))
      .setInitialDelay(delayMs, TimeUnit.MILLISECONDS)
      .build()
  }
}
