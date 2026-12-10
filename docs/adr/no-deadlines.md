# No request expires, and data from older versions still loads

## Context

Earlier versions gave each entry a deadline in `expiresAt` and settled the entry as `expired` once that time passed. On Android, versions 11.0.2 to 11.3.0 do this and read a missing `expiresAt` as 0, which is already past. On iOS, versions 10.0.0 to 11.3.0 do this, and their decoder requires the field. Native in 11.3.0 and earlier also requires a number in the `expiresAt` of an enqueue call.

The library's goal is that every request reaches the server, so a deadline is the wrong default: it deletes work the user still wants sent.

Files on the device outlast the build that wrote them. After an update, the new build reads entries, settings, task metadata and journal records from older builds. An app can also go back to an older version, which then reads what the new build wrote. A JS bundle and a native build can come from different versions for a time.

## Decision

### No entry expires

Native never expires an entry and does not read `expiresAt`. A stored `expiresAt` in the past does not stop a build, a refill, a send, a backoff or a pause. An entry parked awaiting auth has no retry of its own, so with no deadline it waits until the app pushes new headers, calls `mutate()` with the same id, or cancels it.

`configure()` accepts `lifetimeMs` and ignores it. On iOS `configure(options)` reads only `retry`; the notification keys apply to Android only.

`expiresAt` is ignored whatever its type or value. It takes no part in the body fingerprint that decides whether a same-id call carries the same body, so two calls that differ only in `expiresAt` are the same request.

### The field is still sent and still stored

Every JS enqueue still sends `expiresAt` as 8_640_000_000_000_000, the largest valid Date. A new JS layer on a native build of 11.3.0 or earlier therefore still enqueues, and that native build never reaches the time.

JS does not validate an `expiresAt` that a descriptor sets, because an ignored value must never be the reason a request is refused. The field stays in the list of known descriptor keys, so such a descriptor is accepted.

A new or re-queued entry stores a no-deadline value, so an app that goes back to an older version does not expire it. When native rewrites a stored entry, it writes that value and does not drop the field. An entry that an earlier version stored and that is not queued again keeps the value it had.

The no-deadline value differs by platform. On Android it is `Long.MAX_VALUE`; versions 11.0.2 to 11.3.0 never reach it and do no arithmetic with it that overflows. On iOS it is 8.64e15 ms, the largest time a JavaScript Date holds, which is exact in a Double. In iOS versions 10.0.0 to 11.3.0 a time check against it is never true, and their expiry timer caps its wait at 24 hours before its one Int conversion, so nothing overflows.

### Public types keep the deadline names

`expiresAt`, `lifetimeMs` and the `expired` error kind stay in the public types until the next major release, so an app written for 11.3.0 compiles with no change. A type-level test file pins this.

`expired` stays in the `ErrorKind` union for a second reason. The library no longer produces that kind, but an unacknowledged outcome that an earlier version journaled is still delivered exactly as it was stored. It reaches `onError` after an upgrade, so an app's exhaustive switch must keep its case. The kind can appear only in old journal files.

`RetryPolicy.transient` is optional. A full `RetryPolicy` written for 11.1.0, with no `transient` field, still compiles, and an absent `transient` means no rules.

### Wakes that an older release scheduled (Android)

Release 11.3.0 gave each entry parked awaiting auth a WorkManager wake at its `expiresAt` when that was less than 24 hours away. With many parked entries this used far more rows than the 20 JobScheduler slots WorkManager gives an app, and real work could not be scheduled. The test uses 250 parked entries. A parked entry now has no WorkManager row at all.

After an update, an old wake can still fire for a parked entry. The run leaves the entry parked, settles nothing, sends nothing and schedules no new wake.

### Reading what older and newer builds wrote

Decoders treat a missing field as absent and ignore unknown keys.

On iOS every field of `settings.json` is optional on decode, so a settings file from an older or a newer build still loads. A retry override, as `configure({ retry })` or `descriptor.retry` sends it, has every field optional, because the JS layer checks field names and not presence. A value saved before `transient` existed decodes that field as nil. Release 11.0.2 wrote a retry override with no `transient` key.

