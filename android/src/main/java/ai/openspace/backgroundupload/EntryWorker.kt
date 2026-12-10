package ai.openspace.backgroundupload

import android.app.NotificationManager
import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.ForegroundInfo
import androidx.work.WorkInfo
import androidx.work.WorkerParameters
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

open class EntryWorker(protected val context: Context, params: WorkerParameters) :
  CoroutineWorker(context, params) {

  companion object {
    private const val GATE_POLL_MS = 100L
  }

  private val store by lazy { QueueStore.get(context) }
  private val ops by lazy {
    WorkerOps(
      store,
      EventJournal.get(context),
      QueueSettingsStore.get(context),
      EventReporter,
      WorkManagerScheduler(context),
    )
  }
  private val config by lazy { NotificationConfig.load(context) }
  private val notificationManager =
    context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

  @Volatile
  private var connectivity = Connectivity.Ok

  @Volatile
  private var showsNotification = false

  final override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
    val id = inputData.getString(WorkManagerScheduler.ENTRY_ID_KEY) ?: return@withContext Result.success()
    DiagnosticLog.get(context)
    while (!WorkerGate.tryAcquire(id, this@EntryWorker)) delay(GATE_POLL_MS)
    try {
      EntryRun(id, store, ops, host).run()
      Result.success()
    } catch (error: CancellationException) {
      throw error
    } catch (error: Throwable) {
      Diag.error("run of '$id' failed before it could settle; retrying", error)
      Result.retry()
    } finally {
      WorkerGate.release(id, this@EntryWorker)
    }
  }

  private val host = object : TransferHost {
    override fun now() = System.currentTimeMillis()

    override suspend fun sleep(ms: Long) = delay(ms)

    override suspend fun send(request: TransferRequest, onProgress: (Long) -> Unit): UploadResponse =
      transferGate.withPermit(request.highPriority) { okhttpSend(uploadHttpClient, request, onProgress) }

    override fun connectivity(wifiOnly: Boolean): Connectivity {
      connectivity = validateConnectivity(context, wifiOnly)
      updateNotification()
      return connectivity
    }

    override suspend fun foreground(entry: QueueEntry) {
      showsNotification = entry.descriptor?.noNotification == false
      startForeground()
    }

    override fun progressStarted(id: String, total: Long, sent: Long) {
      UploadProgress.add(id, total)
      UploadProgress.set(id, sent)
    }

    override fun progress(id: String, sent: Long, total: Long) {
      UploadProgress.set(id, sent)
      EventReporter.progress(id, sent, total)
      updateNotification()
    }

    override fun progressEnded(id: String, completed: Boolean) {
      if (completed) UploadProgress.complete(id) else UploadProgress.remove(id)
      EventReporter.flushProgress(id)
      EventReporter.dropProgress(id)
    }

    override fun attempt(event: AttemptEvent) = EventReporter.attempt(event)

    override fun stoppedByTimeout() = stopReason == WorkInfo.STOP_REASON_TIMEOUT
  }

  private suspend fun startForeground() {
    if (!showsNotification) return
    try {
      ensureNotificationChannel(notificationManager, config)
      setForeground(getForegroundInfo())
    } catch (error: CancellationException) {
      throw error
    } catch (error: Throwable) {
      if (!isForegroundStartDenied(error)) Diag.warn("foreground start failed; running without it", error)
    }
  }

  private fun updateNotification() {
    if (!showsNotification) return
    runCatching {
      notificationManager.notify(
        config.systemNotificationId,
        buildUploadNotification(context, config, connectivity),
      )
    }
  }

  override suspend fun getForegroundInfo(): ForegroundInfo =
    uploadForegroundInfo(config, buildUploadNotification(context, config, connectivity))
}
