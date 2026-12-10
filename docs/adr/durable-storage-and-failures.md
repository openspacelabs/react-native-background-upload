# Keep the queue as atomically written files, one directory per entry, and keep working when a write fails

## Context

The queue must survive a crash, a power loss and a process that the system starts without JS. An Android worker can run in a process where React never started. On iOS a background relaunch reads the queue before any JS runs.

Disk writes fail in ordinary use: the disk is full, a directory is briefly unwritable, or iOS protects data before the first unlock. A failed write must not lose a request that the library accepted, and it must not send a request twice.

Entry ids come from the caller and can hold path separators. The store directory also holds files from version 9 of the library, which the upgrade must keep.

On Android, Gson reads the persisted models. Gson does not run constructors and does not enforce Kotlin non-null types, so a corrupt file, or a file from a build with different fields, can put null in a non-null field. Gson also reads by field name and generic signature, so a host app's R8 pass that renames fields or strips signatures corrupts persisted state silently. A debug build does not show that failure.

## Decision

### Atomic writes

Every durable file is written to a tmp sibling, fsynced, then renamed over the target. A reader never sees a half-written file. After a crash there is the old file or the new one, plus at most a stray `.tmp` that the next write replaces.

A rename survives a power loss only after its directory is synced, so both platforms sync the parent directory after every rename. A failed directory sync never fails the write. On Android some file systems refuse the sync, so the failure is ignored; the rename is still atomic. On iOS the failure is logged: the rename already happened, so the write counts, and failing the caller would report a write that in fact exists. On iOS the sync runs last, in a `defer`. After a successful rename it makes the new name durable. After a failure it makes the delete of the tmp file durable.

iOS uses plain `fsync` for directory syncs, as Android does. On Apple platforms `fsync` does not make the drive empty its cache; only `F_FULLFSYNC` does. The library accepts that gap for the lower cost.

Both platforms pick file APIs that are atomic and that say why they failed:

- Android creates directories and renames with `java.nio`, because `File.mkdirs` and `File.renameTo` return only a Boolean, while a nio failure says why (for example "Permission denied"). `android.system.Os` would also give the errno, but it is a stub in JVM unit tests. `Files.move` with `ATOMIC_MOVE` maps to `rename(2)`, which is atomic and replaces an existing target.
- iOS creates files with POSIX `open` and not `FileManager.createFile`, because `createFile` returns only a Bool and `open` gives the errno for the storage error message. It renames with POSIX `rename` and not `FileManager.moveItem`, because `rename` is atomic and replaces an existing destination.

### Store layout

The queue is one directory per entry id. The root keeps its v9 name, so v9 blobs and manifests are found in place without a move. On iOS the root is `Application Support/RNFileUploaderChunked/`.

The directory name is the URL-safe Base64 of the id and never the id itself. On Android the id is read back from the entry file. The empty id encodes to the store root itself, so it is refused and deletes nothing. Base64url text never starts with a dot, so the hidden prefix `.forget-` that iOS uses for set-aside directories cannot collide with an id directory.

On Android an entry directory holds the entry file and at most one staged body. On iOS it holds `entry.json`, the staged body (`body-<uuid>`, `blob-<uuid>` or the v9 name `blob`), and a part file `part-<i>.<incarnation>.<start>-<end>` while a part is in flight. `settings.json` and the `v10-imported` marker sit next to the directories. A v9 directory holds its `manifest.json` and blob until a same-id enqueue adopts it or cancel deletes it.

iOS matches part files by the prefix `part-<i>.` with the dot included. `part-1.` is not a prefix of `part-12.`, so the files of one index never match another.

A body is staged before the entry file is saved, so an entry file on disk means its body is durable. A corrupt or half-written file reads as absent.

The Android store is reachable from a bare `Context`, because a worker can run in a process where React never started. The iOS store is synchronous on a private serial queue.

### Saving and forgetting an entry

An entry that did not persist must fail the enqueue, so the save throws.

On iOS the save syncs the entry directory after the rename, so a power loss cannot undo it. The first save also syncs the root, which holds the name of the new directory. An undone later save would bring back an older entry. An undone first save leaves only a complete `entry.json.tmp` and no `entry.json`. The enqueue may already have resolved to the caller, so that tmp can be the only copy of an accepted request. Boot therefore promotes a lone, complete `entry.json.tmp` to `entry.json`. A failed sync is logged and the save still counts.

Forgetting an entry on Android deletes the entry file first, then the directory. A partial delete then never leaves a row that points at missing bytes.

