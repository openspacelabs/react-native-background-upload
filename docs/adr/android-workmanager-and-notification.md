# Android runs each upload as a WorkManager chain that carries only the entry id

## Context

An upload must continue when JS is gone, when the process dies and when the device reboots. WorkManager gives that, but it has rules the design must work around. It fails the dependents of a FAILED row without running them. Its cancel marks a row cancelled at once while the old worker's coroutine still winds down. It relaunches workers after a reboot or a quota resume, when the app is in the background, and Android 12 (API 31) restricts foreground-service starts exactly there.

The server adds two constraints. Two concurrent requests for one chunked part are unsafe on it. A request that the phone sends again because of a short timeout can be stored twice.

A JS reload builds the next native module before it tears down the old one, so anything keyed on "the current module" can be cleared by the wrong instance.

## Decision

### Build

The module applies the React Native Gradle plugin because the plugin runs codegen. Codegen generates the TurboModule spec class from the TypeScript spec file named in the `codegenConfig` block of `package.json`, and without the plugin the module does not compile. The `react-android` dependency has no version, because the plugin supplies it. A pinned version could differ from the host app's React Native.

### The module shell

The module is a TurboModule whose spec class codegen generates into the same package. It is created on first JS access, not at app startup. Uploads outlive the module, because WorkManager runs them and the journal records their outcomes, so nothing is lost.

Every promise method runs on one single-thread executor, because enqueue copies files and every method touches the disk. Bridge arguments are parsed on the calling thread before the work moves to that executor, because a `ReadableMap` belongs to the bridge call. `getRequests()` is synchronous and reads the in-memory index only.

The functions that build bridge maps take the map and array factories as parameters. The native `WritableMap` and `WritableArray` need the React Native C++ library, so JVM tests pass `JavaOnlyMap` and `JavaOnlyArray`.

### Events and reloads

The codegen event emitters are protected on the generated spec, so the event reporter reaches them through a static reference to the live module. The reference is null whenever JS is absent: in a headless worker, or in the middle of a reload. Outcomes are journaled before they are emitted, so a dropped live event is not lost.

The emitter callback exists only while the C++ TurboModule does, so a null callback is expected before setup and after teardown. It is also null for the whole process on the old architecture. The emit catches that case and records a warning.

On a reload the module instance pointer changes before the new JS subscribes. A settled event therefore goes to the journal's listener, for which the delivery was counted, and not to the current instance.

The old module clears the instance pointer and the journal listener only when they still refer to it. `invalidate()` sets an invalidated flag first, and the journal drain reads that flag under the journal lock. A module torn down before its queued drain runs therefore does not become the listener and counts no delivery.

### Scheduling

A WorkManager run carries only the entry id; the worker reads everything else from the store. An extra run is therefore always harmless: it finds nothing to do and exits. The input-data key for the entry id is a string literal that must not change, because WorkManager persists it across app builds.

Each entry id is a unique work chain with `APPEND_OR_REPLACE`. A worker settles before `doWork` returns, so a same-id enqueue can arrive while the row is still RUNNING. `KEEP` would drop it and `REPLACE` would kill the running worker. `APPEND` runs it after, and `OR_REPLACE` starts a fresh chain after a cancelled or failed one.

Every run returns success, so the chain never fails its dependents. The one exception is a store failure before the run could settle, which returns retry. WorkManager knows two worker class names, one for simple and one for chunked entries, and both run the same code. A v9 row has no entry id and exits at once in silence.

Long waits use a second unique name with an initial delay, because a delayed row on the main chain would hold back every later run appended behind it. A wake that is no longer needed is cancelled, because it still holds a WorkManager slot until it is due. Two limits apply to that cancel. A WorkManager cancel reschedules all pending work even when the name has none, and the boot sweep cancels the wake of every queued entry, so the wake is cancelled only when an unfinished one exists. A stale wake is also cancelled only when no worker runs for the id, because a wake that is running is the entry's worker and finishes its own run.

No WorkManager constraints are used. Connectivity and Wi-Fi-only are checked inside the worker, because the constraint path was unreliable.

`resume()` schedules every queued entry, not only the ones it resumed. A run is idempotent, so an extra one is harmless and a missing one is repaired.

The boot snapshot reads all library runs with one query by tag, not one per entry, because the boot sweep runs on the queue's only thread.

### One worker per entry id

At most one worker executes per entry id in a process. The unique-work chain almost guarantees this, but not across a cancel: `cancelUniqueWork` marks the row cancelled at once while the old worker's coroutine still winds down, and the wake runs under a second unique name. A cancel followed by an enqueue can therefore start a new run while the old one still winds down.

A starting worker takes a per-id gate before its first store read, and a second worker waits. The gate is released only when the caller is the current holder, so a late release from an old worker cannot evict its successor. The gate is per process; a worker in a dead process holds nothing.

### The run

A run reads the entry from the store at start and again before every attempt, so fresh headers reach a running run. The body kind at run time picks the simple or chunked transfer, so a kind change under a queued run is safe.

The run logic has no Android types, and the worker class is only its shell. Everything a run needs from the platform (time, network, progress, notification, attempt events) sits behind one interface. JVM tests pass a fake with a scripted send and a manual clock, so every branch of the run logic is tested with no device. Two other pieces are pure for the same reason. The part-scheduling window has no Android or OkHttp types, so its two invariants (at most `WINDOW` parts in flight, never two requests for one part index) are tested on a plain JVM. The classification of responses as accepted or not has no Android or React types, and because it decides success or failure it is tested directly.

