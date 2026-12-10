import Foundation
import React
import UIKit

@objc public protocol RNFileUploaderEventDelegate {
  func emitState(_ body: [String: Any])
  func emitProgress(_ body: [String: Any])
  func emitAttempt(_ body: [String: Any])
  func emitSettled(_ body: [String: Any])
}

@objc(RNBackgroundUpload)
public class RNBackgroundUpload: NSObject, URLSessionDataDelegate {

  @objc public static let shared = RNBackgroundUpload()

  private let transport: SessionTransport
  private let sink: DelegateSink
  private let coordinator: QueueCoordinator

  private let bufferLock = NSLock()
  private var responses: [String: ResponseBuffer] = [:]

  private static let delegateLock = NSLock()
  private static weak var eventDelegate: RNFileUploaderEventDelegate?
  private static var listening = false

  private static let bgHandlerLock = NSLock()
  private static var bgCompletionHandlers: [String: () -> Void] = [:]
  private static var bgHandlerDeferrals = 0
  private static var bgSessionsAwaitingDrain: Set<String> = []

  public override init() {
    let transport = SessionTransport()
    let sink = DelegateSink()
    self.transport = transport
    self.sink = sink
    coordinator = QueueCoordinator(
      store: .shared, journal: .shared, taskMap: .shared, transport: transport, sink: sink)
    super.init()
    coordinator.wakeTimeRemaining = {
      Thread.isMainThread
        ? UIApplication.shared.backgroundTimeRemaining
        : DispatchQueue.main.sync { UIApplication.shared.backgroundTimeRemaining }
    }
    transport.createSessions(delegate: self)
    observeAppState()
    RNBackgroundUpload.deferBackgroundCompletionHandlers()
    coordinator.reconcileAll { RNBackgroundUpload.releaseBackgroundCompletionHandlers() }
  }

  @objc public static func setEventDelegate(_ delegate: RNFileUploaderEventDelegate) {
    _ = shared
    delegateLock.lock()
    eventDelegate = delegate
    listening = false
    delegateLock.unlock()
  }

  @objc public static func clearEventDelegate(_ delegate: RNFileUploaderEventDelegate) {
    delegateLock.lock()
    defer { delegateLock.unlock() }
    if eventDelegate === delegate {
      eventDelegate = nil
      listening = false
    }
  }

  fileprivate static var currentDelegate: RNFileUploaderEventDelegate? {
    delegateLock.lock()
    defer { delegateLock.unlock() }
    return eventDelegate
  }

  fileprivate static var canDeliver: Bool {
    delegateLock.lock()
    defer { delegateLock.unlock() }
    return listening && eventDelegate != nil
  }

  fileprivate static func markListening() {
    delegateLock.lock()
    defer { delegateLock.unlock() }
    if eventDelegate != nil { listening = true }
  }

  @objc(configure:)
  public func configure(_ options: [String: Any]) {
    coordinator.configure(options)
  }

  @objc(enqueue:resolve:reject:)
  public func enqueue(_ entry: [String: Any], resolve: @escaping RCTPromiseResolveBlock,
                      reject: @escaping RCTPromiseRejectBlock) {
    coordinator.enqueue(entry, resolve: { resolve($0) }, reject: { reject($0, $1, nil) })
  }

  @objc(pause:resolve:reject:)
  public func pause(_ scope: [String: Any], resolve: @escaping RCTPromiseResolveBlock,
                    reject: @escaping RCTPromiseRejectBlock) {
    coordinator.pause(scope, resolve: { resolve(nil) }, reject: { reject($0, $1, nil) })
  }

  @objc(resume:resolve:reject:)
  public func resume(_ scope: [String: Any], resolve: @escaping RCTPromiseResolveBlock,
                     reject: @escaping RCTPromiseRejectBlock) {
    coordinator.resume(scope, resolve: { resolve(nil) }, reject: { reject($0, $1, nil) })
  }

  @objc(cancel:resolve:reject:)
  public func cancel(_ id: String, resolve: @escaping RCTPromiseResolveBlock,
                     reject: @escaping RCTPromiseRejectBlock) {
    coordinator.cancel(id, resolve: { resolve(nil) }, reject: { reject($0, $1, nil) })
  }

  @objc(setWifiOnly:resolve:reject:)
  public func setWifiOnly(_ enabled: Bool, resolve: @escaping RCTPromiseResolveBlock,
                          reject: @escaping RCTPromiseRejectBlock) {
    coordinator.setWifiOnly(enabled, resolve: { resolve(nil) }, reject: { reject($0, $1, nil) })
  }

