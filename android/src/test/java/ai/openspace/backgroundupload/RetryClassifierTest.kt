package ai.openspace.backgroundupload

import ai.openspace.backgroundupload.RetryClassifier.Verdict
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import kotlin.random.Random

class RetryClassifierTest {
  private val defaultExempt = listOf(404)

  private fun classify(code: Int, body: String = "", accept: List<UploadOutcome.AcceptRule> = emptyList(), exempt: List<Int> = defaultExempt) =
    RetryClassifier.classifyResponse(code, body, accept, exempt)

  @Test
  fun `the retry table`() {
    assertEquals(Verdict.Accepted, classify(200))
    assertEquals(Verdict.Accepted, classify(204))
    assertEquals(Verdict.Accepted, classify(409, "upload already completed", listOf(UploadOutcome.AcceptRule(409, "already completed"))))
    assertEquals(Verdict.Terminal("http", "HTTP 409"), classify(409, "conflict", listOf(UploadOutcome.AcceptRule(409, "already completed"))))
    assertEquals(Verdict.Auth, classify(401))
    assertEquals(Verdict.Auth, classify(403))
    assertEquals(Verdict.Transient(), classify(408))
    assertEquals(Verdict.Transient(), classify(429))
    assertEquals(Verdict.Transient(), classify(500))
    assertEquals(Verdict.Transient(), classify(599))
    assertEquals(Verdict.Transient(), classify(404)) // default exempt
    assertEquals(Verdict.Terminal("http", "HTTP 400"), classify(400))
    assertEquals(Verdict.Terminal("http", "HTTP 409"), classify(409))
    assertEquals(Verdict.Terminal("http", "HTTP 304"), classify(304))
    assertEquals(Verdict.Terminal("http", "HTTP 101"), classify(101))
  }

  @Test
  fun `a chunked part 404 with exempt empty is terminal`() {
    assertEquals(Verdict.Terminal("http", "HTTP 404"), classify(404, exempt = emptyList()))
  }

  @Test
  fun `an auth status stays auth even when exempt lists it`() {
    assertEquals(Verdict.Auth, classify(401, exempt = listOf(401)))
  }

  private val bodyStopped = UploadOutcome.TransientRule(400, "\"error\":\"Bad Request\"", maxRetries = 2)
  private val bodyStoppedKey = "400|\"error\":\"Bad Request\""
  private fun classifyWith(code: Int, body: String, rules: List<UploadOutcome.TransientRule>, hits: Map<String, Int> = emptyMap(), exempt: List<Int> = defaultExempt) =
    RetryClassifier.classifyResponse(code, body, emptyList(), exempt, rules, hits)

  @Test
  fun `a transient rule matches by status alone or by status and body`() {
    val notFound = UploadOutcome.TransientRule(404)
    val any400 = UploadOutcome.TransientRule(400)
    assertEquals(Verdict.Transient(notFound), classifyWith(404, "", listOf(notFound), exempt = emptyList()))
    assertEquals(Verdict.Transient(bodyStopped), classifyWith(400, """{"status":400,"error":"Bad Request"}""", listOf(bodyStopped)))
    // A different body falls through: not exempt, so terminal.
    assertEquals(Verdict.Terminal("http", "HTTP 400"), classifyWith(400, """{"message":"doc.comment must not be blank"}""", listOf(bodyStopped)))
    // The first matching rule wins, in list order.
    assertEquals(Verdict.Transient(any400), classifyWith(400, "x", listOf(bodyStopped, any400)))
    assertEquals(Verdict.Transient(any400), classifyWith(400, """{"error":"Bad Request"}""", listOf(any400, bodyStopped)))
  }

  @Test
  fun `a rule excuses maxRetries responses and the next one settles`() {
    val body = """{"error":"Bad Request"}"""
    assertEquals(Verdict.Transient(bodyStopped), classifyWith(400, body, listOf(bodyStopped), hits = emptyMap()))
    assertEquals(Verdict.Transient(bodyStopped), classifyWith(400, body, listOf(bodyStopped), hits = mapOf(bodyStoppedKey to 1)))
    assertEquals(Verdict.Terminal("http", "HTTP 400"), classifyWith(400, body, listOf(bodyStopped), hits = mapOf(bodyStoppedKey to 2)))
    // No cap: never settles on count.
    val any400 = UploadOutcome.TransientRule(400)
    assertEquals(Verdict.Transient(any400), classifyWith(400, body, listOf(any400), hits = mapOf("400" to 1_000)))
  }

