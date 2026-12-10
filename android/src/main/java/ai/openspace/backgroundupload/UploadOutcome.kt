package ai.openspace.backgroundupload

object UploadOutcome {

  data class AcceptRule(
    val status: Int,
    val bodyIncludes: String? = null,
  )

  data class TransientRule(
    val status: Int,
    val bodyIncludes: String? = null,
    val maxRetries: Int? = null,
  ) {
    val identity: String get() = if (bodyIncludes == null) "$status" else "$status|$bodyIncludes"
  }

  fun matchesTransient(code: Int, body: String?, rules: List<TransientRule>): TransientRule? =
    rules.firstOrNull { rule ->
      rule.status == code &&
        (rule.bodyIncludes == null || body?.contains(rule.bodyIncludes) == true)
    }

  fun isAccepted(code: Int, body: String?, accept: List<AcceptRule>): Boolean =
    code in 200..299 || accept.any { rule ->
      rule.status == code &&
        (rule.bodyIncludes == null || body?.contains(rule.bodyIncludes) == true)
    }
}