`cancel()` of an id with no row deletes the id directory only when it holds no entry file. Such a directory holds v9 files that no row owns, or a body that a failed enqueue left, which can be the only copy of a moved chunked file. A directory with an entry file, readable or not, is kept.

### Orphan directories and boot cleanup

On iOS the boot snapshot counts directories that no current entry owns: no `entry.json` and not empty. A directory with `manifest.json` or a file named exactly `blob` is a v9 upload. Its id, decoded from the directory name, is listed, sorted and capped. A name that decodes to no id gives a warning but still counts. Any other such directory is an orphan. Each legacy row counts once, and its v9 manifest and blob count as legacy bytes; a legacy directory has an `entry.json`, so it is never also an unowned upload. Hidden set-aside directories are skipped. The count lists directories and reads sizes only, opens no file and changes nothing. It does not run on the store queue, so store calls do not wait, and a directory that changes during the count can be counted either way. An error becomes a warning and the count goes on.

The iOS boot cleanup deletes an orphan directory only when all of these hold, checked on the store queue just before the delete:

- It has no `entry.json`.
- Every item in it is a regular file with a copied-body name: `body-<uuid>` (a bodiless, data, form or copied file body) or `body-<uuid>.tmp`.
- Its newest file and the directory itself changed more than 24 hours ago. A time at or before the epoch counts as unknown and keeps the directory.

The cleanup may delete only copies whose source the caller still has, and the tmp files of their atomic writes. Any other item keeps the whole directory:

- A chunked blob (`blob`, `blob-<uuid>`) or a v9 manifest. The blob was moved in, so it can be the only copy, and a same-id enqueue adopts it.
- A part file, because with the entry gone its use is not known.
- `entry.json.tmp`. Boot promotion runs before the cleanup, so a tmp still there did not read as this directory's entry, or its rename failed. It can be the only trace of a request.
- An unknown file, a subdirectory or a symbolic link. URL resource values do not follow a link, so a link does not report as a regular file.

The age rule guards against a staging path that the file-name rules do not know about. The directory itself is removed with `rmdir`, which deletes only an empty directory, so a file that appeared after the listing keeps it. The caller runs the cleanup on the coordinator queue, where no enqueue can be staging. A failed delete becomes a warning and the other directories go on.

Android follows the same rule for `entry.json.tmp`: its orphan cleanup never deletes a directory that holds `entry.json.tmp` and no `entry.json`, whatever its age.

### Concurrency on Android

Every transition that JS causes runs on one single-thread executor, so these calls never overlap each other. Workers change entries at the same time, so every change is made inside the store lock.

Entry state changes are pure functions. The module side and the worker side both apply them inside the store's atomic read-modify-write. The store's `compute` holds the lock across load, transform and save, so nothing can write between them and be erased. A result that is the same object writes nothing. A null result also writes nothing: forgetting an entry is always an explicit remove.

Every transition a worker makes is guarded by the run's generation, so a cancel, pause or replace that landed first always wins.

The order of a change is: journal (when there is an outcome), store, work schedule, then events. Events go out after the store lock is released. The lock order is always store first, then journal. Callers of the journal append hold the store lock. The journal's prune callback runs under the journal lock, only when the journal is over its cap.

### Staging a body outside the lock on Android

A large copy under the store lock would block every worker transition. A copied body (JSON, multipart, file) is therefore staged before the lock is taken, but only when no worker can change the decision meanwhile: a new id, or a replace of an entry that is not queued and not running. A worker can pick up a queued entry at any time, and a running entry belongs to its worker, so for those states the staging happens under the lock.

Under the lock the decision is made again. A pre-staged body that no longer fits is deleted, and the body is staged again under the lock. A chunked body always stages under the lock: it is a fast move, and a worker may be reading the blob.

### The in-memory index on Android

`getRequests()` is synchronous, so it reads an in-memory index and never the disk. The store updates the index after every save and remove. Progress ticks change `bytesSent` in the index only, not on disk. The stored `bytesSent` therefore lags, and when a running entry is saved for an attempt, the index keeps the larger value so the row does not move backwards.

### When a write fails

A failed write is handled by what it protects.

An enqueue fails when its entry does not persist. A user cancel on iOS requires its journal write: if that fails, the error is thrown and nothing changes. No task stops, no row moves, nothing is emitted and nothing is kept in memory, so the module can reject and JS can call again.

