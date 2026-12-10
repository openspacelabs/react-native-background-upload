# A 401 or 403 parks an entry until new headers arrive, and a header generation decides which headers are new

## Context

A 401 or 403 means the server refused the credentials the request carried. A retry with the same headers gets the same answer, so the entry must wait for the app to supply new ones. This wait is the state `awaiting-auth`, also called parked.

`updateHeaders()` can race with an attempt in flight. If the attempt was sent with the old headers and its 401 arrives after the patch, parking would be wrong: the entry already holds newer headers and would wait for a call that already happened. The library needs a way to tell whether the headers an attempt sent are still the newest.

Settings are saved best-effort, so the settings file can miss its last write. Pause and resume also change the same entries, and their effects must combine with parking without losing either state.

## Decision

### The header generation

Each `updateHeaders()` call bumps a header generation. Each entry stores the generation of the headers it holds, and each attempt knows the generation it was sent under.

On a 401 or 403, the attempt's generation is compared with the entry's current one. If the attempt was issued under an older generation, the entry is not parked. `updateHeaders()` already merged the new headers into the entry, so the request is issued again at once. If the generations match, the entry parks.

The generation must only go up. Suppose it went back after a relaunch. A request sent under generation N that gets a 401 would then see new headers as old, and the entry would park instead of retrying.

### Android: the entry's generation and the store lock

Whether newer headers exist is decided by the entry's own header generation, which belongs to the headers the attempt sent. The settings value is not used for this, because `updateHeaders()` bumps it before it patches the entries.

`updateHeaders()` changes each entry's header generation under the store lock, together with its headers. On a 401 or 403 the worker's park check runs inside the same lock. Either the patch came first and the worker sends the attempt again at once, or the entry parks first and `updateHeaders()` requeues it.

The new generation is set above the settings value and above every entry's value. After a failed settings write and a relaunch, the settings file can hold an older generation than the entries, and a 401 under the newest one must still see newer headers.

### iOS: the generation is raised at launch

After a settings save that never landed, `settings.json` can hold an older header generation than an entry or a task tag. A task tag can be higher than every saved entry too: a delayed task is re-tagged with the current generation when it begins, without a save of its entry.

At launch the generation is raised to the maximum of the settings value, every entry's value and every task tag in the task map. Otherwise the next `updateHeaders()` could reuse a generation.

### What updateHeaders() patches

`updateHeaders()` merges the patch into every entry not yet forgotten and requeues the parked ones. It replaces same-named headers in any letter case.

It also replaces a header of the same name in each part's own headers. Part headers win over entry headers when a request is built, so a stale per-part Authorization would shadow the fresh one.

On Android a failed entry save throws `E_STORAGE` after the other entries are patched. That entry keeps its old headers, and a later call patches it.

### The parked state

An entry in `awaiting-auth` has no task and emits one state event. Only `updateHeaders()`, a same-id `mutate()` or `cancel()` ends that state.

A same-id enqueue on a parked entry carries fresh headers, so the entry leaves the parked state. Its generation stays the same, so the attempt count continues.

On iOS, a chunked entry parks as a whole when a part gets an auth failure with current headers, because the other parts would get the same answer. When the part's task was built with older headers, only that part is sent again with the current ones.

### Pause and resume

`pause()` with no keys turns on the whole-queue gate; with keys it adds them to the paused set. Each live entry that is now paused moves to `paused` and its work stops, with no outcome. `resume()` undoes the pause of the same scope. An entry comes back only when no scope still pauses it, so with the gate on, resuming its key leaves it paused.

A paused entry that was parked returns to `awaiting-auth` on resume, not to `queued`. On Android, `pause()` keeps the header generation the entry parked under and clears the next attempt time, because `resume()` retries at once. `resume()` returns the entry to `awaiting-auth` only when no `updateHeaders()` came in between. It compares the parked generation with the entry's own header generation, which `updateHeaders()` saves together with the new headers. The settings value can be older after a settings write that never landed.

On Android a worker may settle only an entry of its own generation that is still live. Under pause only an accepted response settles, because the server already took the request. A failure waits for resume, which runs the entry again.

A failed settings write in `pause()` or `resume()` does not throw. On Android a failed entry save throws `E_STORAGE`, but only after every other entry is moved and, for `resume()`, every queued entry is scheduled. An entry that failed to save in `pause()` keeps its old row, and its worker sees the pause before its next attempt. An entry that failed to save in `resume()` stays paused.

## Consequences

A parked entry waits with no time limit. The app must call `updateHeaders()` when it has new credentials.

`updateHeaders()` patches every entry not yet forgotten, whatever its key.

On Android the park check and the header patch must stay inside the same store lock, in `android/src/main/java/ai/openspace/backgroundupload/WorkerOps.kt` and `android/src/main/java/ai/openspace/backgroundupload/QueueController.kt`. The comparison must use the entry's generation and never the settings value. The transitions live in `android/src/main/java/ai/openspace/backgroundupload/EntryTransitions.kt`, and the header merge in `android/src/main/java/ai/openspace/backgroundupload/QueueEntry.kt`.

On iOS every place that stores a header generation must take part in the launch maximum in `ios/QueueCoordinator.swift`. Today these are the settings, the entries and the task map. The park decision lives in `ios/QueueCoordinator+Simple.swift` and `ios/ChunkedCoordinator.swift`, and the same-id path in `ios/QueueCoordinator+Enqueue.swift`.

A patch must reach part headers as long as part headers win over entry headers.
