# v9 uploads become read-only legacy rows, and boot cleanup deletes only safe copies

## Context

Version 9 kept its own journal directory, its own WorkManager rows on Android and its own task metadata on iOS. A chunked upload in v9 had a `manifest.json` that recorded which parts the server accepted, next to the file that v9 moved into the upload directory. That moved file can be the only copy of the user's data.

After an update, the app must learn about the uploads v9 left behind, and a chunked upload in progress must be able to continue without sending accepted parts again.

A process death can also leave directories with staged body copies and no entry. These waste storage, but a wrong delete loses data that cannot be recovered.

## Decision

### One import at the first launch

At the first launch of the current format, each v9 journal entry becomes a read-only settled row with key `"legacy"` and id equal to the v9 upload id. Nothing is delivered for it. The app reads the rows, marks those transfers terminal and cancels them. A legacy row reports 0/0 bytes on both platforms.

A marker makes the import run once. On Android a failed row save leaves the marker unwritten, so the next launch tries again. On iOS the marker is written last, so a crash in the middle of the import runs it again.

On Android, settled records of the current format live in a new directory. The v9 journal directory is left alone and read one time by the import.

On iOS the import runs from the initializer, on disk only and before any session exists, and nothing is emitted. v9 task metadata is dropped, and reconcile cancels the v9 tasks.

### Order at Android module init

The v9 import runs first, then the v9 work cancel, then the boot sweep. `getRequests()` waits for the import only, so the first call after an upgrade already shows the legacy rows. The cancel opens the WorkManager database, so it runs after that wait.

Cancelling the v9 WorkManager rows after the import is safe. A v9 row exits at once under the new code, so nothing writes a v9 journal file after the import. v9 work rows carry one tag and the current queue's rows carry a different one, so cancelling all v9 work by tag does not touch current work.

### v9 chunked manifests wait for a same-id enqueue

v9 chunked manifests stay in place. A same-id enqueue with the same parts adopts the manifest: the upload resumes with its accepted parts, and the v9 blob becomes the body. The source path in the call is ignored, as it was in v9.

A manifest with no journal entry makes no row and stays dormant until a same-id enqueue adopts it. A row would be wrong here, because the app would cancel a legacy row and its re-send needs the bytes. When an id has both a legacy row and a manifest, the blob stays in the directory until `cancel(id)` or a same-id enqueue.

On Android a v9 manifest is read only when no entry of the current queue owns the id, or the owner is a legacy row. An imported legacy row can sit next to a manifest; the manifest holds the upload's progress, so a same-id enqueue adopts it exactly as it does when there is no row. An entry of the current queue deletes the manifest when it adopts it.

On iOS a chunked enqueue for an id with a legacy row and a v9 manifest runs the create path instead of the same-id path. It adopts the manifest, or keeps the blob when the parts differ, and writes `entry.json` over the legacy row.

### Reading the v9 manifest format

On Android the `Part` field names match the v9 manifest, so a v9 `manifest.json` reads into the class unchanged. The legacy manifest class declares only the fields the current queue reads, under their v9 names, and Gson skips the rest of the file.

On iOS a separate type exists only to read v9 manifests; the current format never writes it. Adoption takes the accepted flags, the incarnation and the blob. Other v9 keys, `expiresAt` among them, are ignored. v9 stored the moved chunked file at the fixed name `blob` in the upload directory. The current format names blobs `blob-<uuid>`, which is how the two are told apart.

### Android boot sweep

The boot sweep runs at module init after the legacy import and repairs what a process death can leave. In order, it:

1. applies a journal record to a live entry of the same generation;
2. queues a running entry that has no worker;
3. makes rows agree with the paused settings;
4. acks stray records of a settled entry;
5. forgets a completed or cancelled entry whose record is gone;
6. schedules every queued entry.

It skips an entry whose worker runs in this process. Afterwards it deletes old orphan directories and writes the boot snapshot. The cleanup runs after scheduling so it never delays queued work.

### Android orphan cleanup

The cleanup may delete only copies whose source the caller still has (JSON and multipart bodies, copied files) and their tmp files. It never deletes a chunked blob: that file was moved in, so it can be the only copy, and a same-id enqueue adopts it. It never deletes the tmp file of an entry file: after a crash it can be the only trace of an entry whose enqueue already resolved.

An orphan directory is deleted only when all of these hold, checked under the store lock just before the delete:

- it has no entry file;
- every item in it is a regular file with a copied-body name;
- its newest file and the directory itself are older than 24 hours.

A v9 manifest, a chunked blob, an entry tmp file, an unknown file, a symbolic link or a subdirectory keeps the whole directory. The 24-hour guard protects a staging path that the file-name rules do not know. `File.lastModified()` returns 0 when the time cannot be read; the age is then unknown and the directory is kept. The cleanup never throws.

The cleanup cannot delete the directory of an enqueue in progress. The sweep and every enqueue run on the same single-thread executor, and the cleanup checks for the entry file under the store lock. Any other caller must run it where no enqueue can be staging.

## Consequences

Legacy rows stay in `getRequests()` until the app cancels them. The app must handle key `"legacy"`.

A dormant v9 manifest and its blob stay on disk with no time limit if the app never enqueues the same id again. The boot diagnostic record reports them as `v9Leftovers`.

Renaming a field of `Part` in `android/src/main/java/ai/openspace/backgroundupload/ChunkedParts.kt`, or of the legacy manifest class in `android/src/main/java/ai/openspace/backgroundupload/QueueStore.kt`, breaks adoption of v9 uploads. The same holds for `ios/ChunkedManifestV9.swift`.

The Android init order lives in `android/src/main/java/ai/openspace/backgroundupload/UploaderModule.kt` and must stay: import, cancel, sweep. The tag separation lives in `android/src/main/java/ai/openspace/backgroundupload/Scheduler.kt`, and the import in `android/src/main/java/ai/openspace/backgroundupload/LegacyImport.kt` and `ios/LegacyImport.swift`.

Every new staged file kind on Android needs a decision in the file-name rules of `android/src/main/java/ai/openspace/backgroundupload/QueueStore.kt`. A name the rules do not know keeps its directory forever, which is the safe side. Enqueue and the sweep in `android/src/main/java/ai/openspace/backgroundupload/QueueController.kt` must stay on one single-thread executor.

On iOS the adoption paths live in `ios/QueueCoordinator+Enqueue.swift` and the import call in `ios/QueueCoordinator+Reconcile.swift`.
