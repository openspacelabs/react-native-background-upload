# Journal every settled outcome before emitting it, and delete it only on a JS acknowledgement

## Context

A request can settle while no JavaScript runs. An Android worker can run headless, in a process where React never started. On iOS the system relaunches the app in the background to deliver URLSession results. A React Native reload also tears down the JS side while native work continues.

An event emitted to a dead JS side is lost. If the outcome of a request is lost, the app never learns that the request finished, or the library sends the request a second time. A handler in the app can also fail, or the app can register the handler for a key after the outcome arrives.

Native code therefore needs a durable record of each outcome, and a rule for who delivers it: the live event or the replay at the next launch. Exactly one of them must deliver it.

## Decision

### The journal

Native writes a settled outcome to the journal before it emits the outcome to JS. It deletes the record only when JS acknowledges it. An outcome that fires while JS is dead survives to the next launch.

Each record is its own file, written with tmp, fsync and rename, so a crash in the middle of a write cannot corrupt another record. On iOS the files are `RNFileUploaderEvents/<eventId>.json`.

Event ids are UUIDs that native mints, and an id is a file name in the journal directory. Ids come back from JS in `ackEvents`, so Android ignores any id that does not match the UUID character set.

On Android a cap of 1000 records is a runaway guard for the case where nothing ever acknowledges. It drops the oldest records. On both platforms the prune never deletes a record that a queue entry still names: an entry whose outcome file is gone cannot be acknowledged, so it would stay in the queue forever.

The iOS journal is synchronous on a serial queue and is not an actor. The URLSession delegate must journal an outcome before it emits it, and an actor would make that ordering asynchronous.

### Live event or drain, never both and never neither

JS subscribes to the settled event and then asks for the unacknowledged outcomes at once. That drain call makes the caller the journal's listener. From then on a settle is emitted live.

Each record carries a delivery count. While a listener is set, a new record starts at 1 delivery and is emitted live. While none is set, it starts at 0 and the next drain delivers it. The caller journals first and emits only when the count is above 0.

On Android the drain sets the listener and scans the journal under one journal lock, and an append decides the count under the same lock. On iOS the drain marks the listener ready on the coordinator queue before it reads the journal, and a settle checks for a listener after the journal append. A drain that ran before the check already set the flag; a drain that runs after it reads the journal and counts the event. On both platforms a settle that races the first drain reaches JS exactly once.

On Android the event goes to the module whose JS drained the journal, so the delivery the journal counted reaches that JS. On a React Native reload the new module instance is created and drains the journal before the old instance is torn down. The journal therefore tracks listeners by instance, and the old instance's `stopListening` does not clear the listener the new instance set.

### Order of a settle

On Android a worker's settle journals, then changes the entry, then emits, all under the store lock. A cancel, pause or replace lands either before the settle, and this run's outcome is dropped, or after it. A record of the same generation already in the journal wins and this run's outcome is dropped: one life of an entry has one outcome.

On iOS `settle` is the one terminal path. It journals the outcome, cancels the remaining tasks, emits the last progress, saves the settled row, emits state, then emits settled with deliveries 1 when a listener exists. With no listener the outcome stays at deliveries 0 for the drain.

### A failed journal write at a settle

A failed journal write still settles the entry, because the request already ran and a retry would send it twice. The record is held in memory and counts as journaled in every read and ack. A timer writes it once the disk allows. A process death loses it.

On Android the worker's settle uses an append that never throws, and the timer retries from 5 seconds, doubling up to 10 minutes. On iOS the event is emitted from memory, a timer retries the write, and an ack finds the row by its `settledEventId`.

### A settle whose store write was lost

A live entry with a journal record of its own generation means the settle was journaled and its store write was lost, through a process death or a failed save. The newest record is applied and the request is not run again. On Android the boot sweep and a worker's start share this rule; WorkManager can run the entry again before any boot sweep, so the start must apply it too. A failed store write at a settle leaves the record for the ack, the next run start or the boot sweep to apply.

### Acknowledgement

An acknowledged completed or cancelled outcome of the entry's current generation forgets the entry and its bytes. An error keeps the row until `cancel()` or a same-id enqueue.

When the acknowledged record belongs to a live entry, the settle was journaled and emitted but its store write failed. The record is applied first. Otherwise the boot sweep finds no record after the ack and runs the finished request again. When that save also fails, the record stays unacknowledged.

