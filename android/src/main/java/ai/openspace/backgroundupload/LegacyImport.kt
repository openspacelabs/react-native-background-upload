package ai.openspace.backgroundupload

import android.content.Context
import com.google.gson.Gson
import java.io.File

object LegacyImport {
  const val MARKER = "v9-imported"
  const val KEY = "legacy"
  const val V9_JOURNAL_DIR = "rnbgupload-events"

  data class V9Entry(
    val eventId: String?,
    val uploadId: String?,
    val type: String?,
    val timestamp: Long?,
  )

  private val gson = Gson()

  fun runOnce(context: Context, store: QueueStore): Boolean =
    runOnce(File(QueueStore.rootDir(context), MARKER), File(context.filesDir, V9_JOURNAL_DIR), store)

  internal fun runOnce(marker: File, v9Dir: File, store: QueueStore): Boolean {
    if (marker.exists()) return false
    val complete = import(v9Dir, store)
    if (complete) {
      runCatching { AtomicFiles.writeText(marker, "1") }
        .onFailure { Diag.error("could not write the v9 import marker", it) }
    }
    return true
  }

  internal fun import(v9Dir: File, store: QueueStore): Boolean {
    val files = v9Dir.listFiles { f -> f.extension == "json" } ?: return true
    val read = files.mapNotNull { f ->
      val entry = runCatching { gson.fromJson(f.readText(), V9Entry::class.java) }.getOrNull()
      if (entry == null) {
        Diag.warn("v9 journal file unreadable, skipped: ${f.name}")
        f.delete()
        null
      } else f to entry
    }
    var complete = true
    read.groupBy { it.second.uploadId }.forEach { (uploadId, group) ->
      val newest = group.maxByOrNull { it.second.timestamp ?: 0L }!!.second
      val row = if (uploadId == null) null else legacyRow(newest)
      val saved = when {
        row == null -> true
        store.load(row.id) != null -> true
        else -> runCatching { store.save(row) }.isSuccess
      }
      if (saved) group.forEach { it.first.delete() } else complete = false
    }
    return complete
  }

  internal fun legacyRow(entry: V9Entry): QueueEntry? {
    val id = entry.uploadId ?: return null
    val state = when (entry.type) {
      "completed" -> EntryState.COMPLETED
      "error" -> EntryState.ERROR
      "cancelled" -> EntryState.CANCELLED
      else -> return null
    }
    val at = entry.timestamp ?: 0L
    return QueueEntry(
      id = id,
      key = KEY,
      varsJson = "null",
      descriptor = null,
      body = null,
      state = state,
      attempts = 0,
      bytesSent = 0,
      totalBytes = 0,
      createdAt = at,
      updatedAt = at,
      generation = 1,
      legacy = true,
    )
  }
}