### Foreground mode

A suppressed notification means no foreground mode. A denied foreground start is not a failure. It is the usual case for a WorkManager relaunch on API 31+ with the app in the background, and the Android 15 dataSync time-limit denial surfaces as the same exception. The transfer needs no foreground mode; it only loses process-priority protection and runs under JobScheduler's time limit. Any other foreground failure is logged and the run goes on.

The denial check walks the cause chain, because `setForeground` can wrap the platform exception. It tests for `ServiceStartNotAllowedException` (API 31), which is the parent of both the foreground and the background service-start-not-allowed exceptions, so one check covers both.

The system stops a headless run whose foreground start was denied at its time limit, about 10 minutes. Starting again at once would send the body from byte 0 on every run. The stop therefore counts as one more transient failure: the next backoff step, then a wake.

From Android 14 the foreground info must carry the dataSync service type, otherwise the app crashes. From Android 12 a foreground-service notification appears after a delay of about 10 seconds unless its behavior is set to immediate, so it is set to immediate.

### The notification

JS sets the notification text one time with `configure()`. The text is written to SharedPreferences, so a worker that WorkManager relaunches, with no JS and possibly in a process where React never started, shows the same text. Each field falls back to a library default, so uploads work when `configure()` was never called.

All uploads share the configured notification id, so they share one notification and its progress bar shows the total. The progress notification uses a custom layout, because the default progress layout hides the percent text.

The notification channel is created only when it is absent, so a channel the host app registered, with its own name and importance, always wins. When `configure()` set no channel, a default low-importance channel is used and the host app needs no notification setup.

For a Wi-Fi-only upload the connectivity state is "no Wi-Fi" even when there is no internet at all, because asking the user to join Wi-Fi is the more direct message.

### HTTP transport

OkHttp is the HTTP client because it gives the most standard HTTP behavior, even though its API is callback-based and not coroutine-based. Simple uploads and chunked parts share one client and one transmission gate, so the cap on requests transmitting at one time counts every request of the library.

At most 4 requests transmit at one time across all uploads, chunked parts included. A semaphore enforces the cap, not OkHttp's connection limits, because those limits add a delay between requests. One of the 4 slots is reserved for high-priority requests, so a small request such as a JSON call never waits behind a backlog of file parts.

OkHttp's default connect, read and write timeouts are 10 seconds each. 10 seconds of silence is too short: a server that takes longer to answer still stores the request, the phone sends it again, and the server can store it twice. The library sets these values:

- Connect: 15 seconds per address. OkHttp tries the next address of a host only after this time, so a host with several dead addresses (for example a broken IPv6 path) holds a transfer slot for that many times the value. Nothing was sent yet, so a connect timeout cannot make a duplicate; that is why it is shorter than the read and write timeouts.
- Read: 60 seconds, including the wait for the server's answer after the last body byte. It matches the iOS default request timeout. A dead connection is found after this time and holds its transfer slot until then.
- Write: 60 seconds.
- Call: 24 hours for the whole call: DNS, connect, the body, the server's work and the response, including retries OkHttp makes on its own. It is not a silence limit. It lets a large body finish on a slow network and still ends a call that never finishes. When it expires, the attempt fails and the retry rules apply.

### Request and response bodies

Every request body has a null media type, so OkHttp does not add a Content-Type of its own. The header on the request, the caller's or the one staging set, is sent unchanged. OkHttp requires a body for POST, PUT and PATCH and forbids one for GET, so the body is chosen by method, and a POST, PUT or PATCH with no body sends a zero-length one.

A chunked part streams its byte range from disk with no temporary chunk file. The file is opened fresh on every `writeTo`, because OkHttp can replay a body on a connection-level retry and a one-shot stream would then send truncated data.

The response body reaches the classifier unchanged, and an empty body stays empty. Substituting the HTTP reason phrase would make accept rules with `bodyIncludes` match text the server never sent. Response bodies are capped in UTF-8 bytes and a cut never splits a character. The cap applies while the body streams in, so a very large error page is never held in memory whole.

## Consequences

Workers must keep returning success. A FAILED row would make WorkManager drop every run appended behind it. The entry-id key in the input data and the two worker class names are persisted by WorkManager and cannot be renamed.

Because a run carries only an id, the store is the single source of truth and every run must stay idempotent. Code may schedule too often; it must never rely on a run not happening.

Without foreground mode a headless run is cut at about 10 minutes and a large simple body restarts from byte 0 after a backoff. The library accepts this in place of failing the upload.

The timeouts trade slot time for fewer duplicates: a dead connection holds one of 4 slots for up to 60 seconds, and a host with dead addresses for 15 seconds each.

The run logic, the part window and the response classifier must stay free of Android, OkHttp and React types, or the JVM tests stop covering them.

These files depend on the decisions above. All `.kt` files are in the library's Android source package under `android/src/main/java/`.

- `android/build.gradle`
- `Scheduler.kt`, `EntryWorker.kt`, `EntryRun.kt`, `WorkerGate.kt`, `QueueController.kt`, `TransferHost.kt`
- `UploadNotification.kt`, `NotificationConfig.kt`
- `UploadTransport.kt`, `UploadUtils.kt`, `UploadWorker.kt`, `BodyCap.kt`, `UploadOutcome.kt`, `ChunkedEngine.kt`
- `UploaderModule.kt`, `UploaderReactPackage.kt`, `EventJournal.kt`, `EventReporter.kt`, `JsonBridge.kt`
