# iOS replaces tasks created in the background when the app becomes active

## Context

iOS starts a background URLSession task that was created while the app was not active at its own discretion. Apple's documentation for `isDiscretionary` says that for a transfer started in the background the system assumes true and ignores the value set. Such a task can wait for the system, for example until the device charges. A task created while the app is active does not have this problem.

The process cannot know exactly what the upload daemon did. `countOfBytesSent` is what the process last heard from the daemon. After a suspension it can lag, because the daemon can send a body while the app is suspended and its progress and completion callbacks reach the process only after `didBecomeActive`. "0 bytes sent" is therefore not proof that a task sent nothing.

## Decision

### Which tasks are replaced

Each task records in the task map whether it was created while the app was active. When the app is active, the coordinator replaces every live task that was created while the app was not active and has neither sent a body byte nor received a response. The replacement is created while the app is active.

Tasks created before the field existed have no value and count as background tasks, so the first activation after an upgrade replaces them too.

A request with an empty body is not replaced. With 0 bytes to send, "0 bytes sent" cannot tell whether the request went.

### When the replacement runs

The replacement runs 2 seconds after the app becomes active, not at once. The wait lets the daemon's late callbacks land, so a task that already sent its body, or already finished, is not seen as not started and sent a second time.

On a relaunch, `didBecomeActive` can arrive before the coordinator has matched the daemon's surviving tasks to its entries. Nothing is replaced until that reconcile is done; the replacement then runs after the usual delay.

The replacement runs only while the app is active. If the app is no longer active, a task made now would be a background-created task too. The old tasks are kept, with their place in the system queue, and the normal refill plan continues.

### App-state flags

Two app-state flags are kept. Both are set from notifications, because reading `applicationState` needs the main thread. The progress throttle uses foreground (1 s) versus background (10 min). The flag for new tasks is narrower: only an active app counts as foreground.

The active flag is set from the `UIApplication` notifications on the main thread and read on the coordinator queue when a task is created. It is guarded by a lock and set without a hop to the queue, so a task created right after the app resigns active is tagged as a background task.

The session owner can be created after `didBecomeActive` was already posted. It therefore also reads the application state once on the main queue and reports an active app to the coordinator.

### Simple requests

A replaced simple attempt keeps its attempt ordinal and request id, because it never sent its body. A new task also keeps what is left of the old one's backoff.

A replacement shares its attempt ordinal with the task it replaced, so only the task this process holds may report progress. Before reconcile no task is held and none was replaced, so there the task's own identity, including the use of the id, must match.

The checks can miss a body that the daemon sent but has not reported yet. The request is then sent twice. Each copy of a simple request carries the same `X-Request-Id`, and either copy that lands completes the entry.

### Chunked parts

Part tasks that were created in the background and have not sent a body byte are replaced the same way, and a new part task keeps what is left of the old one's backoff.

The work goes one slice at a time. Each old task is cancelled in the slice that replaces it, so a part keeps its old task until the new one exists. If that slice cannot be built, the part waits for the refill after a backoff.

The check for which tasks to replace runs again in every slice. An old task that the daemon started while it waited for its slice is sending, so it is kept.

Old tasks are cancelled as superseded, so their callbacks produce no outcome. If one landed before the cancel took effect, the part is accepted and its new task is stopped.

## Consequences

A simple request can reach the server twice when the daemon sent the body and had not yet reported it. The server must treat two requests with one `X-Request-Id` as one. The 2-second wait makes this rare and does not remove it.

Uploads created in the background do not start faster until the user opens the app. A request with an empty body stays at the system's discretion.

The task map must keep the created-while-active field, and a missing value must keep meaning "background".

These files depend on the decision: `ios/QueueCoordinator.swift`, `ios/QueueCoordinator+Simple.swift`, `ios/ChunkedCoordinator.swift`, `ios/TaskMap.swift`, `ios/Transport.swift`, `ios/RNBackgroundUpload.swift`. `ios/Tests/CoordinatorForegroundTests.swift` covers it.