  @Test
  fun `counts follow the rule identity, not its place in the list`() {
    val notFound = UploadOutcome.TransientRule(404, maxRetries = 48)
    val stopped = UploadOutcome.TransientRule(400, "X", maxRetries = 3)
    // 40 hits under [{404, 48}]. An update puts a 400 rule in front.
    val hits = mapOf("404" to 40)
    val rules = listOf(stopped, notFound)
    assertEquals(Verdict.Transient(stopped), classifyWith(400, "X", rules, hits))
    assertEquals(Verdict.Transient(notFound), classifyWith(404, "", rules, hits))
    // Reordered the other way: the same answers.
    assertEquals(Verdict.Transient(stopped), classifyWith(400, "X", rules.reversed(), hits))
    assertEquals(Verdict.Transient(notFound), classifyWith(404, "", rules.reversed(), hits))
    // A list position from a pre-release build is not a key.
    assertEquals(Verdict.Transient(stopped), classifyWith(400, "X", rules, mapOf("0" to 40)))
  }

  @Test
  fun `a changed cap applies to the count so far`() {
    val hits = mapOf("404" to 2)
    assertEquals(Verdict.Terminal("http", "HTTP 404"), classifyWith(404, "", listOf(UploadOutcome.TransientRule(404, maxRetries = 2)), hits))
    assertEquals(Verdict.Transient(UploadOutcome.TransientRule(404, maxRetries = 5)), classifyWith(404, "", listOf(UploadOutcome.TransientRule(404, maxRetries = 5)), hits))
    assertEquals(Verdict.Terminal("http", "HTTP 404"), classifyWith(404, "", listOf(UploadOutcome.TransientRule(404, maxRetries = 1)), hits))
    // A changed bodyIncludes is a new rule with its own count.
    val other = UploadOutcome.TransientRule(404, "gone", maxRetries = 2)
    assertEquals(Verdict.Transient(other), classifyWith(404, "gone", listOf(other), hits))
  }

  @Test
  fun `a matched rule past its cap is terminal even when exempt lists the status`() {
    val capped = UploadOutcome.TransientRule(404, maxRetries = 1)
    assertEquals(Verdict.Transient(capped), classifyWith(404, "", listOf(capped), hits = emptyMap(), exempt = listOf(404)))
    assertEquals(Verdict.Terminal("http", "HTTP 404"), classifyWith(404, "", listOf(capped), hits = mapOf("404" to 1), exempt = listOf(404)))
    // exempt alone is uncounted: no rule.
    assertEquals(Verdict.Transient(), classifyWith(404, "", emptyList(), hits = mapOf("404" to 9), exempt = listOf(404)))
  }

  @Test
  fun `the standard table decides before any rule`() {
    val rule = UploadOutcome.TransientRule(429, maxRetries = 1)
    assertEquals(Verdict.Transient(), classifyWith(429, "", listOf(rule), hits = mapOf("429" to 5)))
    assertEquals(Verdict.Auth, classifyWith(401, "", listOf(UploadOutcome.TransientRule(401))))
    assertEquals(Verdict.Accepted, RetryClassifier.classifyResponse(409, "dup", listOf(UploadOutcome.AcceptRule(409)), emptyList(), listOf(UploadOutcome.TransientRule(409))))
  }

  @Test
  fun `transport failures`() {
    assertEquals(Verdict.Transient(), RetryClassifier.classifyFailure(IOException("reset"), fileExists = true))
    val file = RetryClassifier.classifyFailure(IOException("ENOENT"), fileExists = false)
    assertTrue(file is Verdict.Terminal && file.errorKind == "file")
    val other = RetryClassifier.classifyFailure(IllegalArgumentException("bad url"), fileExists = true)
    assertEquals(Verdict.Terminal("unknown", "bad url"), other)
  }

  @Test
  fun `the attempt errorKind of a failure comes from its verdict`() {
    assertEquals("network", RetryClassifier.failureKind(RetryClassifier.classifyFailure(IOException(), true)))
    assertEquals("file", RetryClassifier.failureKind(RetryClassifier.classifyFailure(IOException(), false)))
    assertEquals("unknown", RetryClassifier.failureKind(RetryClassifier.classifyFailure(RuntimeException("boom"), true)))
  }

