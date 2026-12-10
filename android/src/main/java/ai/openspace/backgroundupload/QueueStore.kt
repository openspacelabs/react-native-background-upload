package ai.openspace.backgroundupload

import android.content.Context
import com.google.gson.Gson
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.util.Base64

class QueueStore(private val dir: File, private val index: RequestIndex = RequestIndex()) {

  companion object {
    const val ENTRY_FILE = "entry.json"
    const val V9_MANIFEST_FILE = "manifest.json"
    const val MAX_UNOWNED_IDS = 100
    val V9_MANIFEST_FILES = setOf(V9_MANIFEST_FILE, "manifest.tmp")
    const val BLOB_FILE = "blob"
    const val ORPHAN_MIN_AGE_MS = 24L * 60 * 60 * 1000

    private val COPIED_BODY = Regex("""(body-\d+\.(json|multipart)|file-\d+)(\.tmp)?""")

    fun isCopiedBodyFile(name: String): Boolean = COPIED_BODY.matches(name)

    private val gson = Gson()

    @Volatile
    private var instance: QueueStore? = null

    fun rootDir(context: Context) = File(context.filesDir, "rnbgupload-chunked")

    fun get(context: Context): QueueStore =
      instance ?: synchronized(this) {
        instance ?: QueueStore(rootDir(context), RequestIndex.shared)
          .also { it.loadIndex() }
          .also { instance = it }
      }
  }

  init {
    dir.mkdirs()
  }

  @Synchronized
  fun loadIndex() {
    index.replaceAll(all().map { it.toRow() })
  }

  fun entryDir(id: String) =
    File(dir, Base64.getUrlEncoder().withoutPadding().encodeToString(id.toByteArray()))

  fun idOf(name: String): String? {
    val id = runCatching { String(Base64.getUrlDecoder().decode(name), Charsets.UTF_8) }.getOrNull()
    return id?.takeIf { entryDir(it).name == name }
  }

  fun blobFile(id: String) = File(entryDir(id), BLOB_FILE)

  fun bodyFile(entry: QueueEntry): File? =
    entry.body?.fileName?.let { File(entryDir(entry.id), it) }

  private fun entryFile(id: String) = File(entryDir(id), ENTRY_FILE)

  fun <T> locked(block: () -> T): T = synchronized(this) { block() }

  @Synchronized
  fun load(id: String): QueueEntry? = read(entryFile(id))

  @Synchronized
  fun save(entry: QueueEntry) {
    AtomicFiles.writeText(entryFile(entry.id), gson.toJson(entry))
    index.put(entry.toRow())
  }

  @Synchronized
  fun compute(id: String, transform: (QueueEntry?) -> QueueEntry?): QueueEntry? {
    val current = load(id)
    val next = transform(current)
    if (next != null && next !== current) save(next)
    return next
  }

  @Synchronized
  fun update(id: String, transform: (QueueEntry) -> QueueEntry): QueueEntry? =
    runCatching {
      val current = load(id) ?: return null
      val next = transform(current)
      if (next !== current) save(next)
      next
    }.getOrNull()

  @Synchronized
  fun remove(id: String) {
    entryFile(id).delete()
    entryDir(id).deleteRecursively()
    index.remove(id)
  }

  @Synchronized
  fun removeUnowned(id: String) {
    if (id.isEmpty()) return
    val d = entryDir(id)
    if (isUnowned(d) && !d.deleteRecursively()) {
      Diag.warn("could not delete the unowned files of '$id'")
    }
  }

  private fun isUnowned(d: File) = d.isDirectory && !File(d, ENTRY_FILE).exists()

  internal var beforeOrphanRemoval: (File) -> Unit = {}

  internal var beforeCountListing: (File) -> Unit = {}

