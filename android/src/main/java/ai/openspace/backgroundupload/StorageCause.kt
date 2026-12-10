package ai.openspace.backgroundupload

import android.system.ErrnoException
import android.system.OsConstants

internal object StorageCause {
  internal var errnoNameOf: (Throwable) -> String? = { e ->
    (e as? ErrnoException)?.errno?.let { runCatching { OsConstants.errnoName(it) }.getOrNull() ?: "$it" }
  }

  fun suffix(error: Throwable, withMessage: Boolean = true): String {
    val name = error.javaClass.name
    val head = if (withMessage && error.message != null) "$name: ${error.message}" else name
    val errno = errnoName(error)?.let { "; errno $it" } ?: ""
    return " (cause: $head$errno)"
  }

  fun rejectMessage(error: Throwable): String =
    (error.message ?: error.javaClass.simpleName) + suffix(error, withMessage = false)

  private fun errnoName(error: Throwable): String? =
    generateSequence(error) { it.cause }.take(8).firstNotNullOfOrNull { errnoNameOf(it) }
}
