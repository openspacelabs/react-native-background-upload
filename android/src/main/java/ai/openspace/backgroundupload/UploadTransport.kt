package ai.openspace.backgroundupload

import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import okhttp3.OkHttpClient
import java.util.concurrent.TimeUnit

private const val CONNECT_TIMEOUT_SECONDS = 15L

private const val READ_TIMEOUT_SECONDS = 60L

private const val WRITE_TIMEOUT_SECONDS = 60L

private const val CALL_TIMEOUT_HOURS = 24L

internal const val MAX_TRANSFER_CONCURRENCY = 4

internal const val HIGH_PRIORITY_RESERVED = 1

internal class TransferGate(total: Int, reserved: Int) {
  private val slots = Semaphore(total)
  private val normalLane = Semaphore(total - reserved)

  val availableSlots: Int
    get() = slots.availablePermits

  suspend fun <T> withPermit(highPriority: Boolean, block: suspend () -> T): T =
    if (highPriority) {
      slots.withPermit { block() }
    } else {
      normalLane.withPermit { slots.withPermit { block() } }
    }
}

internal val transferGate = TransferGate(MAX_TRANSFER_CONCURRENCY, HIGH_PRIORITY_RESERVED)

internal val uploadHttpClient = OkHttpClient.Builder()
  .connectTimeout(CONNECT_TIMEOUT_SECONDS, TimeUnit.SECONDS)
  .readTimeout(READ_TIMEOUT_SECONDS, TimeUnit.SECONDS)
  .writeTimeout(WRITE_TIMEOUT_SECONDS, TimeUnit.SECONDS)
  .callTimeout(CALL_TIMEOUT_HOURS, TimeUnit.HOURS)
  .build()
