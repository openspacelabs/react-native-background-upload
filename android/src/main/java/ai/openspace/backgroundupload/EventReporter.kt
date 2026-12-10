package ai.openspace.backgroundupload

import com.facebook.react.bridge.Arguments

interface QueueEvents {
  fun state(row: RequestRow)

  fun settled(record: EventJournal.SettledRecord, listener: Any)
}

object EventReporter : QueueEvents {

  private val throttle = ProgressThrottle { id, sent, total ->
    val module = UploaderModule.instance ?: return@ProgressThrottle
    module.emitProgress(Arguments.createMap().apply {
      putString("id", id)
      putDouble("bytesSent", sent.toDouble())
      putDouble("totalBytes", total.toDouble())
    })
  }

  override fun state(row: RequestRow) {
    val module = UploaderModule.instance ?: return
    module.emitState(JsonBridge.toWritableMap(row.toMap()))
  }

  override fun settled(record: EventJournal.SettledRecord, listener: Any) {
    val module = listener as? UploaderModule ?: return
    module.emitSettled(record.toWritableMap())
  }

  fun progress(id: String, sent: Long, total: Long) {
    RequestIndex.shared.setBytes(id, sent)
    throttle.offer(id, sent, total, isForeground())
  }

  fun flushProgress(id: String) = throttle.flush(id)

  fun dropProgress(id: String) = throttle.drop(id)

  fun attempt(event: AttemptEvent) {
    val module = UploaderModule.instance ?: return
    module.emitAttempt(event.toWritableMap())
  }

  fun notification() {
    val module = UploaderModule.instance ?: return
    module.emitNotification(Arguments.createMap())
  }

  private fun isForeground(): Boolean =
    runCatching { UploaderModule.instance?.isForeground() == true }.getOrDefault(false)
}
