# The JS layer validates every call, and native persists before it answers

## Context

The library has three layers: a TypeScript layer, a Kotlin module and a Swift module. The native modules must behave the same way for every method, because the JS layer cannot tell them apart.

React Native codegen limits the bridge. It cannot model index signatures, `Partial<>` or unions, and it has no optional arguments. React Native on iOS also drops object keys whose value is null when it bridges a dictionary, so `{ status: null }` arrives as `{}`. On Android every JS number arrives in Kotlin as a Double.

Three failures shape the contract. A field that one layer drops in silence can widen a call, for example a pause of one key that becomes a pause of the whole queue. A request that native stores but cannot run fails later, with no caller to tell. An error message that prints a header value or a URL can leak a credential.

## Decision

### Payload types and JSON text

Bridge payloads are typed `UnsafeObject`, because codegen cannot express their real types.

`vars` and the `data` body cross the bridge as JSON strings (`varsJson` and `descriptor.dataJson`), and native parses them. This protects null-valued keys on iOS. A `dataJson` of `"null"` is a real JSON null body, and an absent `dataJson` means no body. For the other optional fields, iOS counts `NSNull` as absent.

Native keeps the text as it came, because it is the body that goes out. Android parses it back only to hand objects to JS. An older JS layer sends the body as an object under `data`. Both platforms reject that descriptor: Android because ignoring the field would send the request with no body, iOS because the bridge would already have dropped the null-valued keys.

On Android a Double with no fraction is written as an integer. A header value `5` is therefore `"5"`, as `JSON.stringify` writes it, and not `"5.0"`.

On iOS `JSONSerialization` raises an Objective-C exception, which Swift cannot catch, on an object that is not valid JSON (a NaN, a non-string key). The encoder checks `isValidJSONObject` first and returns nil. The encoding is canonical: sorted keys, fragments allowed. The same value with keys in another order gives the same text.

### configure()

`configure()` takes the queue-wide settings: the retry defaults and the Android notification settings. Each call replaces the full configuration. Android persists the notification settings so that a headless WorkManager relaunch with no JS can read them. iOS reads only `retry`.

JS no longer sends `lifetimeMs`, and native ignores it when an older JS layer sends it.

In JS, `configure()` runs every check before it changes any setting, so a rejected call leaves the previous configuration whole. It raises the `lifetimeMs` deprecation warning after it stores the new `onWarning` sink, so the warning goes to the sink given in the same call.

### enqueue()

`enqueue()` persists `{ id, key, varsJson, descriptor }` and schedules it. `descriptor.wifiOnly`, when present, is persisted with the entry. An entry enqueued while its scope is paused starts in state `paused`.

The promise resolves only after the row and every staged body copy are durably on disk (a tmp file plus a rename). It never waits for the network. Staging copies a file body and the path parts of a form, so the caller may delete its source file once `mutate()` resolves. The resolved value is the id, and the JS layer does not read it.

Every failure rejects with one of four codes:

- `E_INVALID`: a URL that is not http(s), headers the platform HTTP client rejects, a GET with a body, or parts that do not tile the file.
- `E_RUNNING`: a same-id enqueue with a different body while the entry is running.
- `E_FILE_MISSING`.
- `E_STORAGE`.

A second enqueue of the same id resumes the entry when the body is the same (data, form, file or parts, plus url and method). The new headers and vars replace the stored ones. With a different body, the enqueue replaces the descriptor, staged body, vars and headers and reopens the entry, unless the entry is running. A cancelled entry whose outcome is not yet acknowledged starts a fresh generation, and an ack forgets the entry only when the generation matches. A completed entry whose outcome is not yet acknowledged re-emits its journaled outcome and does not run again.

`descriptor.expiresAt` is deprecated. Native accepts an entry with or without it and ignores it, and no entry expires. JS still sends 8_640_000_000_000_000, the largest valid Date. See `no-deadlines.md`.

### pause() and resume() scopes

Both methods take `{ keys?: string[] }`. JS always passes an object, so a whole-queue call crosses as `{}`.

`{}` is the global gate. `{ keys }` adds keys to, or removes them from, a paused-keys set. An empty list changes nothing, and keys never mean the whole queue. An entry is paused when the gate is on or its key is in the set, so resuming one scope does not resume an entry that another scope still pauses. Both the gate and the set are persisted and apply to queued and future entries.

Each entry that becomes paused moves to `paused`, and each entry that stops being paused moves back to `queued`, with one state event per entry. A running attempt stops with no outcome and no attempt event. A paused entry waits with no time limit.