### Cancel on Android

`cancel()` of a live entry journals a "cancelled" outcome, and the entry is forgotten after its ack. `cancel()` of a settled or legacy entry forgets it at once with its bytes and unacknowledged outcomes. With no row, the id's directory is deleted when it has no entry file. A live entry that already has a record of its generation gets that record applied, not a second outcome.

A failed journal write rejects with `E_STORAGE` and changes nothing. A failed entry save after the journal write also rejects, but the cancel is durable: the work is stopped, the record is emitted, and a later ack, cancel, worker run or boot sweep applies it. The work is cancelled even though the save failed, because a request still running would settle a second outcome. iOS behaves the same way.

### Delivery in JS

The JS delivery layer handles each settled event in these steps:

1. Dedupe by `eventId`, and drop a malformed event.
2. Run one id's outcomes in order.
3. Wait for the id's in-flight `mutate()`.
4. Acknowledge a cancelled outcome without a handler.
5. Look up the key, run the handler, and acknowledge only after the handler's promise resolves.

An unknown key or a rejected handler leaves the outcome unacknowledged, so native redelivers it at the next launch. An outcome with an unknown key is also held in memory, and it is routed again when `define()` registers the key in the same session.

Delivery subscribes to live settled events before it drains the journal, so nothing that settles during the drain is missed. Live events that arrive during the drain are buffered so replayed outcomes deliver first. The `eventId` dedupe absorbs an event that shows up in both the drain and the live stream.

When native's enqueue promise settles, `mutate()`'s own await and the caller's continuation both run as microtasks after it. Delivery waits one macrotask (`setTimeout` 0) after the enqueue promise, so the handler runs after them. The caller of `mutate()` then has the id before any handler sees it.

`define()` can release an earlier held outcome of an id while a later outcome of that id waits on `mutate()`. The earlier outcome must go first to keep the id's order. The loop that takes released outcomes is written inline in `route()`, not as a call to `drainReleased()`. The final empty check and `settle()`'s definition lookup must run in one synchronous step: an await between them would let a `define()` slip in and reorder the outcomes.

### Cancel and held outcomes in JS

On a settled entry, native cancel also drops the unacknowledged outcomes, so outcomes held in JS for a late definition must not reach a handler later. On a live entry native keeps an earlier generation's outcomes, and dropping the held copies only defers them to the next launch.

`cancel()` forgets the id's held outcomes before it awaits native, so a `define()` of the key that runs while native cancels does not run a handler for the id. It forgets them a second time after native cancel resolves, because an outcome of the id can arrive and be held while the call is awaited. When native cancel rejects, the dropped outcomes were never acknowledged, so native redelivers them at the next launch.

### Listeners in JS

State listeners are stored as one entry per subscription, not per function. The same function registered twice is two subscriptions, and each `remove()` drops only its own. The row cache stores each subscription as its own wrapper for the same reason.

The row cache's state and progress handlers run inside native's event callbacks. A throw there would surface as an uncaught error and stop the app's later listeners of that event. Each handler is wrapped, and a throw becomes a warning.

### Live events are best effort

Live events go to JS through the module's emitters. With no module (a headless worker, a reload) or a dead JS side, an event is dropped. Settled outcomes are journaled first, so a dropped one is replayed from the journal.

An attempt event describes one HTTP attempt before the library interprets it. It is live only and never journaled. Its outcome is "completed" only when the response is accepted, so a 401 is "error" even though the entry parks. Pause, cancel, supersede and a system stop emit no attempt event.

On iOS, progress is throttled per id: one event per second in the foreground and one per 10 minutes in the background. `settle()` forces a trailing event past the throttle. The first event after the library issues a task always passes; that event also moves a delayed retry that began while the app was dead from queued to running. The throttle runs on the URLSession delegate queue, before the hop to the coordinator queue, so a task that reports often never floods the coordinator queue. The foreground flag is set from UIApplication notifications, because reading `UIApplication.applicationState` needs the main thread and the delegate queue is not the main thread.

### Diagnostic log

`takeDiagnostics()` returns records in one shape on both platforms: `{ at, level, message, error?, data? }`. The log keeps the newest 50 records and drops the oldest first.