A settings change applies in memory first and then writes the file. `setWifiOnly`, pause, resume, the retry defaults and `updateHeaders` never throw for a failed settings write. The process uses the new value, a warning is recorded, and the file stays behind until a later write lands. A new process with no JS reads the last value that reached the file. Android retries the write each time the app comes to the foreground and when it leaves, off the UI thread. iOS retries on a later settings call, on app activation, and when the app resigns active. Leaving is the last chance before a relaunch without JS reads the file. On Android a change that changes nothing writes nothing unless the file is behind, so a call made at every app start does not write on a full disk.

On iOS `commit` saves to the store, then updates the index, then emits the state event. When the save fails it is logged and the index still moves: the in-memory state is what runs, and the next save of the entry writes it.

On Android a bulk change applies to every non-legacy entry under the store lock. An entry whose save fails keeps its old row and the loop goes on, so one full-disk failure does not leave the other entries unchanged.

An Android worker that can go on from memory uses a best-effort update, which returns null when the entry is gone or the write failed and never throws. Two writes use it. The next-attempt time of a short in-worker backoff is one: a lost write only hides the time from the row. A part's accepted flag is the other, as in v9: a lost flag only sends that part again later.

The Android attempt step classifies every network `IOException` itself. An `IOException` that reaches the run loop is therefore a store write failure, such as a full disk or a briefly unwritable directory. It is transient: the entry goes back to queued with no outcome, and the worker returns retry.

### Reading persisted models with Gson on Android

Every model is validated after the read, because Gson can leave null in a non-null field:

- The store rejects an entry that lacks what the engine relies on and normalizes fields that have a safe default.
- Journal records are checked for every field JS relies on. Diagnostic records are filtered after the read.
- Settings are validated and defaulted, because fields absent from the file read as null or 0.
- Each notification config field falls back to its default alone. A bad blob must give default text and never crash a worker.
- The class that reads a v9 journal entry declares every field nullable.

A field added to a persisted model reads as null, or false for a Boolean, from an entry saved before the field existed. The default must therefore be the old behavior. The retry override's transient list is nullable, and null follows the configured defaults. The high-priority flag reads false.

A simple entry counts transient-rule hits on the entry, by rule identity; a chunked entry counts on each part. A pre-release build wrote a positional list under the name `transientHits`. Gson skips that unknown name, so such an entry reads as no hits.

The library ships consumer ProGuard rules that keep the persisted models. Accept rules and transient rules are part of them: Gson persists an accept rule inside the descriptor and a transient rule inside the retry settings. An accept rule treats a non-2xx response as success, and a response-body substring can narrow it. A transient rule retries a 4xx, and its `maxRetries` caps the retries the rule causes for one entry: with 3, three matching responses are retried and the fourth settles.

## Consequences

Every durable write costs an fsync of the file and one of its directory. Without `F_FULLFSYNC`, a power loss on iOS can still lose a write that the drive held in its cache.

Settings and entry state in memory can run ahead of the disk after a failed write. A process that starts in that window, without JS, uses the older value.

Leftover directories with a chunked blob, a part file or `entry.json.tmp` are never cleaned automatically, so they can stay on disk. `cancel()` of the id deletes such a directory when it holds no entry file.

These rules must stay true:

- A body is staged before its entry file is saved.
- On iOS, boot promotion of `entry.json.tmp` runs before the orphan cleanup.
- A new body file name that the cleanup may delete must be a copy whose source the caller still has.
- A new field in a persisted Android model defaults to the old behavior when absent, and a new persisted class is added to the consumer ProGuard rules.
- On Android the lock order stays store first, then journal.

Files that depend on this decision:

- Android build: `android/build.gradle`
- Android, under `android/src/main/java/ai/openspace/backgroundupload/`: `AtomicFiles.kt`, `QueueStore.kt`, `QueueController.kt`, `QueueSettings.kt`, `QueueEntry.kt`, `EnqueueRules.kt`, `EntryRun.kt`, `EntryTransitions.kt`, `EventJournal.kt`, `DiagnosticLog.kt`, `LegacyImport.kt`, `NotificationConfig.kt`, `RequestIndex.kt`, `UploadOutcome.kt`, `UploaderModule.kt`, `WorkerOps.kt`
- Android tests, under `android/src/test/java/ai/openspace/backgroundupload/`: `EntryTransitionsTest.kt`, `QueueControllerTest.kt`
- iOS: `ios/FileIO.swift`, `ios/QueueStore.swift`, `ios/QueueCoordinator.swift`, `ios/QueueCoordinator+Outcomes.swift`, `ios/Tests/EntrySaveDurabilityTests.swift`, `ios/Tests/OrphanCleanupTests.swift`