A scope that a layer cannot read is refused, because dropping it would widen the call to the whole queue. The JS layer refuses a scope whose `keys` field is present but undefined: such a value is more often a computed list that went missing than a request for the whole queue. It also throws on a misspelled scope field. The throw happens inside the async caller, so the promise rejects. Native refuses a `keys` value that is not a list of non-empty strings (null, a string, a non-string element).

A null scope is the one exception. The generated native interface passes null when a stale JS bundle calls with no argument. Android reads it as the whole queue and does not crash.

### Settings saves are best-effort

`pause`, `resume`, `setWifiOnly`, `updateHeaders` and `configure` apply the new settings in memory and then save them. A failed settings save does not reject. Native logs it and saves again at the next settings call, and when the app becomes active or leaves the foreground. A new process reads the last value that reached the disk.

Android differs in one way: a failed entry save in `pause`, `resume` or `updateHeaders` still rejects with `E_STORAGE`.

### cancel()

On a live entry, `cancel()` journals a `cancelled` (user) outcome and forgets the entry after its ack. The journaled record is the cancel. The call resolves even if the entry save then fails, and the record is applied later.

On a settled entry, `cancel()` forgets the row, the bytes and the unacknowledged outcomes at once. On an id with no row, it deletes the id's directory when that directory has no entry file, then resolves.

If the journal (for a live entry) or the store (for a settled entry) cannot be written, `cancel()` rejects with `E_STORAGE` and changes nothing. The caller may call again.

### setWifiOnly()

`setWifiOnly()` sets the queue's Wi-Fi setting, which native persists. It applies to queued and future entries whose descriptor has no `wifiOnly`. An entry with `descriptor.wifiOnly` set to true or false ignores it. Both are evaluated per attempt, so a toggle moves the queued entries that follow the setting. The method never rejects.

### updateHeaders()

`updateHeaders()` merges the patch into every entry not yet forgotten and bumps a header generation. The patch also replaces same-named headers that a part carries. It rejects with `E_INVALID` for a header native cannot send. On Android it also rejects with `E_STORAGE` when an entry file cannot be saved, after every other entry is patched and scheduled. `pause-headers-and-auth-parking.md` covers the 401 and 403 rules.

### getRequests()

`getRequests()` is synchronous. Native serializes it from the in-memory index that it keeps current on every state change, never from disk.

It returns every entry not yet forgotten: queued, running, awaiting-auth and paused entries; completed and cancelled entries until they are acked; error entries until `cancel()` or a same-id `enqueue()`; and imported legacy rows. Rows carry `vars` as the object native stored, and `nextAttemptAt` (epoch ms) while an entry waits out a backoff.

### getUnacknowledgedEvents() and ackEvents()

`getUnacknowledgedEvents()` returns the settled outcomes that JS has not acknowledged, in the `onSettled` shape, including ones journaled while JS was dead. It is internal: the delivery layer drains it after `configure()`. An outcome journaled by an earlier version can carry errorKind `expired`, and it is returned like any other.

`ackEvents()` removes journaled outcomes by `eventId`. It resolves void, is idempotent and ignores unknown ids. The acknowledgement of a `completed` outcome is the one moment native deletes the entry's row and bytes.

### takeDiagnostics()

`takeDiagnostics()` returns the persisted diagnostic records, oldest first, as `{ at, level, message, error?, data? }`. Native clears them as it returns them.

Both platforms add an `info` boot record with `data.v9Leftovers` and `data.orphans`: Android at each module start, iOS once per process. Android keeps the newest 50 records. These are its warnings and errors, including ones from headless workers, plus the boot record, which also describes the queue and its WorkManager runs. iOS keeps the newest 50 in memory.

### Events

The state event carries a full request row per transition. The progress event is byte-weighted across the parts of a chunked upload. The notification event is Android-only (a tap on the progress notification) and never fires on iOS.

The attempt event reports one HTTP attempt. Outcome `completed` is an accepted response. Any other HTTP response is `error` with errorKind `http`, and a transport failure is `error` with its own errorKind. Pause, cancel and supersede emit no attempt event. Attempt events are live-only: never journaled and never replayed.

The settled event is the journaled terminal outcome, emitted after the journal write. It carries `eventId` (a UUID that native mints), `id`, `key`, `vars`, `at`, `attempts`, optional `requestId`, `deliveries`, `state`, optional `bytesSent` and `totalBytes`, `url`, `method`, optional `partIndex`, and the outcome fields.

`deliveries` counts the deliveries that reached a JS listener: 1 on the first, plus 1 per replay. An outcome journaled while no listener exists starts at 0 and is not emitted live. The JS layer treats a missing field as 1.

