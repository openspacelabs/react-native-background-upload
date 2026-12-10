package ai.openspace.backgroundupload

import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit

object ChunkedEngine {

  const val WINDOW = 3

  suspend fun run(
    partIndexes: List<Int>,
    window: Int = WINDOW,
    executePart: suspend (Int) -> Unit,
  ) {
    val gate = Semaphore(window)
    coroutineScope {
      for (index in partIndexes) {
        launch { gate.withPermit { executePart(index) } }
      }
    }
  }
}