An iOS entry counts, per `retry.transient` rule identity, the responses the rule excused in the current generation. A simple entry holds the count itself, and a reopen starts over. A chunked entry counts on each part, so each part gets the full `maxRetries`. Both fields are optional, so an entry or a part saved by a build without the field still decodes. An `entry.json` from release 11.1.0 has no `transientHitsByRule` key and no `retry.transient` key, and both read as absent. A pre-release build wrote a positional array under the key `transientHits`; Codable ignores that unknown key, so such an entry reads as having no hits.

Release 10.1.0 saved an `ios.queueAllParts` field with each entry. The field was removed, and an entry file that still carries it loads.

In the iOS task map, a task purpose that this build does not know, written by a newer build, decodes as nil and does not fail the decode of the whole map. A build from before the foreground tag wrote task metadata with no foreground value. A task with a missing tag counts as created in the background, so a relaunch into the foreground replaces it.

A journal written by an older native build can hold settled events in another shape. The JS delivery layer neither acknowledges nor routes an event without a string `key`, `kind` and `id`. It drops the event with one warning per `eventId`, which the seen set enforces.

The generated Android module interface passes null when a JS bundle from an older release calls `pause()` with no argument. Native reads a null scope as the whole queue and does not reject it.

On Android the system notification id is the `hashCode` of the configured `notificationId` string. Release 8 applied the same derivation to its per-upload `notificationId` option. An app that passes its old `notificationId` to `configure()` keeps the same system notification across the update.

### Going back to 11.3.0 (iOS)

Release 11.3.0 wrote a simple attempt's task description and task-map key with no incarnation, and an entry file with no `tasksCarryIncarnation` field. The current build reads these.

The task-map key gains no new field for per-use identity. An 11.3.0 key of a chunked part already had an incarnation field, and 11.3.0 resolves a key with no `partIndex` as a simple attempt whatever its incarnation. So 11.3.0 reads the keys this build writes.

### Tests use literal fixtures

Compatibility tests keep the old format as literal text or as a frozen copy of the old type, so a change to the current encoder or decoder cannot change the fixture with it. The fixtures are:

- the 11.3.0 task description and entry file, as a literal string;
- a copy of the 11.3.0 `RequestRef` (`id`, `gen`, `att`) and of the stored fields of the 11.3.0 `QueueEntry` with its synthesized decoder, which decode what the current build writes;
- the `settings.json` text of release 11.0.2;
- the v9 chunked manifest text, with the fields the current model no longer writes (stalled, per-part rejections, accepted flags, incarnation), because those files are still on disk after an update and must decode for adoption;
- one literal JSON text per v9 outcome kind. A v9 build wrote one journal file per outcome with its own encoder, which omits nil fields.

Tests for stored deadlines write `expiresAt`, including a past one, straight into the stored entry.

## Consequences

A request that can never succeed stays in the queue until the app cancels it. The app owns that decision.

An entry parked awaiting auth waits with no limit. The app must call `updateHeaders()`, a same-id `mutate()` or `cancel()`.

The deprecated names stay in `src/types.ts` until the next major release, and `src/__typetests__/deadlines.ts` and `src/__typetests__/retry.ts` fail if one is removed early.

Native must keep writing the no-deadline value while a downgrade to 11.3.0 or earlier is possible. This depends on `src/registry.ts`, `android/src/main/java/ai/openspace/backgroundupload/QueueEntry.kt`, `android/src/main/java/ai/openspace/backgroundupload/EnqueueRules.kt` and `ios/QueueEntry.swift`.

Every new stored field must be optional on decode, and no decoder may fail on an unknown key or enum value. This applies to `ios/QueueEntry.swift`, `ios/QueueSettings.swift`, `ios/TaskMap.swift`, `ios/EventJournal.swift` and `src/delivery.ts`.

A change to a task-map key or a task description must stay readable by 11.3.0. `ios/Tests/CoordinatorPerUseTests.swift` checks this against the frozen 11.3.0 types.
