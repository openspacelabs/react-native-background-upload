import Foundation

final class ProgressThrottle {
  static let foregroundMs = 1_000.0
  static let backgroundMs = 600_000.0

  private let lock = NSLock()
  private var last: [String: Double] = [:]
  private var foreground = false

  var isForeground: Bool {
    get { lock.lock(); defer { lock.unlock() }; return foreground }
    set { lock.lock(); foreground = newValue; lock.unlock() }
  }

  func shouldEmit(_ id: String, now: Double) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    let interval = foreground ? Self.foregroundMs : Self.backgroundMs
    if let t = last[id], now - t < interval { return false }
    last[id] = now
    return true
  }

  func reset(_ id: String) {
    lock.lock()
    last[id] = nil
    lock.unlock()
  }
}
