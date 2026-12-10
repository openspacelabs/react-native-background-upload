package ai.openspace.backgroundupload

import android.util.Log

internal object Diag {
  const val TAG = "RNFileUploader"

  @Volatile
  var log: DiagnosticLog? = null

  var clock: () -> Long = System::currentTimeMillis

  fun warn(message: String, error: Throwable? = null, persist: Boolean = true) {
    runCatching { Log.w(TAG, message, error) }
    if (persist) record(DiagnosticLog.WARN, message, error, null)
  }

  fun error(message: String, error: Throwable? = null) {
    runCatching { Log.e(TAG, message, error) }
    record(DiagnosticLog.ERROR, message, error, null)
  }

  fun info(message: String, data: Map<String, Any?>, replaceUntaken: Boolean = false) {
    runCatching { Log.i(TAG, "$message $data") }
    record(DiagnosticLog.INFO, message, null, data, replaceUntaken)
  }

  private fun record(
    level: String,
    message: String,
    error: Throwable?,
    data: Map<String, Any?>?,
    replaceUntaken: Boolean = false,
  ) {
    val target = log ?: return
    runCatching {
      val record = DiagnosticLog.Record(clock(), level, message, DiagnosticLog.describe(error), data)
      if (replaceUntaken) target.replace(record) else target.append(record)
    }
  }
}
