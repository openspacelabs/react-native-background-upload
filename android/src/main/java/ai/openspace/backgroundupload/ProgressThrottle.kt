package ai.openspace.backgroundupload

class ProgressThrottle(
  private val clock: () -> Long = System::currentTimeMillis,
  private val emit: (id: String, sent: Long, total: Long) -> Unit,
) {
  companion object {
    const val FOREGROUND_MS = 1_000L
    const val BACKGROUND_MS = 600_000L
  }

  private class Slot(var lastEmitAt: Long?, var pending: Pair<Long, Long>?)

  private val slots = HashMap<String, Slot>()

  fun offer(id: String, sent: Long, total: Long, foreground: Boolean) {
    val interval = if (foreground) FOREGROUND_MS else BACKGROUND_MS
    val now = clock()
    val send = synchronized(slots) {
      val slot = slots.getOrPut(id) { Slot(null, null) }
      val last = slot.lastEmitAt
      if (last == null || now - last >= interval) {
        slot.lastEmitAt = now
        slot.pending = null
        true
      } else {
        slot.pending = sent to total
        false
      }
    }
    if (send) emit(id, sent, total)
  }

  fun flush(id: String) {
    val pending = synchronized(slots) {
      val slot = slots[id] ?: return
      val p = slot.pending ?: return
      slot.pending = null
      slot.lastEmitAt = clock()
      p
    }
    emit(id, pending.first, pending.second)
  }

  fun drop(id: String) {
    synchronized(slots) { slots.remove(id) }
  }
}
