# The library stages every body in the entry directory and never sends one part twice at the same time

## Context

After `enqueue` resolves, the caller may delete its source file, so the library must own the bytes by then. On iOS a background URLSession uploads only from a file, which forces every body, and every part of a chunked body, to be a file on disk.

A chunked file can be large. A copy doubles the disk use and takes time, and the process can die at any point between taking the bytes and saving the entry.

Concurrent PUTs of one part number are unsafe on the server. The server publishes a chunked upload only when every part was accepted, and it holds an accepted part's bytes from the moment it answers.

## Decision

### The chunk plan (JS)

`chunkPlan` splits a size into contiguous, end-exclusive ranges that cover `[0, size)`. It walks the size greedily and emits max-sized chunks. A final remainder smaller than min is absorbed into the previous chunk, so the last chunk can hold up to `max + min - 1` bytes. A file smaller than min is a single chunk, because the server's minimum applies to the parts of a multi-part upload and not to the whole file.

The function is pure and deterministic on purpose. The consumer calls it once and derives both the create request's part count and the parts array from the same result, so the two can never disagree.

### Staging before the entry save

The request body is written into the entry directory before the entry is saved. Staging runs every check that can reject before it touches the caller's file or writes anything. For a chunked body the parts are checked against the file size before the file is moved, so a rejected plan leaves the caller's file where it was.

Each body kind is staged in its own way. A file is copied and a chunked file is moved. JSON gets `application/json` only when the caller's headers set no Content-Type. A form gets a multipart Content-Type that replaces the caller's, because the library generates the boundary. Quoted names in Content-Disposition follow the WHATWG form encoding: a double quote, CR and LF are percent-encoded, not backslash-escaped.

On iOS every body kind is a file in the entry directory, and a request with no body gets a 0-byte file. iOS writes with tmp, fsync and rename.

On Android each staged file is named per generation, so a replace writes next to the old body and the old one is deleted only after the new entry is saved. A generation-1 chunked blob keeps the v9 name `blob`, so v9 blobs are found in place. The staged body's file name is stored relative to the entry directory, so a moved app data directory does not break the entry.

### A chunked file is moved, not copied

The chunked source file is moved into the entry directory, as v9 did. On the same volume the move is an O(1) rename. Across volumes iOS `FileManager` falls back to a copy. On Android `File.renameTo` cannot cross file systems; when it fails, `Files.move` is used because it falls back to copy and delete.

A crash between the move and the first entry save leaves the bytes at the blob path with no entry. On iOS that is a blob in a directory with no `entry.json`. An enqueue with the same id, whose source is now gone, adopts that blob.

On iOS, when the entry save fails after staging, the staged body is deleted only if it is a copy. A chunked body is the caller's file moved in, or a blob the store already owned, so it is the only copy of the bytes. It stays, and a retry with the same id adopts it, as after a crash.

### Which bytes a chunked enqueue uses

A chunked enqueue can find more than one candidate for its bytes. An existing blob in the entry directory is one of three things: bytes that a crash left between the move and the entry save, a blob from the v9 format, or the blob of the entry that a same-id enqueue replaces.

Android picks its input in this order:

1. The blob the entry already owns, when the parts are the same.
2. The caller's file when present, because a new file wins over an old blob.
3. This generation's blob, left by a crash after the move.
4. The owned blob, when the caller's file was moved away at an earlier enqueue.

On a replace with different parts, a present caller file wins and the entry's old blob is the fallback. This covers a caller that already deleted the source file, for example when it recreates the upload after a part URL returned 404 and the bytes had already been moved in. A legacy row has no body path, so its fallback is the v9 blob. On iOS that blob may still be on disk because its manifest could not be read at import.

### Sending parts on Android

Each part index gets exactly one coroutine. That is what guarantees no two requests for one part are in flight. At most 3 parts of one upload are in flight at one time; this is a library constant, not an option.

A chunked entry completes only when every part executor returns, and an executor returns only when its part was accepted. That is the condition under which the server publishes the upload.

An executor that throws cancels the other parts. A terminal part failure is a plain exception, not a `CancellationException`, because only a plain exception fails the coroutine scope and stops the sibling parts. The same holds when an entry is paused, cancelled, replaced or forgotten under a running worker. The worker stops without a transition, because the module owns what happened, and the signal is a plain exception so that the sibling parts stop too.

