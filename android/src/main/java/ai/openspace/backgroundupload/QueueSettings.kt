package ai.openspace.backgroundupload

import android.content.Context
import com.google.gson.Gson
import java.io.File

/** The configure() retry defaults. A request's `retry` overrides them field by field. */
data class RetryDefaults(
  val baseMs: Long = 1_000,
  val maxMs: Long = 7_200_000,
  val jitter: Double = 0.2,
  val exempt: List<Int> = listOf(404),
  val transient: List<UploadOutcome.TransientRule> = emptyList(),
  val transientContentTypes: List<String> = emptyList(),
)

/** Queue-wide settings. They live next to the entries, in `settings.json`. */
data class QueueSettings(
  /** The queue's Wi-Fi setting. An entry whose descriptor sets wifiOnly ignores it. */
  val wifiOnly: Boolean = false,
  /** The whole-queue pause gate. */
  val paused: Boolean = false,
  /** The keys paused by pause({ keys }). An entry is paused under the gate or its key. */
  val pausedKeys: Set<String> = emptySet(),
  /** +1 per updateHeaders(). A 401 from an attempt sent under an older value re-issues at once. */
  val headerGeneration: Int = 0,
  val retry: RetryDefaults = RetryDefaults(),
) {
  /** Whether an entry of [key] is paused: the gate is on, or its key is in the set. */
  fun isPaused(key: String) = paused || key in pausedKeys

  /** The Wi-Fi rule of one attempt: the entry's own value, else the queue's. */
  fun wifiOnlyFor(entry: QueueEntry) = entry.descriptor?.wifiOnly ?: wifiOnly
}

/**
 * Reads and writes [QueueSettings]. The value is cached after the first read.
 * Workers read it before every attempt, so the cache matters. A corrupt file
 * reads as the defaults.
 */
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

    /** configure().retry → defaults. Absent fields keep the library defaults. */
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
        transientContentTypes = (retry["transientContentTypes"] as? List<*>)?.filterIsInstance<String>()
          ?: d.transientContentTypes,
      )
    }

    /** A malformed rule is dropped, not guessed at. JS validates the shape before it crosses. */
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

  /**
   * True while the file holds an older value than the cache, because a
   * write failed. The next [update] and [saveIfBehind] try again.
   */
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

  /**
   * Applies [transform] to the cache at once, then writes the file. A failed
   * write does not throw: this process uses the new value, a warning is
   * recorded, and the file stays behind until a later write in this process
   * lands. A new process (a background relaunch with no JS) reads the last
   * value that reached the file.
   *
   * A [transform] that changes nothing writes nothing, unless the file is
   * behind. So a call such as setWifiOnly() at every app start does not
   * write on a full disk.
   */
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

  /** Writes the cache when an earlier write failed. The module calls it when the app enters and leaves the foreground. */
  @Synchronized
  fun saveIfBehind() {
    if (isBehind) write(load())
  }

  private fun write(s: QueueSettings) {
    try {
      AtomicFiles.writeText(file, gson.toJson(s))
      isBehind = false
    } catch (e: Exception) {
      // Only the first failure in a row is persisted, so retries on a full
      // disk do not crowd the diagnostic log.
      Diag.warn(
        "could not save the queue settings; this session uses the new value, and the next settings " +
          "call or app foreground tries again" + StorageCause.suffix(e),
        e,
        persist = !isBehind,
      )
      isBehind = true
    }
  }

  // Gson does not run constructors, so absent fields read as null or 0.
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
        // Gson leaves the field null in settings saved before it existed.
        transientContentTypes = r.transientContentTypes ?: d.transientContentTypes,
      ),
    )
  }
}
