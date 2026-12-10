# A same-id enqueue decides by the stored entry and its body, and every callback proves which use of the id it belongs to

## Context

The app chooses request ids, and it can enqueue an id that the queue already holds. It does so to resume after a relaunch, to send fresh headers, to retry a failed request, or to send a new body for the same object. It can also use an id again after the earlier use was acknowledged or cancelled.

Work from an earlier state of the id can still report afterwards. On iOS a URLSession task runs in a system daemon and can call back after the entry was replaced, after the id was used again, or in a new process. Each use of an id starts again at generation 1 and attempt 1, so the id, generation and attempt of an old task can all match a new use.

Two more platform facts shape the iOS side. `URLSessionTask.taskIdentifier` is unique only inside one session, and the library uses two sessions. Apple documents `taskDescription` only as an app string, with no promise that it survives process death; Apple developer support guidance is to persist task metadata keyed by the stable `taskIdentifier`.

## Decision

### What counts as the same body

A fingerprint decides whether a same-id enqueue is the same request. It covers the body, the url and the method: a different body kind, url, method or content is a different body.

- A data body compares by its JSON. iOS uses canonical JSON, so key order does not matter.
- Form fields compare as sent.
- A file body is its path as sent. File paths compare as strings, because the caller may have deleted the source file after the first `mutate()` resolved.
- A chunked body is the url and range of each part. The `file` path is not included, because the blob that the entry owns is the body, as it was in v9.

Two parts lists are the same upload when count, ranges and urls match, in any order. Headers are not compared. A resume sends fresh headers, for example new credentials, and must still resume instead of starting over.

### The decision table

An enqueue with an id decides by the stored entry:

| Stored entry | Result |
| --- | --- |
| No entry | Create, or adopt a v9 manifest when one exists. |
| Legacy row | Adopt its v9 manifest, else replace. |
| Same body, completed, outcome not acknowledged | Emit the journaled outcome again. The request does not run again. |
| Same body, completed, outcome record gone | Replace, because the outcome was acknowledged. |
| Same body, settled as error or cancelled | Reopen with a new generation and attempts 0. |
| Same body, live | Resume with the new headers and options. |
| Different body, running | Reject with `E_RUNNING`. |
| Different body, any other state | Replace with a new generation. |

When a re-emit finds no listener attached yet, nothing is emitted, and the drain of unacknowledged events delivers the outcome.

### What a same-body enqueue changes

A same-body enqueue replaces the headers, vars and descriptor fields: accept, retry, wifiOnly, priority and the notification flag. On iOS it also sets `expiresAt` to the no-deadline value. The body, url, method, accepted parts and `createdAt` stay.

A reopen of a settled entry starts a new generation. It resets attempts, part rejections and every transient count, because attempts count one generation. The ack of the old outcome then no longer forgets the entry, because an ack forgets only when the generation matches. A live entry keeps its generation and its counts, those of the parts included.

A request in flight keeps what it was built with. On Android a running entry stays running, and its worker reads the new headers before its next attempt. On iOS a task in flight keeps its request, and a retry that waits in the daemon picks up the new headers in `willBeginDelayedRequest`. A paused iOS entry that was parked on auth is unparked, as in the awaiting-auth case.

When a simple iOS request waits out a retry backoff and the caller enqueues the same id and body again, the library retries at once. The waiting attempt never ran, so the new task keeps its attempt ordinal.

A same-id enqueue may move the entry to another key. Whether the entry is paused is therefore decided by the key in the incoming call, not the stored one.

### A rejected or replacing enqueue on iOS

Every path of a same-id enqueue that rejects leaves the previous entry and its body as they were. A new body is staged under a fresh file name, and the old body is deleted only after the new `entry.json` landed.

Before an entry is replaced, a delayed retry task may still wait in the daemon. Its purpose is recorded as superseded before the cancel, so the `NSURLErrorCancelled` completion that follows is dropped.

### Generation and incarnation

The generation counts the lives of one entry: a reopen or a replace starts a new one. On Android every worker transition is guarded by the run's generation.

iOS adds the incarnation, which is the identity of the parts plan and of one use of an id. It is a new random value at create and when the body is replaced, so no two uses of an id share one. A reopen with the same body keeps it; the generation tells those apart. A v9 chunked upload that is resumed keeps its v9 value.

Part tasks and simple tasks carry the incarnation. A late callback whose incarnation differs from the entry's comes from a replaced plan or from an earlier use of the id. Its response is about ranges and urls the entry no longer describes, so nothing is written from it. A task result, cancel callback, progress event or relaunch match from an earlier use must never change a later use.

One case shows why generation and attempt are not enough. A cancel during the relaunch wait leaves the task-map key of the cancelled use in place. When the id is used again, the new use is also on generation 1, attempt 1, so both the key and the task description of the old task match it by id, generation and attempt. Only the incarnation tells them apart.