On Android, warnings, errors and boot snapshots are kept on disk so JS can read them on a later launch. A headless worker has no JS, and a boot snapshot is written before JS subscribes, so a live event would lose both. A headless worker run has no module, so the worker opens the log itself. A write or read failure is swallowed: the log must never break the queue it reports on. After a drain the file is deleted. When the delete fails, the file is overwritten with an empty list, so the next process does not report the same records again.

On iOS the log is in memory only, and a record that no take returned is lost when the process ends. Work passed to `perform` and the drain in `take` run on one serial queue, so a take waits for work that started before it, such as the boot count. `warn` and `info` add a record at once from any thread.

Because the log holds 50 records, repeating records must not crowd out the others. On Android a warning can opt out of the persisted log when it is expected and repeats. Only the first settings write failure in a row is persisted, so retries on a full disk do not fill the log. A structured report written at each start uses `replace()`, which removes the untaken records of the same level and message before it appends. The report then holds one slot, however many starts pass.

### Boot snapshot

The boot sweep writes one diagnostic record with the message "boot sweep" on both platforms, so the app can match it without a platform check. The iOS constant must stay equal to the Android one.

On Android the record holds the entries the sweep schedules and every unfinished WorkManager run. The runs are read before the sweep cancels or schedules anything, so the snapshot shows what an earlier process left. The snapshot is written on every start, even an idle one, and zero counts are reported too, because a v9 leftover count of zero is a value the app reports. It replaces a snapshot JS has not taken, so launches that never drain the log do not push out real warnings. The orphan cleanup runs at this point, after the work is scheduled, on the queue executor where no enqueue is staging.

A delayed WorkManager run holds a JobScheduler slot until it is due. Runs due more than 24 hours ahead are counted so a stale wake is visible. With default retry settings a backoff waits 2 hours at most, so a run due more than a day ahead was left by an earlier version or by a backoff whose `maxMs` is over a day.

The Android leftover count lists directories and reads file sizes only. It opens no file, changes nothing and does not take the store lock, so workers do not wait. A directory with a v9 manifest counts as v9. Any other directory with no entry file is an orphan, including one with a bare `blob`, because a first-generation chunked body of the new queue keeps that name. A directory that changes during the count can be counted either way. An error is a warning and the counts so far are returned.

### Signposts on iOS

Signpost intervals log their detail string, the entry id, with public privacy so that Instruments shows it.

## Consequences

Delivery is at least once across launches and exactly once within a session. A handler can run again after a relaunch when its earlier run rejected or the process died before the ack, so handlers in the app must tolerate a repeat.

An outcome whose journal write failed lives only in memory until the timer writes it. A process death in that window loses the outcome. The library accepts this, because the other choice is to send the request again.

An outcome with no acknowledgement stays on disk. On Android the cap of 1000 can drop old records that no entry names. On iOS, diagnostic records do not survive the process.

Entry ids appear in Instruments with public privacy, so ids must stay free of user content.

These rules must stay true:

- Native journals before it emits, on every terminal path.
- The listener switch and the journal scan stay atomic against an append (one journal lock on Android, the coordinator queue on iOS).
- On Android the lock order is store first, then journal.
- Nothing awaits between the final empty check in `route()` and the definition lookup in `settle()`.
- The "boot sweep" message and the diagnostic record shape stay equal on both platforms.

Files that depend on this decision:

- JS: `src/delivery.ts`, `src/index.ts`, `src/requests.ts`
- Android, under `android/src/main/java/ai/openspace/backgroundupload/`: `EventJournal.kt`, `EventReporter.kt`, `WorkerOps.kt`, `EntryTransitions.kt`, `EntryWorker.kt`, `QueueController.kt`, `UploaderModule.kt`, `AttemptEvent.kt`, `Diag.kt`, `DiagnosticLog.kt`, `BootSnapshot.kt`, `QueueSettings.kt`, `QueueStore.kt`
- Android tests, under `android/src/test/java/ai/openspace/backgroundupload/`: `EventJournalTest.kt`, `WorkerOpsTest.kt`
- iOS: `ios/EventJournal.swift`, `ios/QueueCoordinator+Outcomes.swift`, `ios/QueueCoordinator.swift`, `ios/QueueCoordinator+Simple.swift`, `ios/Transport.swift`, `ios/ProgressThrottle.swift`, `ios/DiagnosticLog.swift`, `ios/Signpost.swift`
