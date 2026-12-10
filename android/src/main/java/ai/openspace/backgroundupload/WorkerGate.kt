package ai.openspace.backgroundupload

import java.util.concurrent.ConcurrentHashMap

object WorkerGate {
  private val holders = ConcurrentHashMap<String, Any>()

  fun tryAcquire(id: String, token: Any): Boolean {
    val current = holders.putIfAbsent(id, token)
    return current == null || current === token
  }

  fun release(id: String, token: Any) {
    holders.remove(id, token)
  }

  fun isRunning(id: String): Boolean = holders.containsKey(id)
}
