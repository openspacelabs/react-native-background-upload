import Foundation

protocol UploadTask: AnyObject {
  var key: String { get }
  var taskDescription: String? { get }
  var isLive: Bool { get }
  var beginAt: Date? { get }
  var bytesSent: Int64 { get }
  var hasResponse: Bool { get }
  func resume()
  func cancel()
}

protocol Transport: AnyObject {
  func upload(_ request: URLRequest, fromFile file: URL, wifiOnly: Bool, description: String,
              beginAt: Date?) throws -> UploadTask

  func allTasks(_ completion: @escaping ([UploadTask]) -> Void)
}

protocol EventSink: AnyObject {
  func emitState(_ body: [String: Any])
  func emitProgress(_ body: [String: Any])
  func emitAttempt(_ body: [String: Any])
  func emitSettled(_ body: [String: Any])
  func canDeliver() -> Bool
  func listenerReady()
}

struct TaskCompletion {
  let key: String
  let description: String?
  let url: String?
  let statusCode: Int?
  let headers: [String: String]
  let body: String?
  let bodyTruncated: Bool
  let error: NSError?
  let bytesSent: Int64
}

enum TaskOwner: Equatable {
  case request(id: String, generation: Int, attempt: Int, incarnation: String?)
  case part(id: String, part: Int, incarnation: String?)

  var id: String {
    switch self {
    case .request(let id, _, _, _), .part(let id, _, _): return id
    }
  }

  static func resolve(description: String?, meta: TaskMap.Meta?) -> TaskOwner? {
    if let p = ChunkedEngine.parsePartDescription(description) {
      return .part(id: p.id, part: p.part, incarnation: p.incarnation)
    }
    if let r = ChunkedEngine.parseRequestDescription(description) {
      return .request(id: r.id, generation: r.generation, attempt: r.attempt, incarnation: r.incarnation)
    }
    guard let meta else { return nil }
    if let part = meta.partIndex { return .part(id: meta.id, part: part, incarnation: meta.incarnation) }
    if let generation = meta.generation, let attempt = meta.attempt {
      return .request(id: meta.id, generation: generation, attempt: attempt, incarnation: meta.incarnation)
    }
    return nil
  }
}

struct ResponseBuffer {
  private(set) var data = Data()
  private(set) var truncated = false

  mutating func append(_ chunk: Data, cap: Int = EventJournal.maxBodyBytes) {
    let room = cap - data.count
    if chunk.count <= room {
      data.append(chunk)
    } else {
      if room > 0 { data.append(chunk.prefix(room)) }
      truncated = true
    }
  }

  func decoded() -> (body: String, truncated: Bool) {
    EventJournal.decodeBody(data, truncated: truncated)
  }
}
