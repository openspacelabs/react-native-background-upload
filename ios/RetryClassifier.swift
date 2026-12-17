import Foundation

/// Decides what one attempt's result means: the spec's retry and auth
/// table (section 6.1). Pure: no I/O, no session state. There is no
/// deadline: a transient result stays transient however long the request
/// has waited.
enum RetryClassifier {
  enum Class: Equatable {
    case accepted
    /// `rule` is the `transient` rule that excused the response; nil for the standard table or `exempt`.
    case transient(rule: UploadOutcome.TransientRule?)
    case auth
    case terminalHttp
    /// The payload is gone. A retry can never succeed.
    case fileMissing
  }

  struct Input {
    var statusCode: Int?
    var body: String?
    var error: NSError?
    var accept: [UploadOutcome.AcceptRule]
    var policy: RetryPolicy
    var fileExists: Bool
    /// The count so far per rule identity (`TransientRule.identity`): the
    /// entry's for a simple request, the part's for a chunked one.
    var hits: [String: Int] = [:]
    var headers: [String: String] = [:]
  }

  /// A cancellation (NSURLErrorCancelled) never reaches here: the caller
  /// handles it from the task's recorded purpose.
  static func classify(_ i: Input) -> Class {
    if i.error == nil, let code = i.statusCode,
       UploadOutcome.hasTransientContentType(code, headers: i.headers, types: i.policy.transientContentTypes) {
      return .transient(rule: nil)
    }
    if i.error == nil, let code = i.statusCode,
       UploadOutcome.isAccepted(code, body: i.body, accept: i.accept) {
      return .accepted
    }
    if let error = i.error {
      // A file that exists but cannot be read now (iOS before first unlock)
      // is transient.
      if errorKind(for: error) == "file" { return i.fileExists ? .transient(rule: nil) : .fileMissing }
      return .transient(rule: nil)
    }
    guard let code = i.statusCode else { return .transient(rule: nil) }
    switch code {
    case 401, 403: return .auth
    case 408, 429, 500...599: return .transient(rule: nil)
    case 400...499:
      // A matched rule decides, even past its cap: exempt does not rescue it.
      if let rule = UploadOutcome.matchesTransient(code, body: i.body, rules: i.policy.transient) {
        if let cap = rule.maxRetries, i.hits[rule.identity, default: 0] >= cap { return .terminalHttp }
        return .transient(rule: rule)
      }
      return i.policy.exempt.contains(code) ? .transient(rule: nil) : .terminalHttp
    // 1xx and 3xx the session did not follow. The answer will not change.
    default: return .terminalHttp
    }
  }

  /// The shortest wait before any retry, whatever the policy says. 1 s, the
  /// default baseMs on iOS and Android.
  static let minBackoffMs = 1_000

  /// Jittered exponential backoff. `attempt` is 1-based: 1 gives about base.
  /// min(base * 2^(attempt-1), max), times (1 + jitter * (2r - 1)), and at
  /// least minBackoffMs (see atLeastMinimum).
  static func backoffMs(attempt: Int, policy: RetryPolicy, random: () -> Double) -> Int {
    let exponent = Double(min(max(attempt - 1, 0), 40))
    let raw = min(policy.baseMs * pow(2, exponent), policy.maxMs)
    let jittered = raw * (1 + policy.jitter * (2 * random() - 1))
    return Int(atLeastMinimum(jittered).rounded())
  }

  /// `ms` when it is a finite number of at least minBackoffMs, else
  /// minBackoffMs. So a policy with 0, NaN or an infinity gives a wait of
  /// 1 s, never none. A finite value above Int.max is not handled here.
  static func atLeastMinimum(_ ms: Double) -> Double {
    ms.isFinite && ms > Double(minBackoffMs) ? ms : Double(minBackoffMs)
  }

  /// The errorKind taxonomy shared with Android: a missing or unreadable
  /// source file is 'file'; other URL-domain errors are 'network'; anything
  /// else is 'unknown'.
  static func errorKind(for error: NSError) -> String {
    switch (error.domain, error.code) {
    case (NSURLErrorDomain, NSURLErrorFileDoesNotExist),
         (NSURLErrorDomain, NSURLErrorCannotOpenFile),
         (NSURLErrorDomain, NSURLErrorNoPermissionsToReadFile),
         (NSCocoaErrorDomain, NSFileNoSuchFileError),
         (NSCocoaErrorDomain, NSFileReadNoSuchFileError),
         (NSCocoaErrorDomain, NSFileReadNoPermissionError):
      return "file"
    case (NSURLErrorDomain, _):
      return "network"
    default:
      return "unknown"
    }
  }

  static func isCancellation(_ error: NSError?) -> Bool {
    error?.domain == NSURLErrorDomain && error?.code == NSURLErrorCancelled
  }
}
