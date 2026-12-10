# iOS keeps its upload state in one process-wide owner and rebuilds it from disk and the daemon at every launch

## Context

A background URLSession hands tasks to a system daemon that outlives the app. The daemon can finish a task while the app is dead, relaunch the app with no JS, and replay completions after the relaunch. After a background wake the system may suspend the app right after a delegate callback returns, or as soon as it gets its background completion handler back.

The process can die between any two disk writes. Each pair of writes that belongs together therefore needs a rule for the state a crash leaves between them.

The TurboModule instance comes and goes with the JS runtime. React Native runs `invalidate` asynchronously and stops waiting after 10 s, so a replacement module can register before the old one is torn down.

A URLSession copies its configuration when it is created, and `allowsCellularAccess` and the related flags are properties of the session. Concurrent PUTs of one part number are unsafe on the server, and a request that is sent twice can be stored twice.

## Decision

### One owner for the whole process

One object that lives for the whole process owns the two background URLSessions and their delegate. This keeps one delegate per background session identifier, and the response buffers and task ownership stay correct across a reload.

The owner is created on first access, by the TurboModule or by the AppDelegate hook for `handleEventsForBackgroundURLSession`, whichever comes first. The second path matters: on a system relaunch there may be no JS at all, and creating the owner recreates the sessions so the daemon can deliver the events it queued. Registering the module as event delegate in `init` also forces the owner into existence. Storing a completion handler touches the singleton first, so in a relaunched process the sessions exist and the handler deferral is claimed before the handler is stored.

The coordinator is created, and its index loaded from disk, before the sessions are created. No session callback can arrive before the state is ready.

### Two sessions

The library keeps two background sessions, one that may use cellular and one for Wi-Fi only. A task keeps the session it started on. Both sessions exist from init, so reconcile sees every task. Every setting is applied to the configuration before the session is created, because a later change would have no effect.

`httpMaximumConnectionsPerHost` is 4. Every part of a chunked upload has its own task from the start, so this session limit on transfers to one host is what paces the parts. The library has no other concurrency limit.

The queue-level `wifiOnly` setting picks the session that entries without their own `wifiOnly` use. When it changes, a running task finishes on the session where it started, and a queued entry whose retry waits in the daemon is moved to the new session. An entry that pins `wifiOnly` stays. Setting the value it already has writes nothing and resolves, so a call at every app start does not fail on a full disk.

### One coordinator, one serial queue

One coordinator owns the store, the settings, the in-memory index, the journal and the task map. It schedules every entry and makes every emit. Every state change runs on one serial queue, shared with the chunked coordinator. It keeps four rules:

1. Write-ahead: an entry, its body and each attempt ordinal are on disk before a task exists.
2. Journal before emit: a terminal is a journal file before any emit.
3. Store first, then index, then the state event.
4. The module queue never waits on the coordinator queue, except in the synchronous delegate hops, which never wait on JS.

The `didCompleteWithError` hop to the coordinator queue is synchronous. The journal write for a terminal must land before the delegate callback returns, because after a background wake the system may suspend the app right after the callback. The replay bookkeeping for a completed task runs in a `defer`, after the completion moved the entry, so a grace wait that ends there sees the new state.

Two more lock orders are one-way to prevent a deadlock. The diagnostic log's queue may wait for the coordinator queue, and the coordinator queue never waits for the diagnostic queue. The coordinator queue may wait on the main thread, and the main thread never waits on the coordinator queue. The second order exists because `UIApplication` is main-thread only, so the remaining background time is read with a synchronous hop to main.

The event delegate is guarded by its own lock and not the response buffer lock, so creating the singleton never waits on the lock that guards the delegate.

Without a `methodQueue` override, React Native gives a TurboModule its process-wide shared queue. The library's synchronous journal and task-map disk I/O would then stall unrelated native modules, and also React Native's own `invalidate`, which queues behind it. The legacy bridge gave every module its own queue; a TurboModule must ask for one, and this module does.

### The in-memory index