  private val policy = RetryClassifier.Policy(baseMs = 1_000, maxMs = 7_200_000, jitter = 0.0, exempt = defaultExempt)

  @Test
  fun `backoff doubles from base and caps at max`() {
    assertEquals(1_000, RetryClassifier.backoffMs(policy, 1))
    assertEquals(2_000, RetryClassifier.backoffMs(policy, 2))
    assertEquals(4_000, RetryClassifier.backoffMs(policy, 3))
    assertEquals(7_200_000, RetryClassifier.backoffMs(policy, 14))
    assertEquals(7_200_000, RetryClassifier.backoffMs(policy, 10_000))
    assertEquals(1_000, RetryClassifier.backoffMs(policy, 0)) // defensive
  }

  @Test
  fun `jitter stays within bounds and under max`() {
    val jittered = policy.copy(jitter = 0.2)
    val random = Random(42)
    repeat(1_000) {
      val ms = RetryClassifier.backoffMs(jittered, 3, random)
      assertTrue("$ms", ms in 3_200..4_800)
    }
    repeat(1_000) {
      assertTrue(RetryClassifier.backoffMs(jittered, 30, random) <= 7_200_000)
    }
  }

  @Test
  fun `policy overrides field by field`() {
    val defaults = RetryDefaults()
    assertEquals(RetryClassifier.Policy(1_000, 7_200_000, 0.2, listOf(404)), RetryClassifier.policy(defaults, null))
    assertEquals(
      RetryClassifier.Policy(50, 7_200_000, 0.2, emptyList()),
      RetryClassifier.policy(defaults, RetryOverride(baseMs = 50, maxMs = null, jitter = null, exempt = emptyList())),
    )
    val rules = listOf(UploadOutcome.TransientRule(400, "Bad", 3))
    assertEquals(rules, RetryClassifier.policy(RetryDefaults(transient = rules), null).transient)
    assertEquals(rules, RetryClassifier.policy(defaults, RetryOverride(null, null, null, null, transient = rules)).transient)
    assertEquals(emptyList<UploadOutcome.TransientRule>(), RetryClassifier.policy(RetryDefaults(transient = rules), RetryOverride(null, null, null, null, transient = emptyList())).transient)
    val html = listOf("text/html")
    assertEquals(html, RetryClassifier.policy(RetryDefaults(transientContentTypes = html), null).transientContentTypes)
    assertEquals(html, RetryClassifier.policy(defaults, RetryOverride(null, null, null, null, transientContentTypes = html)).transientContentTypes)
    assertEquals(
      emptyList<String>(),
      RetryClassifier.policy(RetryDefaults(transientContentTypes = html), RetryOverride(null, null, null, null, transientContentTypes = emptyList())).transientContentTypes,
    )
  }

  private fun classifyTyped(code: Int, contentType: String?, types: List<String> = listOf("text/html")) =
    RetryClassifier.classifyResponse(
      code, "<html></html>", emptyList(), defaultExempt,
      headers = if (contentType == null) emptyMap() else mapOf("Content-Type" to contentType),
      transientContentTypes = types,
    )

  @Test
  fun `a 2xx of a transient content type retries, ignoring case and parameters`() {
    assertEquals(Verdict.Transient(), classifyTyped(200, "text/html; charset=utf-8"))
    assertEquals(Verdict.Transient(), classifyTyped(204, "TEXT/HTML"))
    assertEquals(
      Verdict.Transient(),
      RetryClassifier.classifyResponse(
        200, "", emptyList(), defaultExempt,
        headers = mapOf("content-type" to "text/html"), transientContentTypes = listOf("text/html"),
      ),
    )
  }

  @Test
  fun `other content types, no content type, no types, and non-2xx keep the standard table`() {
    assertEquals(Verdict.Accepted, classifyTyped(200, "application/json"))
    assertEquals(Verdict.Accepted, classifyTyped(200, null))
    assertEquals(Verdict.Accepted, classifyTyped(200, "text/html", types = emptyList()))
    assertEquals(Verdict.Terminal("http", "HTTP 400"), classifyTyped(400, "text/html"))
    assertEquals(Verdict.Auth, classifyTyped(403, "text/html"))
  }
}
