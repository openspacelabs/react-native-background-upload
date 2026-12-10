# JS keeps one cache of request rows and checks it against native when in doubt

## Context

React hooks read the request rows through `useSyncExternalStore`, which compares snapshots by identity. A snapshot that changes identity without a real change causes a render. A snapshot that misses a change shows stale data.

Native holds the truth and answers `getRequests()` synchronously from memory. The cache in JS follows it through state events, and three things can put the two out of step. A state event emitted while nothing listens goes to no listener. A state event for an id can arrive after the ack that made native forget the id, which would bring a deleted row back. And a state event can describe an entry that a same-id `mutate()` has already reopened.

At launch the delivery layer drains the journal and acknowledges many outcomes in a burst. Reads of native during that time slow the delivery lane.

Apps also need a fake native module so their tests run without a device.

## Decision

### Identity of rows and results

The cache makes a new rows array for each change and never mutates one. It can therefore keep one id index per rows array in a `WeakMap`, and every id-filtered selector of the same change shares one index build.

A selector returns the same array while the rows it keeps are the same objects. A row it leaves out can change without a new result, so a hook re-renders only when its filtered rows change. A selector with an id looks the row up in the shared index and does not walk the rows.

The hook keys its selector by the filter's fields (`key`, `id`, `includeCancelled`), not by the filter object. An inline filter object then does not produce a new selector and a new result on each render.

Row and vars equality is a hand-written deep comparison for JSON values, in which a field set to undefined counts as absent. It allocates nothing, because it runs on every state event and on every row of a native read.

### When the cache asks native

When the first listener subscribes, the cache always checks its rows against native. An event emitted between an earlier read (a render) and the subscribe went to no listener. Reconciliation keeps the same array when nothing changed, so the check adds no render.

When the last listener leaves, the cache stops listening but keeps its rows. A component that replaces the last listener within one commit then does not render twice. The next start checks the rows against native.

With nothing listening, an incoming change finds cached rows that may already be out of date, and nobody shows them. The cache drops them instead of patching them, and the next subscribe or read reads native. This keeps native reads out of the delivery lane while the journal drains at launch.

The row emitted with reason `unhandled-key` is built by JS from the journaled outcome, not from the entry. A same-id `mutate()` may have reopened the entry since the outcome was journaled. The cache asks native for that row instead of applying the event.

### Forgotten ids

The cache remembers at most 256 ids whose rows it removed, and it checks a state event for such an id against native. Ids acknowledged earlier have no state event on the way, so only the ids acknowledged in the last moments matter. A burst of a few hundred acks at launch does not need a larger bound.

An id pushed out of the list is still covered for settled states: a settled state event for an id the cache does not hold is checked against native.

When an ack arrives while nothing listens, the id is still recorded as forgotten. A state event queued before the next subscribe still reaches that subscriber and must be checked against native.

### The fake native module for tests

The fake native module loads without `react-native`, so a Jest factory that mocks `react-native` can require it. The fake's own test suite mocks `react-native` with a factory that throws, so the suite fails if the testing module ever requires `react-native` at runtime.

An app that builds its client at module load mocks `TurboModuleRegistry` so that it hands out one fake. The default client and every created client then run on that fake.

The fake mints `eventId`s from a process-wide counter, not a per-fake one. Two fakes in one test process never mint the same `eventId`, so the delivery layer's dedupe by `eventId` cannot drop one of them.

## Consequences

`src/requests.ts` must never mutate a rows array in place. The `WeakMap` index and the selector identity rule both depend on it.

The equality function handles JSON values only. A row field that is not JSON needs a change there.

The cache costs one native read at each first subscribe and after each period with no listener. That read is synchronous, so `getRequests()` must stay an in-memory read in native.

The bound of 256 forgotten ids assumes that a late state event follows its ack closely. A late event for a live state on an id pushed out of the list is applied without a check.

`src/testing.ts` must not import `react-native` at runtime. `src/__tests__/testing.test.ts` and `src/__tests__/testingGlobal.test.ts` enforce this.
