package ai.openspace.backgroundupload

import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import okhttp3.Dns
import okhttp3.OkHttpClient
import java.io.IOException
import java.net.InetAddress
import java.util.concurrent.TimeUnit
import javax.net.SocketFactory

// The HTTP client and the library-wide transmission gate. The simple and
// chunked workers share them. Thus "requests transmitting at one time" means
// one thing across all uploads.

// OkHttp's defaults for the three timeouts below are 10 s each. 10 s of
// silence is too short: a server that takes longer to answer still stores
// the request, the phone sends it again, and the server can store it twice.

// The time to open a TCP connection to one address. OkHttp tries the next
// address of the host when one does not answer only after this time, so a
// host with several addresses that do not answer (for example a broken IPv6
// path) holds a transfer slot for that many times this value. Nothing was sent yet, so a connect timeout cannot make a duplicate.
// That is why it is shorter than the read and write timeouts.
private const val CONNECT_TIMEOUT_SECONDS = 15L

// The longest silence while reading. This includes the wait for the server's
// answer after the last body byte. 60 s matches iOS's default request timeout.
// A dead connection is found after this time, and holds its transfer slot
// until then.
private const val READ_TIMEOUT_SECONDS = 60L

// The longest a single write of the body may block.
private const val WRITE_TIMEOUT_SECONDS = 60L

// A cap on the whole call: DNS, connect, the body, the server's work, and the
// response. OkHttp counts any retries it makes on its own inside the same cap.
// It is not a silence limit; the read and write timeouts above are. 24 h lets
// a large body finish on a slow network and still ends a call that never
// finishes. When it expires, the attempt fails and the retry rules apply.
private const val CALL_TIMEOUT_HOURS = 24L

// The number of requests transmitting at one time across ALL uploads, chunked
// parts included. This is the design's library-wide cap of 4. Every request,
// a simple upload or a chunked part, must pass this semaphore. Thus on
// Android the cap is hard. A semaphore controls this, not OkHttp's connection
// limits, because those limits add a delay between requests.
internal const val MAX_TRANSFER_CONCURRENCY = 4

// The slots of that cap that only a high-priority request may use. A small
// request, such as a session's JSON, then never waits behind a backlog of
// file parts.
internal const val HIGH_PRIORITY_RESERVED = 1

/**
 * The library-wide cap of [total] requests transmitting at one time, with
 * [reserved] of them kept for high-priority requests. A normal request takes
 * a lane permit, then a slot, so normal requests hold at most total -
 * reserved slots. A high-priority request takes any free slot.
 */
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

// Use Okhttp as it provides the most standard behaviors even though it's not coroutine friendly
internal val uploadHttpClient = OkHttpClient.Builder()
  .connectTimeout(CONNECT_TIMEOUT_SECONDS, TimeUnit.SECONDS)
  .readTimeout(READ_TIMEOUT_SECONDS, TimeUnit.SECONDS)
  .writeTimeout(WRITE_TIMEOUT_SECONDS, TimeUnit.SECONDS)
  .callTimeout(CALL_TIMEOUT_HOURS, TimeUnit.HOURS)
  .build()

/**
 * The sockets and the name lookups of one [network]. OkHttp's pool compares
 * the Dns of a connection but not its SocketFactory. So equality by network
 * keeps a connection on its own network and lets attempts there reuse it.
 */
internal class NetworkPath(
  private val network: Any,
  val sockets: SocketFactory,
  private val resolve: (String) -> Array<InetAddress>,
) : Dns {
  override fun lookup(hostname: String) = resolve(hostname).toList()

  override fun equals(other: Any?) = other is NetworkPath && other.network == network

  override fun hashCode() = network.hashCode()
}

/** Sends one request on the network that [pick] approves once the request has its slot. */
internal suspend fun sendOnNetwork(
  request: TransferRequest,
  onProgress: (Long) -> Unit,
  pick: () -> NetworkPath?,
): UploadResponse = transferGate.withPermit(request.highPriority) {
  val path = pick() ?: throw IOException("no usable network")
  okhttpSend(uploadHttpClient.newBuilder().socketFactory(path.sockets).dns(path).build(), request, onProgress)
}
