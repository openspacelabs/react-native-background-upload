# Classify each response in one small unit, retry without a deadline, and never lose a response that already landed

## Context

The classification of a response into success or failure is the logic with the highest consequences in the library. A wrong "terminal" drops a request the server never got. A wrong "retry" sends a request twice, or retries a request that can never succeed.

Servers do not use status codes in one way. A server can answer 409 with several meanings, and only the message in the body shows which one. Some mean the work is already done and some mean a bug. A 4xx can also be temporary on a given server.

The platform can stop work at any moment. On Android a stop cancels the run's coroutine job, and a suspension on a cancelled job throws. If that happens between a response and the write that records it, the entry goes back to queued and the request is sent a second time. On iOS the system daemon runs the tasks, and it can start a delayed task while the app is dead, or drop one at once.

## Decision

### Classification

Classification lives in a small unit with no session state, so it is easy to examine. The iOS unit mirrors the Android one of the same name. Both give these verdicts:

| Result of the attempt | Verdict |
| --- | --- |
| 2xx, or a matching accept rule | Accepted |
| 401, 403 | Auth: the entry parks |
| 408, 429, 5xx | Transient |
| Another 4xx that matches a transient rule | Transient while under the rule's `maxRetries`, else terminal |
| Another 4xx in the exempt list (default 404) | Transient |
| Any other 4xx, a 1xx, a 3xx the client did not follow | Terminal http |
| I/O error with the payload file gone | Terminal file |
| Any other I/O error | Transient |
| Anything else | Terminal unknown |

A 1xx or an unfollowed 3xx is terminal because the answer will not change on a retry.

An accept rule treats a non-2xx response as success. Its `bodyIncludes` lets the caller accept only the meanings of a status that are a success.

When a transient rule matches a response, that rule decides the verdict even after its cap is reached. Once `maxRetries` is used up the response is terminal, even when the status is also in the exempt list. The exempt list does not rescue it.

On iOS the classifier never sees `NSURLErrorCancelled`. The caller decides a cancellation from the purpose it recorded for the task: a pause or a supersede gives no outcome, and any other cancel is retried. A cancel that the library did not ask for (the system, a force-quit) is a transient failure. It never produces a cancelled outcome and is not an attempt event.

### A file error is terminal only when the file is gone

A file that exists but cannot be read at the moment is a transient failure. On iOS that happens under data protection, before the first unlock or while the device is locked.

When a send fails on Android, the library probes whether the payload file still exists. A probe that itself fails reads as "present", so a flaky check becomes a retryable network error and not a terminal "file gone".

When the iOS session cannot open the staged body, the file decides the result. If it is gone it can never be sent, so the entry settles with a file error. If it is still there, the attempt is tried again later. The same rule holds when a part file cannot be built: only a missing or short blob can never succeed, so only that settles the entry with a file error. Any other failure, such as a full disk or protected data before first unlock, may pass later, so the part is built again after a backoff.

### Transient rule counts

A transient rule's count is stored under an identity key with one format on both platforms: the status in decimal and, when `bodyIncludes` is set, a `|` and the text unchanged. Examples are `404` and `400|Bad Request`. A status holds only digits, so the first `|` ends it. Two rules share a key only when status and `bodyIncludes` are equal, and no escaping is needed.

`maxRetries` is not part of the key, so a changed cap applies to the count so far. The list position is not part of it, so a reordered list keeps each count. The shared vector `test-vectors/transient-rule-identity.json` pins the format on both platforms. The identity is computed and not persisted; on Android it is a getter and not a field, so Gson does not write it.

In a chunked upload each part counts its transient failures on its own, so each part gets the full `maxRetries` of a rule.

On Android the count is checked and raised under the store lock, so two writers cannot both pass the cap. The count read before the attempt can be stale when parts run in parallel, so the store's result decides whether the cap is reached. A chunked entry counts on the part with the given range start. The start names the part, not the index, as a defensive choice: today JS rejects unsorted parts and a live re-enqueue keeps the generation only for the same parts, so the index would also work. A lost write, another generation, or no part with that start allows the retry: one retry too many, never one too few.

### Backoff with no deadline

The backoff comes from the attempt count. An entry retries until a result settles it or the app cancels it: there is no deadline.

The default policy is base 1 s, max 2 h, jitter 0.2 and exempt `[404]`. On iOS the resolved policy is not `Codable` on purpose. Only the overrides are persisted, and the policy is rebuilt from them, so the defaults can change between releases.

On iOS no retry starts sooner than the minimum backoff of 1 s, whatever the policy says. A base or max of 0, NaN or infinity must neither remove the wait nor trap. A request's own retry policy is saved with its entry as JSON, and JSON has no NaN or infinity, so such a request cannot be saved. Those values can only arrive through `configure()`, which applies them in memory even when the settings file cannot hold them.