  @objc(updateHeaders:resolve:reject:)
  public func updateHeaders(_ patch: [String: Any], resolve: @escaping RCTPromiseResolveBlock,
                            reject: @escaping RCTPromiseRejectBlock) {
    coordinator.updateHeaders(patch, resolve: { resolve(nil) }, reject: { reject($0, $1, nil) })
  }

  @objc public func getRequests() -> [[String: Any]] {
    coordinator.rows()
  }

  @objc(getUnacknowledgedEvents:reject:)
  public func getUnacknowledgedEvents(_ resolve: @escaping RCTPromiseResolveBlock,
                                      reject: @escaping RCTPromiseRejectBlock) {
    coordinator.unacknowledgedEvents { resolve($0) }
  }

  @objc(takeDiagnostics:reject:)
  public func takeDiagnostics(_ resolve: @escaping RCTPromiseResolveBlock,
                              reject: @escaping RCTPromiseRejectBlock) {
    coordinator.takeDiagnostics { resolve($0) }
  }

  @objc(ackEvents:resolve:reject:)
  public func ackEvents(_ eventIds: [Any], resolve: @escaping RCTPromiseResolveBlock,
                        reject: @escaping RCTPromiseRejectBlock) {
    coordinator.ack(eventIds.compactMap { $0 as? String }) { resolve(nil) }
  }

  @objc(setBackgroundSessionCompletionHandler:forIdentifier:)
  public static func setBackgroundSessionCompletionHandler(_ handler: @escaping () -> Void,
                                                          forIdentifier identifier: String) {
    _ = shared
    bgHandlerLock.lock()
    bgCompletionHandlers[identifier] = handler
    bgHandlerLock.unlock()
  }

  static func deferBackgroundCompletionHandlers() {
    bgHandlerLock.lock()
    bgHandlerDeferrals += 1
    bgHandlerLock.unlock()
  }

  static func releaseBackgroundCompletionHandlers() {
    bgHandlerLock.lock()
    bgHandlerDeferrals -= 1
    var handlers: [() -> Void] = []
    if bgHandlerDeferrals <= 0 {
      for identifier in bgSessionsAwaitingDrain {
        if let handler = bgCompletionHandlers.removeValue(forKey: identifier) {
          handlers.append(handler)
        }
      }
      bgSessionsAwaitingDrain.removeAll()
    }
    bgHandlerLock.unlock()
    for handler in handlers { DispatchQueue.main.async { handler() } }
  }

  public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard !data.isEmpty else { return }
    let key = TaskMap.key(session, dataTask)
    bufferLock.lock()
    responses[key, default: ResponseBuffer()].append(data)
    bufferLock.unlock()
  }

  public func urlSession(_ session: URLSession, task: URLSessionTask,
                         didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                         totalBytesExpectedToSend: Int64) {
    coordinator.taskProgress(key: TaskMap.key(session, task), description: task.taskDescription,
                             sent: totalBytesSent, expected: totalBytesExpectedToSend)
  }

  public func urlSession(_ session: URLSession, task: URLSessionTask,
                         willBeginDelayedRequest request: URLRequest,
                         completionHandler: @escaping (URLSession.DelayedRequestDisposition, URLRequest?) -> Void) {
    if let next = coordinator.taskWillBegin(key: TaskMap.key(session, task),
                                            description: task.taskDescription) {
      completionHandler(.useNewRequest, next)
    } else {
      completionHandler(.cancel, nil)
    }
  }

  public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let key = TaskMap.key(session, task)
    let http = task.response as? HTTPURLResponse
    var headers: [String: String] = [:]
    if let http {
      for (name, value) in http.allHeaderFields { headers["\(name)"] = "\(value)" }
    }
    bufferLock.lock()
    let buffer = responses.removeValue(forKey: key) ?? ResponseBuffer()
    bufferLock.unlock()
    let (body, truncated) = buffer.decoded()
    coordinator.taskCompleted(TaskCompletion(
      key: key, description: task.taskDescription,
      url: task.originalRequest?.url?.absoluteString, statusCode: http?.statusCode,
      headers: headers, body: http == nil ? nil : body, bodyTruncated: truncated,
      error: error as NSError?, bytesSent: task.countOfBytesSent))
  }

  public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    guard let identifier = session.configuration.identifier else { return }
    RNBackgroundUpload.bgHandlerLock.lock()
    RNBackgroundUpload.bgHandlerDeferrals += 1
    RNBackgroundUpload.bgSessionsAwaitingDrain.insert(identifier)
    RNBackgroundUpload.bgHandlerLock.unlock()
    coordinator.whenIdle { RNBackgroundUpload.releaseBackgroundCompletionHandlers() }
  }

  private func observeAppState() {
    let center = NotificationCenter.default
    let throttle = coordinator.throttle
    let coordinator = self.coordinator
    for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
      center.addObserver(forName: name, object: nil, queue: nil) { _ in throttle.isForeground = true }
    }
    center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                       queue: nil) { _ in throttle.isForeground = false }
    center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                       queue: nil) { _ in coordinator.appBecameActive() }
    center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil,
                       queue: nil) { _ in coordinator.appResignedActive() }
    DispatchQueue.main.async {
      let state = UIApplication.shared.applicationState
      throttle.isForeground = state != .background
      if state == .active { coordinator.appBecameActive() }
    }
  }
}