An in-memory copy of every stored entry, guarded by a lock, serves `getRequests()`. That call is synchronous on the JS thread, so it never touches the coordinator queue or the disk. The coordinator queue updates the index after every store write.

The index loads synchronously in the initializer, before any session exists. `getRequests()` is therefore correct from the first moment JS can call it, legacy rows included.

### Launch order on disk

At boot, before anything reads, counts or cleans the entry directories, interrupted entry saves are finished. A promoted entry must be in the index, and its directory must never count as a directory with no entry. For a directory with `entry.json.tmp` the rules are:

- No `entry.json`, and the tmp decodes to the entry of this directory: the tmp is renamed onto `entry.json`. The app asked for the request even when the process died before the enqueue resolved.
- No `entry.json`, and the tmp does not decode: both stay.
- A readable `entry.json`: the tmp is a later save that did not finish, so `entry.json` wins and the tmp is deleted.
- An unreadable `entry.json`: both stay.

Only `entry.json.tmp` is read, so v9 files are untouched, and hidden set-aside directories are skipped.

Removing an entry directory deletes a stray `entry.json.tmp` first and syncs that delete. A removal that is cut short must never leave the tmp alone in the directory, because boot would promote it and bring the request back.

The first step of a forget that must not half-happen renames the id directory to a hidden name in the store root. It is one rename, so either the row is gone from the store listing or nothing moved. At launch, before the index loads, a set-aside directory means a cancel of a settled entry did not finish. The launch finishes it when the outcome files can be deleted, and puts the row back when they cannot. When the id has a directory again, the forget already passed its journal step and only the discard failed, so the set-aside copy is discarded.

One boot snapshot is recorded per process, after the v9 import so its legacy rows count. The boot time is read before the hop to the diagnostic queue, because the injected clock must not be called off the thread that created the coordinator. The disk count runs on the diagnostic log's queue, so it delays neither the creating thread nor the coordinator queue. The orphan cleanup then runs as one block on the coordinator queue, only over the orphans the count listed. On that queue no enqueue is between staging its body and saving its entry, because an enqueue runs there from start to end, and the cleanup runs before or after reconcile and never during it.

### Outcomes already in the journal

At relaunch, before any task is matched, every live row whose current generation already has an unacknowledged outcome in the journal takes that outcome, so the request is never sent again.

A settle whose journal write landed but whose `entry.json` save failed leaves a live row on disk for an outcome that already happened. The repair moves the row to that outcome without an emit, because the journal drain delivers it. It applies only when the event belongs to the row's current generation. An ack from JS can run before this repair, so the ack applies the journaled outcome to the row first and then decides whether to forget it.

A completed or cancelled row whose outcome file is gone can never be acknowledged. This happens after a crash between the delete of the file in ack and the forget, or when the journal write failed and the process died. At relaunch such a row and its bytes are forgotten. An error row stays, as it does after an ack, until `cancel()` or a same-id enqueue. For JS a completed entry in this state is gone, so a same-id enqueue that finds one forgets it and starts a new entry.

### No task before the first reconcile

Until the first reconcile has matched the daemon's tasks to the entries, no task is issued. A task made then could duplicate one the daemon already holds. An issue that arrives in that window saves the queued state and the wait, and reconcile issues the entry.

A wait follows an attempt that ran, namely a completion that landed before reconcile. The next ordinal is therefore minted at that point: reconcile keeps the ordinal of a waiting attempt and must not reuse the one that ran.

Before the first reconcile the process owns no task. A delayed task that asks to begin in that window is accepted when the entry wants it; reconcile then adopts or cancels it.

### Reconciling simple entries

A queued or running simple entry with no live task after a relaunch has one of three causes. The task map tells them apart, because a key is removed only when a completion is handled.

- No key for the waiting attempt: the task never reached the daemon, because of a crash between the save and `resume()`. It never ran, so it is issued again with the same wait, attempt ordinal and request id.
- A key and no live task: the daemon may have finished the task while the app was dead and will replay its completion. The coordinator opens a grace wait (10 seconds) for the replay.
- The grace wait ends and no replay moved the entry: the task is lost. Its key is removed, because it would send every later launch through the same wait. A lost task may have run, so the next attempt gets a new ordinal and a new request id, and a late replay of the lost one is dropped as stale.

