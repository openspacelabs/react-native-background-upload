package ai.openspace.backgroundupload

import android.content.Context
import com.google.gson.Gson
import java.io.File

data class RetryDefaults(
  val baseMs: Long = 1_000,
  val maxMs: Long = 7_200_000,
  val jitter: Double = 0.2,
  val exempt: List<Int> = listOf(404),
  val transient: List<UploadOutcome.TransientRule> = emptyList(),
)

data class QueueSettings(
  val wifiOnly: Boolean = false,
  val paused: Boolean = false,
  val pausedKeys: Set<String> = emptySet(),
  val headerGeneration: Int = 0,
  val retry: RetryDefaults = RetryDefaults(),
) {
  fun isPaused(key: String) = paused || key in pausedKeys

  fun wifiOnlyFor(entry: QueueEntry) = entry.descriptor?.wifiOnly ?: wifiOnly
}

class QueueSettingsStore(private val file: File) {

  companion object {
    private val gson = Gson()

    @Volatile
    private var instance: QueueSettingsStore? = null

    fun get(context: Context): QueueSettingsStore =
      instance ?: synchronized(this) {
        instance ?: QueueSettingsStore(File(QueueStore.rootDir(context), "settings.json"))
          .also { instance = it }
      }

    fun retryDefaults(retry: Map<String, Any?>?): RetryDefaults {
      val d = RetryDefaults()
      if (retry == null) return d
      val backoff = retry["backoff"] as? Map<*, *>
      val terminal = retry["terminalHttp"] as? Map<*, *>
      return RetryDefaults(
        baseMs = (backoff?.get("baseMs") as? Number)?.toLong() ?: d.baseMs,
        maxMs = (backoff?.get("maxMs") as? Number)?.toLong() ?: d.maxMs,
        jitter = (backoff?.get("jitter") as? Number)?.toDouble() ?: d.jitter,
        exempt = (terminal?.get("exempt") as? List<*>)?.mapNotNull { (it as? Number)?.toInt() }
          ?: d.exempt,
        transient = (retry["transient"] as? List<*>)?.let { transientRules(it) } ?: d.transient,
      )
    }

    private fun transientRules(raw: List<*>): List<UploadOutcome.TransientRule> = raw.mapNotNull { item ->
      val rule = item as? Map<*, *> ?: return@mapNotNull null
      val status = (rule["status"] as? Number)?.toInt() ?: return@mapNotNull null
      UploadOutcome.TransientRule(
        status = status,
        bodyIncludes = rule["bodyIncludes"] as? String,
        maxRetries = (rule["maxRetries"] as? Number)?.toInt(),
      )
    }
  }

  private var cached: QueueSettings? = null

  @get:Synchronized
  var isBehind = false
    private set

  @Synchronized
  fun load(): QueueSettings {
    cached?.let { return it }
    val read = if (file.exists()) {
      runCatching { gson.fromJson(file.readText(), QueueSettings::class.java) }.getOrNull()
    } else null
    return validated(read).also { cached = it }
  }

  @Synchronized
  fun update(transform: (QueueSettings) -> QueueSettings): QueueSettings {
    val current = load()
    val next = transform(current)
    if (next == current) {
      saveIfBehind()
      return current
    }
    cached = next
    write(next)
    return next
  }

  @Synchronized
  fun saveIfBehind() {
    if (isBehind) write(load())
  }

  private fun write(s: QueueSettings) {
    try {
      AtomicFiles.writeText(file, gson.toJson(s))
      isBehind = false
    } catch (e: Exception) {
      Diag.warn(
        "could not save the queue settings; this session uses the new value, and the next settings " +
          "call or app foreground tries again" + StorageCause.suffix(e),
        e,
        persist = !isBehind,
      )
      isBehind = true
    }
  }

  @Suppress("SENSELESS_COMPARISON", "USELESS_ELVIS", "UNNECESSARY_SAFE_CALL")
  private fun validated(s: QueueSettings?): QueueSettings {
    if (s == null) return QueueSettings()
    val d = RetryDefaults()
    val r = s.retry
    return QueueSettings(
      wifiOnly = s.wifiOnly,
      paused = s.paused,
      pausedKeys = s.pausedKeys?.toSet() ?: emptySet(),
      headerGeneration = s.headerGeneration,
      retry = if (r == null) d else RetryDefaults(
        baseMs = if (r.baseMs > 0) r.baseMs else d.baseMs,
        maxMs = if (r.maxMs > 0) r.maxMs else d.maxMs,
        jitter = r.jitter,
        exempt = r.exempt ?: d.exempt,
        transient = r.transient ?: d.transient,
      ),
    )
  }
}
