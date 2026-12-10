package ai.openspace.backgroundupload

import android.content.Context
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import java.io.File

class DiagnosticLog(private val file: File) {

  data class Record(
    val at: Long,
    val level: String,
    val message: String,
    val error: String? = null,
    val data: Map<String, Any?>? = null,
  ) {
    fun toMap(): Map<String, Any?> = mapOf(
      "at" to at,
      "level" to level,
      "message" to message,
      "error" to error,
      "data" to data,
    )
  }

  companion object {
    const val MAX_RECORDS = 50
    const val INFO = "info"
    const val WARN = "warn"
    const val ERROR = "error"

    private val gson = Gson()
    private val listType = object : TypeToken<List<Record>>() {}.type

    @Volatile
    private var instance: DiagnosticLog? = null

    fun get(context: Context): DiagnosticLog =
      instance ?: synchronized(this) {
        instance ?: DiagnosticLog(File(QueueStore.rootDir(context), "diagnostics.json"))
          .also {
            instance = it
            Diag.log = it
          }
      }

    fun describe(error: Throwable?): String? =
      error?.let { "${it.javaClass.name}: ${it.message ?: ""}".trimEnd(' ', ':') }
  }

  private var cached: List<Record>? = null

  private fun records(): List<Record> = cached ?: read().also { cached = it }

  @Synchronized
  fun append(record: Record) {
    runCatching {
      val next = (records() + record).takeLast(MAX_RECORDS)
      cached = next
      AtomicFiles.writeText(file, gson.toJson(next))
    }
  }

  @Synchronized
  fun replace(record: Record) {
    runCatching {
      val kept = records().filterNot { it.level == record.level && it.message == record.message }
      val next = (kept + record).takeLast(MAX_RECORDS)
      cached = next
      AtomicFiles.writeText(file, gson.toJson(next))
    }
  }

  @Synchronized
  fun drain(): List<Record> {
    val records = records()
    cached = emptyList()
    if (records.isNotEmpty()) {
      runCatching { if (!file.delete()) AtomicFiles.writeText(file, "[]") }
    }
    return records
  }

  private fun read(): List<Record> {
    if (!file.exists()) return emptyList()
    return runCatching { gson.fromJson<List<Record>>(file.readText(), listType) }
      .getOrNull()
      .orEmpty()
      .filter {
        @Suppress("SENSELESS_COMPARISON")
        it != null && it.level != null && it.message != null
      }
  }
}
