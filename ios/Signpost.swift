import Foundation
import os

enum Signpost {
  static let subsystem = "ai.openspace.rnbgupload"
  private static let poster = OSSignposter(subsystem: subsystem, category: .pointsOfInterest)

  static func interval<T>(_ name: StaticString, _ detail: String, _ body: () throws -> T) rethrows -> T {
    let state = poster.beginInterval(name, id: poster.makeSignpostID(), "\(detail, privacy: .public)")
    defer { poster.endInterval(name, state) }
    return try body()
  }
}
