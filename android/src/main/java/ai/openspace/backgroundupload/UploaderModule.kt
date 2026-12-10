package ai.openspace.backgroundupload

import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.LifecycleEventListener
import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReadableArray
import com.facebook.react.bridge.ReadableMap
import com.facebook.react.bridge.WritableArray
import com.facebook.react.bridge.WritableMap
import com.facebook.react.common.LifecycleState
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit

class UploaderModule(context: ReactApplicationContext) :
  NativeRNFileUploaderSpec(context), LifecycleEventListener {

  companion object {
    const val NAME = "RNFileUploader"
    const val TAG = "RNFileUploader.UploaderModule"

    private const val IMPORT_WAIT_MS = 2_000L

    @Volatile
    var instance: UploaderModule? = null
      private set

    val queueExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
      Thread(r, "RNFileUploader.queue")
    }
  }

  private val diagnostics = DiagnosticLog.get(context)
  private val store = QueueStore.get(context)
  private val journal = EventJournal.get(context)
  private val settings = QueueSettingsStore.get(context)
  private val scheduler = WorkManagerScheduler(context)
  private val controller = QueueController(store, journal, settings, EventReporter, scheduler)

  private val importDone: Future<Boolean>

  init {
    instance = this
    importDone = queueExecutor.submit<Boolean> {
      runCatching { LegacyImport.runOnce(context, store) }
        .onFailure { Diag.error("v9 import failed", it) }
        .getOrDefault(true)
    }
    queueExecutor.execute {
      if (runCatching { importDone.get() }.getOrDefault(false)) {
        runCatching { scheduler.cancelV9Work() }.onFailure { Diag.error("v9 work cancel failed", it) }
      }
      runCatching { controller.sweep() }.onFailure { Diag.error("boot sweep failed", it) }
    }
    context.addLifecycleEventListener(this)
  }

  override fun onHostResume() {
    queueExecutor.execute { settings.saveIfBehind() }
  }

  override fun onHostPause() {
    queueExecutor.execute { settings.saveIfBehind() }
  }

  override fun onHostDestroy() = Unit

  @Volatile
  private var invalidated = false

  override fun invalidate() {
    invalidated = true
    journal.stopListening(this)
    reactApplicationContext.removeLifecycleEventListener(this)
    if (instance === this) instance = null
    super.invalidate()
  }

  override fun getName(): String = NAME

  fun isForeground(): Boolean = reactApplicationContext.lifecycleState == LifecycleState.RESUMED

  fun emitState(params: WritableMap) = safeEmit { emitOnState(params) }

  fun emitProgress(params: WritableMap) = safeEmit { emitOnProgress(params) }

  fun emitAttempt(params: WritableMap) = safeEmit { emitOnAttempt(params) }

  fun emitSettled(params: WritableMap) = safeEmit { emitOnSettled(params) }

  fun emitNotification(params: WritableMap) = safeEmit { emitOnNotification(params) }

  private inline fun safeEmit(emit: () -> Unit) {
    try {
      emit()
    } catch (exc: NullPointerException) {
      Diag.warn("live event dropped (no event emitter; New Architecture required)", persist = false)
    } catch (exc: Throwable) {
      Diag.error("failed to emit live event", exc)
    }
  }

  private fun onQueue(promise: Promise, block: () -> Any?) {
    queueExecutor.execute {
      try {
        promise.resolve(block())
      } catch (e: QueueException) {
        promise.reject(e.code, e.message, e)
      } catch (e: EntryParsing.InvalidEntryException) {
        promise.reject(QueueException.E_INVALID, e.message, e)
      } catch (e: Throwable) {
        Diag.error("queue operation failed", e)
        promise.reject(QueueException.E_STORAGE, StorageCause.rejectMessage(e), e)
      }
    }
  }

  override fun configure(options: ReadableMap) {
    NotificationConfig.save(reactApplicationContext, NotificationConfig.fromReadableMap(options))
    @Suppress("UNCHECKED_CAST")
    val retry = JsonBridge.valueOf(options, "retry") as? Map<String, Any?>
    val defaults = QueueSettingsStore.retryDefaults(retry)
    queueExecutor.execute {
      runCatching { controller.configureRetry(defaults) }
        .onFailure { Diag.error("could not save the retry defaults", it) }
    }
  }

  override fun enqueue(entry: ReadableMap, promise: Promise) {
    val parsed = try {
      EntryParsing.parse(entry)
    } catch (e: EntryParsing.InvalidEntryException) {
      promise.reject(QueueException.E_INVALID, e.message, e)
      return
    }
    onQueue(promise) { controller.enqueue(parsed) }
  }

  override fun pause(scope: ReadableMap?, promise: Promise) {
    val keys = try {
      EntryParsing.scopeKeys(scope)
    } catch (e: EntryParsing.InvalidEntryException) {
      promise.reject(QueueException.E_INVALID, e.message, e)
      return
    }
    onQueue(promise) { controller.pause(keys); null }
  }

  override fun resume(scope: ReadableMap?, promise: Promise) {
    val keys = try {
      EntryParsing.scopeKeys(scope)
    } catch (e: EntryParsing.InvalidEntryException) {
      promise.reject(QueueException.E_INVALID, e.message, e)
      return
    }
    onQueue(promise) { controller.resume(keys); null }
  }

  override fun cancel(id: String, promise: Promise) = onQueue(promise) { controller.cancel(id); null }

  override fun setWifiOnly(enabled: Boolean, promise: Promise) =
    onQueue(promise) { controller.setWifiOnly(enabled); null }

  override fun updateHeaders(patch: ReadableMap, promise: Promise) {
    val headers = try {
      EntryParsing.headerPatch(patch)
    } catch (e: EntryParsing.InvalidEntryException) {
      promise.reject(QueueException.E_INVALID, e.message, e)
      return
    }
    onQueue(promise) { controller.updateHeaders(headers); null }
  }

  override fun getRequests(): WritableArray {
    runCatching { importDone.get(IMPORT_WAIT_MS, TimeUnit.MILLISECONDS) }
    val out = Arguments.createArray()
    RequestIndex.shared.snapshot().forEach { out.pushMap(JsonBridge.toWritableMap(it.toMap())) }
    return out
  }

  override fun getUnacknowledgedEvents(promise: Promise) {
    onQueue(promise) {
      val out = Arguments.createArray()
      controller.unacknowledged(this) { !invalidated }.forEach { out.pushMap(it.toWritableMap()) }
      out
    }
  }

  override fun takeDiagnostics(promise: Promise) {
    onQueue(promise) {
      val out = Arguments.createArray()
      diagnostics.drain().forEach { out.pushMap(JsonBridge.toWritableMap(it.toMap())) }
      out
    }
  }

  override fun ackEvents(ids: ReadableArray, promise: Promise) {
    val eventIds = (0 until ids.size()).mapNotNull { runCatching { ids.getString(it) }.getOrNull() }
    onQueue(promise) { controller.ack(eventIds); null }
  }
}