  fun countLeftovers(legacyIds: Collection<String>): Leftovers {
    var legacyBytes = 0L
    var v9Dirs = 0
    var v9Bytes = 0L
    val v9Ids = mutableListOf<String>()
    var orphanDirs = 0
    var orphanBytes = 0L
    val orphanList = mutableListOf<File>()
    try {
      val dirs = dir.listFiles()
      if (dirs == null) Diag.warn("leftover count: could not list the queue directory")
      dirs?.forEach { d ->
        if (!isUnowned(d)) return@forEach
        beforeCountListing(d)
        val files = d.listFiles()
        if (files == null) {
          if (d.exists()) Diag.warn("leftover count: could not list ${d.name}")
          return@forEach
        }
        if (files.isEmpty()) return@forEach
        val size = files.sumOf { if (it.isFile) it.length() else 0L }
        if (files.any { it.name in V9_MANIFEST_FILES }) {
          v9Dirs++
          v9Bytes += size
          val id = idOf(d.name)
          if (id == null) Diag.warn("leftover count: no id encodes to the directory ${d.name}") else v9Ids += id
        } else {
          orphanDirs++
          orphanBytes += size
          orphanList += d
        }
      }
      legacyIds.forEach { id ->
        val d = entryDir(id)
        if (isUnowned(d)) return@forEach
        legacyBytes += (V9_MANIFEST_FILES + BLOB_FILE).sumOf { name ->
          File(d, name).let { if (it.isFile) it.length() else 0L }
        }
      }
    } catch (error: Exception) {
      Diag.warn("leftover count stopped early; the counts are partial", error)
    }
    return Leftovers(
      V9Leftovers(legacyIds.size, legacyBytes, v9Dirs, v9Bytes, v9Ids.sorted().take(MAX_UNOWNED_IDS)),
      Orphans(orphanDirs, orphanBytes),
      orphanList,
    )
  }

  fun removeOrphans(dirs: List<File>, now: Long): Orphans {
    var removedDirs = 0
    var removedBytes = 0L
    for (d in dirs) {
      try {
        beforeOrphanRemoval(d)
        val (bytes, gone) = removeOrphan(d, now) ?: continue
        removedBytes += bytes
        if (gone) removedDirs++
      } catch (error: Exception) {
        Diag.warn("orphan cleanup: could not check ${d.name}", error)
      }
    }
    return Orphans(0, 0, removedDirs, removedBytes)
  }

  @Synchronized
  private fun removeOrphan(d: File, now: Long): Pair<Long, Boolean>? {
    if (!d.isDirectory || !isUnowned(d)) return null
    val files = d.listFiles() ?: return null
    if (files.isEmpty()) return null
    val deletable = files.all {
      Files.isRegularFile(it.toPath(), LinkOption.NOFOLLOW_LINKS) && isCopiedBodyFile(it.name)
    }
    if (!deletable) return null
    val times = files.map { it.lastModified() } + d.lastModified()
    if (times.any { it <= 0L } || now - times.max() <= ORPHAN_MIN_AGE_MS) return null
    var freed = 0L
    for (f in files) {
      val size = f.length()
      try {
        Files.delete(f.toPath())
      } catch (error: IOException) {
        Diag.warn("orphan cleanup: could not delete ${d.name}/${f.name}", error)
        return freed to false
      }
      freed += size
    }
    try {
      Files.delete(d.toPath())
    } catch (error: IOException) {
      Diag.warn("orphan cleanup: could not delete ${d.name}", error)
      return freed to false
    }
    return freed to true
  }

  @Synchronized
  fun all(): List<QueueEntry> =
    (dir.listFiles { f -> f.isDirectory } ?: emptyArray())
      .mapNotNull { d -> File(d, ENTRY_FILE).takeIf { it.exists() }?.let { read(it) } }

  @Synchronized
  fun referencedEventIds(): Set<String> = all().mapNotNull { it.settledEventId }.toSet()

  @Synchronized
  fun legacyManifest(id: String): LegacyManifest? {
    val file = File(entryDir(id), V9_MANIFEST_FILE)
    if (!file.exists()) return null
    val parsed = runCatching { gson.fromJson(file.readText(), LegacyManifest::class.java) }.getOrNull()
    return LegacyManifest.validated(parsed)
  }