A task whose recorded purpose is superseded can still be live after a relaunch, because the process died before the daemon applied the cancel. Reconcile never adopts it and cancels it again. Its replacement, or the re-issue in reconcile, drives the entry.

A crash between the settings save and the entry saves of a pause or resume leaves rows that do not match the gates, so reconcile applies the gates to every row.

A crash between the task map write and `resume()` leaves a task suspended in the daemon. Reconcile resumes every adopted task it still holds. It does this after its settles and pauses, so a task they stopped sends nothing. `resume()` on a running task does nothing.

### Reconciling chunked entries

After a relaunch the chunked coordinator adopts the daemon's live part tasks of the current incarnation, one per part index, and cancels the rest: tasks of a replaced plan, tasks for an accepted part, and duplicates. Then it refills.

A pending part that has a task map key but no live task finished while the app was dead, and URLSession may replay its completion. The coordinator holds that part's slot for the grace period, so no second PUT of the part starts, and it keeps the part file.

A replayed completion can land after its part slot was given to a new task. That new task is a duplicate PUT and reads the same part file, so it is cancelled before the part file is removed.

A failed completion from a task this process does not own is a relaunch replay or a superseded duplicate. The live task, or the refill at the end of reconcile, drives the part, so the failure changes nothing and the part file stays for reuse.

### Holding the background completion handler

While a relaunch reconcile runs, a grace wait is open or part slices are queued, the system must not get its background completion handler. It could suspend the app before the refill enqueues the next tasks, which would leave parts with no daemon task and no future wake.

`urlSessionDidFinishEvents` therefore does not call the handler at once. The completions it just delivered may have queued part slices, and a relaunch reconcile may be in flight. It parks its session id and holds a deferral until the coordinator is idle, and the last release calls the handlers of the parked ids. When the deferrals reach zero, a parked session id that has no stored handler is dropped. If it were kept, the handler of a later wake could be called before that wake's events ran.

The deferral is claimed before the launch reconcile is queued, and it is released only after the reconcile, every grace wait it opens and every queued part slice. A system relaunch reaches this code inside the initializer of the singleton, and the AppDelegate hook finishes that initializer before it stores the handler, so the claim always comes before any release.

At most one slice block is queued per id. The block takes its id out and then refills, which queues the next block when parts are left. A slice block calls `releaseIfIdle` before its id leaves the queued set. This releases only when a background wake is short on time: the handler then goes back to the system at once. The rest of the plan is built at the next wake or launch, which usually comes because the tasks of the first slice finish. A first slice that could not be built has only an in-process timer.

### Tasks the daemon refuses

The daemon can refuse a connection for a task at once. The task completes with `NSURLErrorUnknown` (-1), no response and no byte sent. A simulator build with no entitlements always gets this. The coordinator does not count a refusal as an attempt or a rejection, emits no attempt event, and keeps the begin date, so the entry or part gets its task again only after the wait. Refused tasks therefore retry at the backoff rate and the queue does not spin in a tight loop.

A task that sent bytes or got a response did reach the daemon, even when it ended before its own begin date, for example after a clock change. It counts as an attempt. The minimum-wait floor holds the next task back for the base backoff, and the begin date carries the full backoff.

### Objective-C exceptions

When a background session cannot read the file, `uploadTask(with:fromFile:)` raises an Objective-C exception and not an error. Swift cannot catch it, and an exception that unwinds through a Swift frame ends the process. A small Objective-C helper runs the call inside `@try` and returns the exception to Swift as a value, which becomes a cannot-open-file error. The queue then settles or retries by the kind of error.

### Events to JS

The TurboModule class is a thin shell. It adapts the codegen spec to the Swift engine, adopts the event delegate protocol and forwards events to the generated emitters. The delegate is nil whenever JS is not there: a headless relaunch, before the module exists, or after a reload tore the old one down. Every terminal outcome is journaled before it reaches the delegate, so dropping a live event is always safe.