private final class DelegateSink: EventSink {
  func emitState(_ body: [String: Any]) { RNBackgroundUpload.currentDelegate?.emitState(body) }
  func emitProgress(_ body: [String: Any]) { RNBackgroundUpload.currentDelegate?.emitProgress(body) }
  func emitAttempt(_ body: [String: Any]) { RNBackgroundUpload.currentDelegate?.emitAttempt(body) }
  func emitSettled(_ body: [String: Any]) { RNBackgroundUpload.currentDelegate?.emitSettled(body) }
  func canDeliver() -> Bool { RNBackgroundUpload.canDeliver }
  func listenerReady() { RNBackgroundUpload.markListening() }
}

private final class SessionTransport: Transport {
  private static let backgroundSessionId = "ReactNativeBackgroundUpload"
  private static let wifiOnlySessionId = "ReactNativeBackgroundUpload_WifiOnly"

  private let lock = NSLock()
  private var background: URLSession?
  private var wifiOnly: URLSession?

  func createSessions(delegate: URLSessionDelegate) {
    lock.lock()
    defer { lock.unlock() }
    background = Self.makeSession(identifier: Self.backgroundSessionId, wifiOnly: false, delegate: delegate)
    wifiOnly = Self.makeSession(identifier: Self.wifiOnlySessionId, wifiOnly: true, delegate: delegate)
  }

  func upload(_ request: URLRequest, fromFile file: URL, wifiOnly: Bool, description: String,
              beginAt: Date?) throws -> UploadTask {
    let session = self.session(wifiOnly: wifiOnly)
    var created: URLSessionUploadTask?
    if let exception = RNBGUCatchException({
      created = session.uploadTask(with: request, fromFile: file)
    }) {
      throw NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotOpenFile, userInfo: [
        NSLocalizedDescriptionKey: exception.reason ?? "Cannot read file at \(file.path)",
      ])
    }
    let task = created!
    task.taskDescription = description
    if let beginAt { task.earliestBeginDate = beginAt }
    return SessionTask(session: session, task: task)
  }

  func allTasks(_ completion: @escaping ([UploadTask]) -> Void) {
    let sessions = [session(wifiOnly: false), session(wifiOnly: true)]
    let group = DispatchGroup()
    let collectLock = NSLock()
    var collected: [UploadTask] = []
    for session in sessions {
      group.enter()
      session.getAllTasks { tasks in
        collectLock.lock()
        collected.append(contentsOf: tasks.map { SessionTask(session: session, task: $0) })
        collectLock.unlock()
        group.leave()
      }
    }
    group.notify(queue: .global()) { completion(collected) }
  }

  private func session(wifiOnly: Bool) -> URLSession {
    lock.lock()
    defer { lock.unlock() }
    return (wifiOnly ? self.wifiOnly : background)!
  }

  private static func makeSession(identifier: String, wifiOnly: Bool,
                                  delegate: URLSessionDelegate) -> URLSession {
    let config = URLSessionConfiguration.background(withIdentifier: identifier)
    config.isDiscretionary = false
    config.httpMaximumConnectionsPerHost = 4
    config.waitsForConnectivity = true
    config.allowsCellularAccess = !wifiOnly
    config.allowsConstrainedNetworkAccess = !wifiOnly
    config.allowsExpensiveNetworkAccess = !wifiOnly
    return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
  }
}

private final class SessionTask: UploadTask {
  let key: String
  private let task: URLSessionTask

  init(session: URLSession, task: URLSessionTask) {
    key = TaskMap.key(session, task)
    self.task = task
  }

  var taskDescription: String? { task.taskDescription }
  var isLive: Bool { task.state == .running || task.state == .suspended }
  var beginAt: Date? { task.earliestBeginDate }
  var bytesSent: Int64 { task.countOfBytesSent }
  var hasResponse: Bool { task.response != nil }
  func resume() { task.resume() }
  func cancel() { task.cancel() }
}