Native guarantees no ordering between different ids. The JS layer orders the outcomes of one id and routes them to the definition's handlers.

### What the JS layer checks before the bridge

JS rejects a malformed descriptor before it crosses the bridge, so native never persists an entry that cannot run. JS validates the descriptor; native checks only what it needs to run.

TypeScript does not check an inferred arrow-function return for excess properties, so a `request()` that returns `header:` in place of `headers:` compiles. The runtime rejects unknown keys, nested objects included, so a misspelled field is a `mutate()` rejection and not a silent drop.

TypeScript accepts any object as `vars`, so the runtime checks what native will persist. Methods on a class instance are dropped, as `JSON.stringify` drops them. A Date, or a `toJSON` that yields a primitive, is rejected, because `vars` must serialize to a JSON object, an array or null.

A descriptor may set none of `data`, `form` and `file`. A request with no body is valid: a GET, a DELETE, or a POST that carries its meaning in the URL. Only more than one body kind is rejected. Of the methods, only a GET with a body is rejected. A DELETE may carry a body, because some APIs take one.

A transient retry rule names one 4xx status. JS validates the status when the policy is given. A rule that could never fire fails at the call and not in silence: a 2xx, a 5xx, or 401, 403, 408 and 429, which the standard table decides first.

### Header and URL checks in native

Native checks headers at enqueue, so a bad header is an enqueue rejection and not a failure at attempt time. Error messages never print a header value, because it can be a credential.

On Android, OkHttp throws on a header it cannot send, and its own message prints the value. The library applies OkHttp's rules itself: a name is one or more characters in 0x21..0x7e, and a value is tab or 0x20..0x7e. Its message names the header and the offset only. An invalid name is reported by its valid prefix only, because the rest could be a secret value pasted into the name. After that check, each header also goes to OkHttp's `Headers.Builder`, which catches any rule OkHttp adds later. OkHttp's message is still not used.

On iOS, only string and number header values become headers. Any other value is skipped and never interpolated, so `"<null>"` cannot reach an Authorization header. Parsing throws on a name that is not an HTTP token and on a value with CR, LF or NUL, because `URLRequest` drops such headers without an error. The value check compares Unicode scalars: in Swift `"\r\n"` is one Character, so a Character compare would miss a CRLF.

The iOS URL check accepts http or https with a host. Its error message leaves the URL out, because the query string may hold a token.

A quote or a line break in a multipart field name or file name would end the Content-Disposition header. iOS percent-encodes them (`%22`, `%0D`, `%0A`), as browsers do.

### Definitions, mutate() and warnings

Hot reload re-evaluates modules, so `define()` with an existing key replaces the definition instead of throwing. In development it warns, which catches two modules that share a key by mistake. `mutate()` looks up the definition currently registered under its key, not the one it was created with. After a hot reload, an old handle's `mutate()` runs the new `request()`.

`mutate()` settles only with native's answer to `enqueue()`. A late answer is not a failure: native may store the entry after any wait, and a rejection on a timer would report a failure for a request that then uploads. A slow answer gets one warning, and `mutate()` keeps waiting. Delivery for the id waits on the same promise, so no handler runs before the caller has the id.

Every warning from the JS layer goes through one warn function. The registry and the delivery layer capture that function when the client is built, before `configure()`. The function reads the `onWarning` sink at each call, so a sink set later is used from then on. Native warnings do not go through it; they go to `takeDiagnostics()`.

## Consequences

`src/NativeRNFileUploader.ts` is the contract. A change to a method's behavior must land in `android/src/main/java/ai/openspace/backgroundupload/UploaderModule.kt` and `ios/RNBackgroundUpload.swift` together.

The JS layer is the only full validator. `src/registry.ts` and `src/index.ts` must reject every malformed input, because `android/src/main/java/ai/openspace/backgroundupload/EntryParsing.kt` and `ios/EnqueueParser.swift` check only what native needs to run.

`mutate()` can wait for a long time when storage is slow. The caller gets one warning and no timeout.

A failed settings save is invisible to the caller. The app sees it only in `takeDiagnostics()`, and a process that dies before the next save reads the older value.

The Android header check in `android/src/main/java/ai/openspace/backgroundupload/EntryParsing.kt` duplicates OkHttp's rules and must follow them. The JSON text rules depend on `android/src/main/java/ai/openspace/backgroundupload/JsonBridge.kt` and `ios/JSONText.swift`. Multipart escaping lives in `ios/BodyStaging.swift`.

No layer may print a header value or a URL in an error message.
