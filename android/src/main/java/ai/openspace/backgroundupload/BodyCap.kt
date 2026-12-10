package ai.openspace.backgroundupload

import okio.Buffer
import okio.BufferedSource
import java.nio.charset.Charset

object BodyCap {
  const val SETTLED_MAX_BYTES = 1_048_576

  const val ATTEMPT_MAX_BYTES = 4 * 1024

  data class Capped(val text: String, val truncated: Boolean)

  fun read(source: BufferedSource, maxBytes: Int, charset: Charset = Charsets.UTF_8): Capped {
    val buffer = Buffer()
    val limit = maxBytes.toLong() + 1
    while (buffer.size < limit) {
      if (source.read(buffer, limit - buffer.size) == -1L) break
    }
    val truncated = buffer.size > maxBytes
    val bytes = buffer.readByteArray()
    val keep = if (!truncated) bytes.size
    else if (charset == Charsets.UTF_8) utf8Boundary(bytes, maxBytes)
    else maxBytes
    return Capped(String(bytes, 0, keep, charset), truncated)
  }

  fun cap(text: String?, maxBytes: Int): Pair<String?, Boolean> {
    if (text == null) return null to false
    val bytes = text.toByteArray(Charsets.UTF_8)
    if (bytes.size <= maxBytes) return text to false
    return String(bytes, 0, utf8Boundary(bytes, maxBytes), Charsets.UTF_8) to true
  }

  internal fun utf8Boundary(bytes: ByteArray, max: Int): Int {
    if (bytes.size <= max) return bytes.size
    var end = max
    var steps = 0
    while (end > 0 && steps < 3 && (bytes[end].toInt() and 0xC0) == 0x80) {
      end--
      steps++
    }
    return if ((bytes[end].toInt() and 0xC0) == 0x80) max else end
  }
}