A module deregisters as event delegate only if it is still the registered one. Because `invalidate` is asynchronous and React Native stops waiting after 10 s, the replacement module can register first, and an unconditional clear would stop every event for the rest of the process.

Events are emitted on the engine's serial queue. The generated emitter locks its own state and dispatches each listener through the JS CallInvoker, so it is already thread-safe and asynchronous onto the JS thread. A hop to the main queue would open a window in which the TurboModule is torn down before the block runs.

The emit sits in a try/catch, and the catch is required. The generated `emitOnX` calls a `std::function` that is installed only when the TurboModule is constructed, which happens after `init` registered the delegate. An event in that gap throws `std::bad_function_call`, and so does one emitted with no JS listener. Both are harmless, because the terminal outcome is already in the journal and JS gets it from `getUnacknowledgedEvents`.

### Headers and packaging

The TurboModule header imports the generated spec header, which is Obj-C++ only and raises `#error` in plain Obj-C. The podspec marks the TurboModule header private and keeps it out of the public umbrella, so it never reaches a consumer's `.m` file and a consumer's plain Obj-C module import still compiles.

The setter for the background session completion handler is on the Swift class for this reason. A consumer's plain Obj-C AppDelegate reaches it through the module import.

The header of the Obj-C exception helper is public, so the Swift half of the module can see it through the umbrella header. It must stay Foundation-only, because both the module's Swift code and plain Obj-C consumers import that umbrella.

The generated Swift header is imported with two spellings behind `__has_include`. Both are needed so the pod builds with `use_frameworks!` and with static linking.

### Host-side tests

The queue logic reaches the platform only through a few protocols. The module file implements them over the two background URLSessions and the TurboModule emitters, and the unit tests implement them with fakes. Everything behind the protocols imports Foundation only, which lets it build and test on the host with SwiftPM.

`ios/Package.swift` exists only for these tests (`swift test` in `ios/`). The module file and the `.mm` import React and UIKit, so they and the Obj-C exception helper are not in the package. The podspec excludes `ios/Package.swift`, `ios/Tests` and the SwiftPM build output through `exclude_files`, so they do not compile into the pod.

## Consequences

The host app must forward `handleEventsForBackgroundURLSession` to the Swift class from its AppDelegate. Without it a system relaunch with no JS never recreates the sessions.

After a relaunch, an entry whose task finished while the app was dead can wait up to the grace period before it moves. A task that is lost may have run, so its request can reach the server twice with two different request ids.

Disk I/O on the coordinator queue is synchronous by design, and the synchronous delegate hop blocks the session's delegate queue for each journal write. The lock orders above must hold: nothing on the main thread or the coordinator queue may wait in the forbidden direction.

A new write that belongs with another write needs its own crash rule in reconcile or in the launch steps. A new task-creating path must respect the first-reconcile gate and the write-ahead order.

Code behind the transport protocols must keep importing Foundation only, or the host tests stop building. The TurboModule header must stay private and the exception helper header Foundation-only, or plain Obj-C consumers stop compiling.

These files depend on the decisions above:

- `ios/RNBackgroundUpload.swift`, `ios/RNFileUploader.h`, `ios/RNFileUploader.mm`, `ios/RNBGUCatchException.h`
- `ios/QueueCoordinator.swift`, `ios/QueueCoordinator+Reconcile.swift`, `ios/QueueCoordinator+Simple.swift`, `ios/QueueCoordinator+Outcomes.swift`, `ios/QueueCoordinator+Enqueue.swift`
- `ios/ChunkedCoordinator.swift`, `ios/QueueStore.swift`, `ios/RequestIndex.swift`, `ios/Transport.swift`
- `ios/Package.swift`, `react-native-background-upload.podspec`
- `ios/Tests/CoordinatorRelaunchTests.swift`, `ios/Tests/CoordinatorSimpleTests.swift`, `ios/Tests/CoordinatorChunkedTests.swift`
