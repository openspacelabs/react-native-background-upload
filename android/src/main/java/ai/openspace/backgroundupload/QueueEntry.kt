package ai.openspace.backgroundupload

import com.google.gson.annotations.SerializedName

enum class EntryState(val wire: String) {
  @SerializedName("queued") QUEUED("queued"),
  @SerializedName("running") RUNNING("running"),
  @SerializedName("awaiting-auth") AWAITING_AUTH("awaiting-auth"),
  @SerializedName("paused") PAUSED("paused"),
  @SerializedName("completed") COMPLETED("completed"),
  @SerializedName("error") ERROR("error"),
  @SerializedName("cancelled") CANCELLED("cancelled");

  val isLive get() = this == QUEUED || this == RUNNING || this == AWAITING_AUTH || this == PAUSED
}

data class FormPart(
  val name: String,
  val contentType: String,
  val string: String?,
  val path: String?,
  val fileName: String?,
)

data class RetryOverride(
  val baseMs: Long?,
  val maxMs: Long?,
  val jitter: Double?,
  val exempt: List<Int>?,
  val transient: List<UploadOutcome.TransientRule>? = null,
)

data class Descriptor(
  val url: String?,
  val method: String,
  val headers: Map<String, String>,
  val dataJson: String?,
  val form: List<FormPart>?,
  val file: String?,
  val parts: List<Part>?,
  val accept: List<UploadOutcome.AcceptRule>,
  val retry: RetryOverride?,
  val noNotification: Boolean,
  val wifiOnly: Boolean? = null,
  val highPriority: Boolean = false,
) {
  val bodyKind: String
    get() = when {
      parts != null -> StagedBody.CHUNKED
      file != null -> StagedBody.FILE
      form != null -> StagedBody.MULTIPART
      dataJson != null -> StagedBody.JSON
      else -> StagedBody.NONE
    }

  val reportUrl: String get() = url ?: parts?.lastOrNull()?.url ?: ""
}

data class StagedBody(
  val kind: String,
  val fileName: String?,
  val boundary: String?,
  val totalBytes: Long,
) {
  companion object {
    const val NONE = "none"
    const val JSON = "json"
    const val MULTIPART = "multipart"
    const val FILE = "file"
    const val CHUNKED = "chunked"
  }
}

data class QueueEntry(
  val id: String,
  val key: String,
  val varsJson: String,
  val descriptor: Descriptor?,
  val body: StagedBody?,
  val state: EntryState,
  val attempts: Int,
  val bytesSent: Long,
  val totalBytes: Long,
  val expiresAt: Long = NO_DEADLINE,
  val createdAt: Long,
  val updatedAt: Long,
  val nextAttemptAt: Long? = null,
  val backoffStreak: Int = 0,
  val headerGeneration: Int = 0,
  val parkedGeneration: Int? = null,
  val generation: Int = 1,
  val settledEventId: String? = null,
  val lastRequestId: String? = null,
  val legacy: Boolean = false,
  val transientHitsByRule: Map<String, Int>? = null,
) {
  companion object {
    const val NO_DEADLINE = Long.MAX_VALUE
  }

  val isLive get() = state.isLive
  val isSettled get() = !state.isLive

  fun toRow() = RequestRow(
    id = id,
    key = key,
    varsJson = varsJson,
    state = state.wire,
    bytesSent = bytesSent,
    totalBytes = totalBytes,
    attempts = attempts,
    updatedAt = updatedAt,
    nextAttemptAt = nextAttemptAt,
    createdAt = createdAt,
  )

  fun sameBodyAs(incoming: Descriptor): Boolean {
    val stored = descriptor ?: return false
    if (stored.bodyKind != incoming.bodyKind) return false
    if (stored.method != incoming.method) return false
    return when (stored.bodyKind) {
      StagedBody.CHUNKED -> ChunkedParts.sameParts(stored.parts!!, incoming.parts!!)
      StagedBody.FILE -> stored.url == incoming.url && stored.file == incoming.file
      StagedBody.MULTIPART -> stored.url == incoming.url && stored.form == incoming.form
      StagedBody.JSON -> stored.url == incoming.url && stored.dataJson == incoming.dataJson
      else -> stored.url == incoming.url
    }
  }

  fun withHeadersPatched(patch: Map<String, String>, generation: Int): QueueEntry {
    val d = descriptor ?: return copy(headerGeneration = generation)
    return copy(
      descriptor = d.copy(
        headers = HeaderMap.merge(d.headers, patch),
        parts = d.parts?.map { part ->
          val shared = patch.filterKeys { name -> HeaderMap.contains(part.headers, name) }
          if (shared.isEmpty()) part else part.copy(headers = HeaderMap.merge(part.headers, shared))
        },
      ),
      headerGeneration = generation,
    )
  }
}

class RequestRow(
  val id: String,
  val key: String,
  val varsJson: String,
  val state: String,
  val bytesSent: Long,
  val totalBytes: Long,
  val attempts: Int,
  val updatedAt: Long,
  val nextAttemptAt: Long?,
  val createdAt: Long,
) {
  val vars: Any? by lazy { runCatching { JsonBridge.parse(varsJson) }.getOrNull() }

  fun withBytes(sent: Long) = RequestRow(
    id, key, varsJson, state, sent, totalBytes, attempts, updatedAt, nextAttemptAt, createdAt,
  )

  fun toMap(): Map<String, Any?> = LinkedHashMap<String, Any?>().apply {
    put("id", id)
    put("key", key)
    put("vars", vars)
    put("state", state)
    put("bytesSent", bytesSent.toDouble())
    put("totalBytes", totalBytes.toDouble())
    put("attempts", attempts.toDouble())
    put("updatedAt", updatedAt.toDouble())
    nextAttemptAt?.let { put("nextAttemptAt", it.toDouble()) }
  }
}

object HeaderMap {
  fun contains(headers: Map<String, String>, name: String) =
    headers.keys.any { it.equals(name, ignoreCase = true) }

  fun get(headers: Map<String, String>, name: String): String? =
    headers.entries.firstOrNull { it.key.equals(name, ignoreCase = true) }?.value

  fun merge(base: Map<String, String>, over: Map<String, String>): Map<String, String> {
    val out = LinkedHashMap<String, String>()
    base.forEach { (k, v) -> if (!contains(over, k)) out[k] = v }
    out.putAll(over)
    return out
  }

  fun without(headers: Map<String, String>, name: String): Map<String, String> =
    headers.filterKeys { !it.equals(name, ignoreCase = true) }
}