### Which task may drive a simple entry on iOS

Only the current attempt of the current generation may drive a simple entry, or an older attempt that the library replaced. The task must also belong to the current use of the id, checked by incarnation.

A replaced task is told apart by its recorded purpose. A move to the other session keeps the attempt ordinal, so the ordinal alone cannot tell the old task from its replacement.

A replaced task can finish before its cancel takes effect. Its replacement drives the entry, with one exception. When the replaced task was accepted while the entry is live, the server has the body, so the entry completes, even when the replacement failed and the entry moved to a later attempt.

A pause or an auth park can also race a completion. If the response was accepted, the server has the request, so the entry settles as completed. Otherwise a resume or new headers would send it a second time.

### Task ownership records on iOS

A task carries its owner through the system daemon in `taskDescription`, as a prefix plus JSON, so an id that contains a colon or a slash survives. The description carries `inc`, the incarnation.

The TaskMap is the durable fallback. It maps `<sessionId>:<taskIdentifier>` to the same fields. It is one JSON file, cached in memory and written through on every change. The owner of a task is read from `taskDescription` first and from the TaskMap second, and both are written before the task resumes. Per-task state in memory is keyed by session identifier plus task identifier for the same reason as the map key.

Reconcile prunes TaskMap keys that belong to nothing: a key whose id has no entry, and a simple key from an earlier use of the id. A key of a live task is kept until its cancel callback arrives, because that callback reads the recorded purpose.

### Cancel purposes on iOS

The TaskMap also records why the library cancelled a task. The `NSURLErrorCancelled` callback reads that purpose: a pause or a supersede gives no outcome, and any other cancel comes from the system and is retried. The retry classifier never sees `NSURLErrorCancelled`.

A cancel callback for a task with no task-map key reads as a cancel the system made. When that callback comes from an earlier use of the id, it must not retry the current use.

`pause({})` turns on the global gate and `pause({ keys })` adds keys to the paused set. Each live entry that is now paused stops: every task is cancelled with the purpose "pause" recorded first, so its `NSURLErrorCancelled` produces no outcome and no attempt event. A single-body request restarts from byte 0 on resume. A chunked upload keeps its accepted parts.

### Compatibility with 11.3.0 and earlier on iOS

A task created by 11.3.0 or earlier has no `inc`, so it decodes as nil. Those releases decode a description that has `inc` and ignore the field, so a downgrade still reads new tasks.

`tasksCarryIncarnation` is true when the current use of the id started in a build that writes the incarnation into every simple task. A simple task with no incarnation then comes from an earlier use. The field is nil in an entry that 11.3.0 or earlier created or saved, whose tasks may carry none. Those releases ignore the field and drop it at their next save of the entry.

A simple task that carries an incarnation must carry the entry's. A task with none matches only an entry that 11.3.0 or earlier created or saved, as every task did before. A task in flight across the upgrade therefore still drives its entry and is not sent again.

## Consequences

The app can call enqueue again with the same id and body at any time, and the worst result is a resume or a re-emitted outcome. A different body is refused while the entry runs, so the app must wait for the entry to stop or cancel it first.

A changed url or method makes a different body, which replaces the entry. Changed headers never do.

A file body is compared by path, not by content. The same path with new content counts as the same body.

These rules must stay true:

- Every iOS task records its incarnation, in both `taskDescription` and the TaskMap, before it resumes.
- The library records a purpose before every cancel it makes. A cancel with no recorded purpose is treated as a system cancel and retried.
- A new body gets a new incarnation; a same-body reopen keeps the incarnation and changes the generation.
- The `inc` and `tasksCarryIncarnation` fields stay optional while tasks or entries from 11.3.0 or earlier can exist.

Files that depend on this decision:

- Android, under `android/src/main/java/ai/openspace/backgroundupload/`: `EnqueueRules.kt`, `QueueEntry.kt`, `ChunkedParts.kt`
- Android tests: `android/src/test/java/ai/openspace/backgroundupload/ChunkedPartsTest.kt`
- iOS: `ios/EnqueueParser.swift`, `ios/QueueCoordinator+Enqueue.swift`, `ios/QueueCoordinator+Simple.swift`, `ios/QueueCoordinator+Reconcile.swift`, `ios/QueueCoordinator.swift`, `ios/QueueEntry.swift`, `ios/ChunkedCoordinator.swift`, `ios/ChunkedEngine.swift`, `ios/TaskMap.swift`, `ios/Transport.swift`, `ios/RetryClassifier.swift`, `ios/RNBackgroundUpload.swift`, `ios/Tests/CoordinatorPerUseTests.swift`