  @Synchronized
  fun pruneUnreferenced(entry: QueueEntry) {
    val keep = setOfNotNull(ENTRY_FILE, entry.body?.fileName)
    entryDir(entry.id).listFiles()?.forEach { f ->
      if (f.name !in keep) f.deleteRecursively()
    }
  }

  private fun read(file: File): QueueEntry? {
    if (!file.exists()) return null
    val parsed = try {
      gson.fromJson(file.readText(), QueueEntry::class.java)
    } catch (error: Throwable) {
      Diag.warn("queue entry unreadable, skipped: ${file.parentFile?.name}", error)
      return null
    }
    return validated(parsed).also {
      if (it == null) Diag.warn("queue entry incomplete, skipped: ${file.parentFile?.name}")
    }
  }

  @Suppress("SENSELESS_COMPARISON", "USELESS_ELVIS")
  private fun validated(e: QueueEntry?): QueueEntry? {
    if (e == null || e.id == null || e.key == null || e.state == null) return null
    if (!e.legacy && (e.descriptor == null || e.body == null || e.body.kind == null)) return null
    val d = e.descriptor?.let { d ->
      if (d.parts != null && d.parts.any { it == null || it.url == null }) return null
      d.copy(
        method = d.method ?: "POST",
        headers = d.headers ?: emptyMap(),
        accept = d.accept ?: emptyList(),
        parts = d.parts?.map { if (it.headers == null) it.copy(headers = emptyMap()) else it },
      )
    }
    return e.copy(
      varsJson = e.varsJson ?: "null",
      descriptor = d,
      generation = if (e.generation <= 0) 1 else e.generation,
    )
  }
}

data class V9Leftovers(
  val legacyRows: Int,
  val legacyBytes: Long,
  val unownedUploads: Int,
  val unownedBytes: Long,
  val unownedIds: List<String> = emptyList(),
) {
  fun toMap(): Map<String, Any?> = mapOf(
    "legacyRows" to legacyRows,
    "legacyBytes" to legacyBytes,
    "unownedUploads" to unownedUploads,
    "unownedBytes" to unownedBytes,
    "unownedIds" to unownedIds,
  )
}

data class Orphans(val dirs: Int, val bytes: Long, val removedDirs: Int = 0, val removedBytes: Long = 0) {
  fun toMap(): Map<String, Any?> =
    mapOf("dirs" to dirs, "bytes" to bytes, "removedDirs" to removedDirs, "removedBytes" to removedBytes)
}

data class Leftovers(val v9: V9Leftovers, val orphans: Orphans, val orphanDirs: List<File> = emptyList()) {
  fun afterCleanup(removed: Orphans): Leftovers = copy(
    orphans = Orphans(
      (orphans.dirs - removed.removedDirs).coerceAtLeast(0),
      (orphans.bytes - removed.removedBytes).coerceAtLeast(0),
      removed.removedDirs,
      removed.removedBytes,
    ),
  )
}

data class LegacyManifest(
  val id: String,
  val parts: List<Part>,
  val accept: List<UploadOutcome.AcceptRule>,
) {
  companion object {
    @Suppress("SENSELESS_COMPARISON")
    fun validated(m: LegacyManifest?): LegacyManifest? {
      if (m == null || m.id == null || m.parts == null || m.parts.isEmpty()) return null
      if (m.parts.any { it == null || it.url == null }) return null
      return m.copy(
        parts = m.parts.map { if (it.headers == null) it.copy(headers = emptyMap()) else it },
        accept = m.accept ?: emptyList(),
      )
    }
  }
}

class QueueException(val code: String, message: String, cause: Throwable? = null) : IOException(message, cause) {
  companion object {
    const val E_RUNNING = "E_RUNNING"
    const val E_FILE_MISSING = "E_FILE_MISSING"
    const val E_STORAGE = "E_STORAGE"
    const val E_INVALID = "E_INVALID"
  }
}
