package ai.openspace.backgroundupload

import java.util.concurrent.ConcurrentHashMap

class RequestIndex {
  companion object {
    val shared = RequestIndex()
  }

  private val rows = ConcurrentHashMap<String, RequestRow>()

  fun replaceAll(all: Collection<RequestRow>) {
    rows.clear()
    all.forEach { rows[it.id] = it }
  }

  fun put(row: RequestRow) {
    rows.compute(row.id) { _, old ->
      if (old != null && old.state == row.state && row.state == EntryState.RUNNING.wire &&
        old.bytesSent > row.bytesSent && old.bytesSent <= row.totalBytes
      ) row.withBytes(old.bytesSent) else row
    }
  }

  fun remove(id: String) {
    rows.remove(id)
  }

  fun snapshot(): List<RequestRow> =
    rows.values.sortedWith(compareBy<RequestRow> { it.createdAt }.thenBy { it.id })

  fun setBytes(id: String, bytesSent: Long) {
    rows.computeIfPresent(id) { _, row -> row.withBytes(bytesSent) }
  }
}