A part range past the end of the file can never be sent, so it fails the entry. `File.length()` returns 0 for a missing file; that case is left to the attempt, which classifies it as a missing file.

Accepted part indexes are also kept in memory for the run. The flag write is best effort, and a lost write must not send the part again in the same run.

### Sending parts on iOS

The chunked coordinator keeps one task enqueued with the system daemon for every pending part, and after a relaunch it rebuilds its state from the tasks the daemon still holds. Every pending part that has no task gets one at once, so the tasks are created right after the caller's `mutate()`, usually in the foreground. iOS starts a task that was created in the background at its own discretion.

Every call runs on the queue coordinator's serial queue, which enforces the binding invariant: never two tasks for one part index. Only `enqueueParts` creates part tasks. The scheduling rules (which parts get a task, and how a task encodes its owner) live in a pure type with no session state, so the invariant can be examined in one place. That function never returns an index that is in flight. A part that waits out a backoff counts as in flight, because its delayed task holds the slot.

`refill` runs at start, after every part completion, at the end of every reconcile and from each slice block. Each call reads the entry again and computes pending parts minus parts in flight again. A part therefore never gets a second task, and a cancel, pause, replace or settle between two slices stops the build.

Part tasks are built in slices limited by a byte budget of about 32 MiB, with at least one part per slice. Each slice is one block on the coordinator queue, so another call (the next enqueue, a delegate callback) waits for at most one slice per building entry and not for a whole plan.

Each enqueued part has a temp file with exactly its byte range. The file name carries the incarnation and the range, so a stale file from another plan is never adopted because its size happens to match. The copy of a part's bytes uses one autorelease pool per 1 MiB read, so each read buffer is freed before the next. The copy block runs inside `queue.sync` on the caller's thread, so an autorelease frequency set on the queue would not cover it.

Part tasks are created write-ahead, in this order:

1. Every part file of the slice is built.
2. One save of the entry records every new attempt ordinal. The save publishes to the in-memory index only when it landed; a failed save leaves the index at what the disk holds, and no task is created.
3. The tasks are created suspended. `Transport.upload` creates a task and sets its description and begin date but does not resume it.
4. The task map entries of the batch go to disk in one write.
5. The tasks resume.

A task is resumed only after its task map entry is written, so a completion can always find its metadata, and a batch of tasks needs one task map write.

A part that cannot be built stops the batch. A terminal failure settles the entry with no task made. A transient failure keeps the tasks of the parts before it and refills after a backoff. When the session cannot open a part file, `Transport.upload` throws and no task exists, and the rule is the same: a short blob is terminal, anything else is tried again later. Tasks made before the failure keep running. The attempt ordinals already saved for the parts that got no task are not reused.

An accepted part response is recorded first, whatever the state of the entry, because the server holds those bytes now. Losing the flag would re-send a part that the server already has.

The entry on disk is the durable truth for parts, accepted flags and incarnation, and every terminal goes through `QueueCoordinator.settle`.

## Consequences

The caller loses its chunked source file at enqueue. A caller that needs the file afterwards must keep its own copy.

A chunked blob with no entry can stay on disk after a crash or a failed save until an enqueue with the same id adopts it or cleanup removes it. Code that cleans the store must not treat such a blob as garbage while an enqueue for that id can still be in progress.

On iOS each pending part costs a temp file with a copy of its range, so a chunked upload needs extra disk space, up to the size of its pending parts. Android streams ranges from the blob and has no such cost, but it limits itself to 3 parts in flight.

The one-request-per-part rule must hold on both platforms. Any new code path that creates a part request must go through the Android part window or the iOS `enqueueParts`.

Attempt ordinals can have gaps on iOS, because ordinals saved for parts that got no task are not reused.

These files depend on the decisions above. The `.kt` files are in the library's Android source package under `android/src/main/java/`.

- `src/chunkPlan.ts`
- `BodyStaging.kt`, `ChunkedEngine.kt`, `ChunkedUploadWorker.kt`, `QueueController.kt`, `QueueEntry.kt`, `WorkerOps.kt`
- `ios/BodyStaging.swift`, `ios/ChunkedCoordinator.swift`, `ios/ChunkedEngine.swift`, `ios/QueueCoordinator.swift`, `ios/QueueCoordinator+Enqueue.swift`, `ios/QueueEntry.swift`, `ios/QueueStore.swift`, `ios/Transport.swift`
