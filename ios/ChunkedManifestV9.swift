import Foundation

struct ChunkedManifestV9: Codable, Equatable {
  struct Part: Codable, Equatable {
    let url: String
    let start: Int64
    let end: Int64
    var accepted: Bool

    var size: Int64 { end - start }
  }

  let id: String
  var parts: [Part]
  var incarnation: String

  static let blobName = "blob"

  var totalBytes: Int64 { parts.reduce(0) { $0 + $1.size } }
  var acceptedBytes: Int64 { parts.filter(\.accepted).reduce(0) { $0 + $1.size } }

  func sameParts(as other: [QueueEntry.Part]) -> Bool {
    parts.count == other.count && parts.indices.allSatisfy {
      parts[$0].url == other[$0].url && parts[$0].start == other[$0].start
        && parts[$0].end == other[$0].end
    }
  }
}
