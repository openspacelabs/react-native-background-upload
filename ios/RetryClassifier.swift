import Foundation

enum RetryClassifier {
  enum Class: Equatable {
    case accepted
    case transient(rule: UploadOutcome.TransientRule?)
    case auth
    case terminalHttp
    case fileMissing
  }

  struct Input {
    var statusCode: Int?
    var body: String?
    var error: NSError?
    var accept: [UploadOutcome.AcceptRule]
    var policy: RetryPolicy
    var fileExists: Bool
    var hits: [String: Int] = [:]
  }

  static func classify(_ i: Input) -> Class {
    if i.error == nil, let code = i.statusCode,
       UploadOutcome.isAccepted(code, body: i.body, accept: i.accept) {
      return .accepted
    }
    if let error = i.error {
      if errorKind(for: error) == "file" { return i.fileExists ? .transient(rule: nil) : .fileMissing }
      return .transient(rule: nil)
    }
    guard let code = i.statusCode else { return .transient(rule: nil) }
    switch code {
    case 401, 403: return .auth
    case 408, 429, 500...599: return .transient(rule: nil)
    case 400...499:
      if let rule = UploadOutcome.matchesTransient(code, body: i.body, rules: i.policy.transient) {
        if let cap = rule.maxRetries, i.hits[rule.identity, default: 0] >= cap { return .terminalHttp }
        return .transient(rule: rule)
      }
      return i.policy.exempt.contains(code) ? .transient(rule: nil) : .terminalHttp
    default: return .terminalHttp
    }
  }

  static let minBackoffMs = 1_000

  static func backoffMs(attempt: Int, policy: RetryPolicy, random: () -> Double) -> Int {
    let exponent = Double(min(max(attempt - 1, 0), 40))
    let raw = min(policy.baseMs * pow(2, exponent), policy.maxMs)
    let jittered = raw * (1 + policy.jitter * (2 * random() - 1))
    return Int(atLeastMinimum(jittered).rounded())
  }

  static func atLeastMinimum(_ ms: Double) -> Double {
    ms.isFinite && ms > Double(minBackoffMs) ? ms : Double(minBackoffMs)
  }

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
