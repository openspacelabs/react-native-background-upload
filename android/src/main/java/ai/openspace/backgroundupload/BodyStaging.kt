package ai.openspace.backgroundupload

import java.io.BufferedOutputStream
import java.io.File
import java.io.OutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID

object BodyStaging {
  const val JSON_CONTENT_TYPE = "application/json"
  private const val BUFFER = 64 * 1024
  private val CRLF = "\r\n".toByteArray()

  data class Staged(val body: StagedBody, val headers: Map<String, String>)

  fun stage(
    d: Descriptor,
    dir: File,
    generation: Int,
    ownedBlob: File? = null,
    keepOwned: Boolean = false,
  ): Staged {
    checkSources(d, dir, generation, ownedBlob, keepOwned)
    val body = when (d.bodyKind) {
      StagedBody.NONE -> StagedBody(StagedBody.NONE, null, null, 0)
      StagedBody.JSON -> {
        val name = "body-$generation.json"
        val target = File(dir, name)
        writeJson(d.dataJson!!, target)
        StagedBody(StagedBody.JSON, name, null, target.length())
      }
      StagedBody.MULTIPART -> {
        val name = "body-$generation.multipart"
        val target = File(dir, name)
        val boundary = newBoundary()
        writeMultipart(d.form!!, boundary, target)
        StagedBody(StagedBody.MULTIPART, name, boundary, target.length())
      }
      StagedBody.FILE -> {
        val name = "file-$generation"
        val target = File(dir, name)
        copyFile(File(d.file!!), target)
        StagedBody(StagedBody.FILE, name, null, target.length())
      }
      else -> {
        val parts = d.parts!!
        val source = File(d.file!!)
        val runOver = chunkedInput(d, dir, generation, ownedBlob, keepOwned)
        if (!ChunkedParts.tilesExactly(parts, runOver.length())) {
          throw QueueException(
            QueueException.E_INVALID,
            "parts must tile the file exactly: [0, ${runOver.length()})",
          )
        }
        val blob = if (runOver.path == source.path) {
          File(dir, blobName(generation)).also { takeOwnership(source, it) }
        } else runOver
        StagedBody(StagedBody.CHUNKED, blob.name, null, ChunkedParts.totalBytes(parts))
      }
    }
    return Staged(body, headersFor(d.headers, body))
  }

  fun headersFor(headers: Map<String, String>, body: StagedBody): Map<String, String> =
    when (body.kind) {
      StagedBody.JSON ->
        if (HeaderMap.contains(headers, "Content-Type")) headers
        else headers + ("Content-Type" to JSON_CONTENT_TYPE)
      StagedBody.MULTIPART ->
        HeaderMap.without(headers, "Content-Type") +
          ("Content-Type" to "multipart/form-data; boundary=${body.boundary}")
      else -> headers
    }

  fun blobName(generation: Int) =
    if (generation <= 1) QueueStore.BLOB_FILE else "${QueueStore.BLOB_FILE}-$generation"

  internal fun chunkedInput(d: Descriptor, dir: File, generation: Int, ownedBlob: File?, keepOwned: Boolean): File {
    val source = File(d.file!!)
    val leftover = File(dir, blobName(generation))
    return when {
      keepOwned && ownedBlob != null && ownedBlob.exists() -> ownedBlob
      source.isFile -> source
      leftover.exists() -> leftover
      ownedBlob != null && ownedBlob.exists() -> ownedBlob
      else -> throw QueueException(QueueException.E_FILE_MISSING, "file does not exist: ${source.path}")
    }
  }

  internal fun checkSources(d: Descriptor, dir: File, generation: Int, ownedBlob: File?, keepOwned: Boolean) {
    d.form?.forEach { part ->
      part.path?.let { requireReadable(File(it), "form part '${part.name}'") }
    }
    when (d.bodyKind) {
      StagedBody.FILE -> requireReadable(File(d.file!!), "file")
      StagedBody.CHUNKED -> chunkedInput(d, dir, generation, ownedBlob, keepOwned)
    }
  }

  private fun requireReadable(file: File, what: String) {
    if (!file.isFile || !file.canRead()) {
      throw QueueException(QueueException.E_FILE_MISSING, "$what does not exist or can not be read: ${file.path}")
    }
  }

  internal fun writeJson(dataJson: String, target: File) =
    AtomicFiles.writeText(target, dataJson)

  internal fun writeMultipart(form: List<FormPart>, boundary: String, target: File) {
    AtomicFiles.writeAtomically(target) { raw ->
      val out = BufferedOutputStream(raw, BUFFER)
      for (part in form) {
        out.ascii("--$boundary")
        out.write(CRLF)
        val disposition = StringBuilder("Content-Disposition: form-data; name=\"")
          .append(escapeQuoted(part.name)).append('"')
        if (part.path != null) {
          val fileName = part.fileName ?: File(part.path).name
          disposition.append("; filename=\"").append(escapeQuoted(fileName)).append('"')
        }
        out.write(disposition.toString().toByteArray(Charsets.UTF_8))
        out.write(CRLF)
        out.write("Content-Type: ${part.contentType}".toByteArray(Charsets.UTF_8))
        out.write(CRLF)
        out.write(CRLF)
        if (part.path != null) {
          File(part.path).inputStream().use { it.copyTo(out, BUFFER) }
        } else {
          out.write((part.string ?: "").toByteArray(Charsets.UTF_8))
        }
        out.write(CRLF)
      }
      out.ascii("--$boundary--")
      out.write(CRLF)
      out.flush()
    }
  }

  internal fun escapeQuoted(value: String): String =
    value.replace("\"", "%22").replace("\r", "%0D").replace("\n", "%0A")

  internal fun copyFile(source: File, target: File) {
    source.inputStream().use { input ->
      AtomicFiles.writeAtomically(target) { out -> input.copyTo(out, BUFFER) }
    }
  }

  internal fun takeOwnership(source: File, blob: File) {
    if (source.absoluteFile == blob.absoluteFile) return
    if (!source.exists()) {
      if (blob.exists()) return
      throw QueueException(QueueException.E_FILE_MISSING, "file does not exist: ${source.path}")
    }
    blob.parentFile?.mkdirs()
    if (blob.exists()) blob.delete()
    if (!source.renameTo(blob)) {
      Files.move(source.toPath(), blob.toPath(), StandardCopyOption.REPLACE_EXISTING)
    }
    blob.parentFile?.let { AtomicFiles.syncDirectory(it) }
  }

  internal fun newBoundary(): String = "----RNBGU" + UUID.randomUUID().toString().replace("-", "")

  private fun OutputStream.ascii(text: String) = write(text.toByteArray(Charsets.US_ASCII))
}