iOS also keeps a floor under the backoff as a safety net. The next attempt never begins within `baseMs` (at least the minimum backoff) of the start of the previous one, however that one ended. An attempt that ended before its own start, because the daemon dropped a delayed task at once in a way the check below did not catch, gets no task for `baseMs`, so such failures cannot spin. That wait is in process and bounded, so a clock that moved cannot stall the retry. The floor is in memory only, and a relaunch starts without it.

### Delayed retries on iOS

A retry with a delay is a task created at once with `earliestBeginDate`, so the system daemon starts it on time whether the app lives or not. The row stays queued with `nextAttemptAt`. The attempt ordinal and request id are saved before the task exists; a failed save creates no task and tries again later.

A chunked part works the same way. After a transient part failure the next task is created at once with a begin date after the backoff. The delayed task holds the part's slot.

In `willBeginDelayedRequest`, when a delayed retry starts while the app is alive, the library returns a request rebuilt from the entry's current headers, so an `updateHeaders()` during the backoff reaches the retry. It cancels the task when the entry moved on. A delayed part task that began while the app was dead reports progress with no earlier `willBeginDelayedRequest` callback in this process, so the first progress also clears the stored begin date.

### A delayed task that never reached the daemon

A delayed iOS task that ends before its begin date, with no response and no body byte sent, never reached the daemon: `nsurlsessiond` refused the connection, which a simulator build without entitlements does. It is not an attempt, so it produces no attempt event and no rejection count.

All three conditions are tested and not the time alone, so a clock that moved during the wait cannot turn a real failure into this case. The error code is not used, because -1 also comes with real failures.

A retry at once would create another delayed task that fails at once, in a tight loop. For a simple entry the library waits out the rest of the delay in process, and the attempt keeps its ordinal and request id. For a part, the coordinator keeps the begin date and refills once that date has passed; the new task takes a new attempt ordinal, as every part task does.

More generally, a simple attempt that waited and never ran (a move to the other session, or a delayed task that never reached the daemon) is created again with the same ordinal and request id, but only while the entry still holds such a waiting attempt. A task replaced before it sent a body byte also keeps its ordinal and request id.

### No suspension between a response and its write on Android

A response can arrive on a job that was already stopped. From the send's return to the settle write, or to the write of a part's accepted flag, nothing may suspend. A suspension on a stopped job throws, the response is lost, and the request or the part is sent again. Tests named "lands as the run is stopped" pin this.

Three places carry the rule. An accepted response of a simple entry returns straight to the settle. A part's accepted flag is saved with no suspension after the response. The worker sends inside the transfer gate's `withPermit`, so the gate may not suspend after its block returns, in either the normal or the high-priority lane.

The library's own await replaces a plain `suspendCancellableCoroutine`. The plain one drops a value when the stop comes after the resume and before the coroutine runs again, and throws the cancellation. For an upload that throws away a response already read, and the request is sent again. The library saves the result before the resume and returns it when a stop finds it there. After such a return the caller's job is cancelled, so each caller must reach its save with no suspension in between.

The limits of that await are deliberate. A response not yet read when the stop lands is still lost, because the stop cancels the call. The cancellation handler runs at a stop, also after a resume that still waits for dispatch; cancelling a call whose response was already read and closed does nothing. When a failure, not a response, lands before the stop, kotlinx delivers the exception and the library leaves that behavior unchanged. The attempt then counts as a transport failure, and its backoff sleep is what ends the stopped run.

## Consequences

With no deadline, a request that keeps failing with a transient verdict stays in the queue until the app cancels it. The app owns that decision.

A transient rule can allow one retry too many when a count write is lost. A changed `maxRetries` applies to counts already made.

The iOS backoff floor does not survive a relaunch, so the first attempt after a relaunch can start sooner than `baseMs` after the previous one.

These rules must stay true:

- The Android and iOS classifiers give the same verdict for the same input.
- The transient rule identity format stays equal on both platforms, and `test-vectors/transient-rule-identity.json` changes together with both.
- New Android code between a send and its settle or accepted-flag write does not suspend.
- The iOS never-reached-the-daemon check keeps all three conditions.
- The resolved retry policy on iOS stays out of persisted files.

Files that depend on this decision:

- Android, under `android/src/main/java/ai/openspace/backgroundupload/`: `RetryClassifier.kt`, `UploadOutcome.kt`, `EntryRun.kt`, `WorkerOps.kt`, `UploadWorker.kt`, `ChunkedUploadWorker.kt`, `UploadUtils.kt`
- Android tests, under `android/src/test/java/ai/openspace/backgroundupload/`: `EntryRunTest.kt`, `UploadOutcomeTest.kt`, `UploadTransportTest.kt`
- iOS: `ios/RetryClassifier.swift`, `ios/UploadOutcome.swift`, `ios/QueueSettings.swift`, `ios/QueueCoordinator+Simple.swift`, `ios/ChunkedCoordinator.swift`, `ios/Tests/CoordinatorMinimumBackoffTests.swift`
- Shared: `test-vectors/transient-rule-identity.json`
