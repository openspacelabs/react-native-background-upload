package ai.openspace.backgroundupload

import java.io.IOException
import kotlin.math.min
import kotlin.random.Random

object RetryClassifier {

  sealed class Verdict {
    object Accepted : Verdict()
    data class Transient(val rule: UploadOutcome.TransientRule? = null) : Verdict()
    object Auth : Verdict()
    data class Terminal(val errorKind: String, val message: String) : Verdict()
  }

  data class Policy(
    val baseMs: Long,
    val maxMs: Long,
    val jitter: Double,
    val exempt: List<Int>,
    val transient: List<UploadOutcome.TransientRule> = emptyList(),
  )

  const val IN_WORKER_BACKOFF_MAX_MS = 30_000L

  fun policy(defaults: RetryDefaults, override: RetryOverride?): Policy = Policy(
    baseMs = override?.baseMs ?: defaults.baseMs,
    maxMs = override?.maxMs ?: defaults.maxMs,
    jitter = override?.jitter ?: defaults.jitter,
    exempt = override?.exempt ?: defaults.exempt,
    transient = override?.transient ?: defaults.transient,
  )

  fun classifyResponse(
    code: Int,
    body: String?,
    accept: List<UploadOutcome.AcceptRule>,
    exempt: List<Int>,
    transient: List<UploadOutcome.TransientRule> = emptyList(),
    hits: Map<String, Int> = emptyMap(),
  ): Verdict = when {
    UploadOutcome.isAccepted(code, body, accept) -> Verdict.Accepted
    code == 401 || code == 403 -> Verdict.Auth
    code == 408 || code == 429 || code in 500..599 -> Verdict.Transient()
    code in 400..499 -> {
      val rule = UploadOutcome.matchesTransient(code, body, transient)
      when {
        rule != null -> {
          val cap = rule.maxRetries
          if (cap == null || (hits[rule.identity] ?: 0) < cap) Verdict.Transient(rule)
          else Verdict.Terminal("http", "HTTP $code")
        }
        code in exempt -> Verdict.Transient()
        else -> Verdict.Terminal("http", "HTTP $code")
      }
    }
    else -> Verdict.Terminal("http", "HTTP $code")
  }

  fun classifyFailure(error: Throwable, fileExists: Boolean): Verdict = when {
    error is IOException && !fileExists ->
      Verdict.Terminal("file", "request body file is missing: ${error.message ?: error.javaClass.simpleName}")
    error is IOException -> Verdict.Transient()
    else -> Verdict.Terminal("unknown", error.message ?: error.javaClass.simpleName)
  }

  fun failureKind(verdict: Verdict): String = (verdict as? Verdict.Terminal)?.errorKind ?: "network"

  fun backoffMs(policy: Policy, streak: Int, random: Random = Random.Default): Long {
    val exponent = (streak.coerceAtLeast(1) - 1).coerceAtMost(40)
    val raw = min(policy.baseMs.toDouble() * Math.pow(2.0, exponent.toDouble()), policy.maxMs.toDouble())
    val jitter = policy.jitter.coerceIn(0.0, 1.0)
    val spread = raw * (1.0 + jitter * (2.0 * random.nextDouble() - 1.0))
    return min(spread, policy.maxMs.toDouble()).toLong().coerceAtLeast(0L)
  }
}
