package ai.openspace.backgroundupload

data class Part(
  val url: String,
  val headers: Map<String, String>,
  val start: Long,
  val end: Long,
  val accepted: Boolean = false,
  val transientHitsByRule: Map<String, Int>? = null,
) {
  val size get() = end - start
}

object ChunkedParts {

  fun tilesExactly(parts: List<Part>, size: Long): Boolean {
    if (parts.isEmpty()) return false
    var cursor = 0L
    for (part in parts.sortedBy { it.start }) {
      if (part.start != cursor || part.end <= part.start) return false
      cursor = part.end
    }
    return cursor == size
  }

  fun sameParts(a: List<Part>, b: List<Part>): Boolean {
    if (a.size != b.size) return false
    val x = a.sortedBy { it.start }
    val y = b.sortedBy { it.start }
    return x.indices.all { i ->
      x[i].url == y[i].url && x[i].start == y[i].start && x[i].end == y[i].end
    }
  }

  fun carryAccepted(stored: List<Part>, incoming: List<Part>, keepHits: Boolean = false): List<Part> {
    val byStart = stored.associateBy { it.start }
    return incoming.map { part ->
      val old = byStart[part.start]
      part.copy(
        accepted = old?.accepted == true,
        transientHitsByRule = if (keepHits) old?.transientHitsByRule else null,
      )
    }
  }

  fun withTransientHit(parts: List<Part>, index: Int, identity: String): List<Part> =
    parts.mapIndexed { i, part ->
      if (i != index) part
      else {
        val hits = part.transientHitsByRule ?: emptyMap()
        part.copy(transientHitsByRule = hits + (identity to (hits[identity] ?: 0) + 1))
      }
    }

  fun totalBytes(parts: List<Part>): Long = parts.sumOf { it.size }

  fun acceptedBytes(parts: List<Part>): Long = parts.filter { it.accepted }.sumOf { it.size }

  fun pendingIndexes(parts: List<Part>): List<Int> = parts.indices.filter { !parts[it].accepted }

  fun withAccepted(parts: List<Part>, index: Int): List<Part> =
    parts.mapIndexed { i, part -> if (i == index) part.copy(accepted = true) else part }
}
