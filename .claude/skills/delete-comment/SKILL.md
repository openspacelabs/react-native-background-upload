---
name: delete-comment
description: Remove code comments from the library. Sort each comment into tautology, stale, excuse or decision record, delete it, move decision records into ADRs under docs/adr/, draft one issue per hacky pattern, and lower the comment ratchet baseline. Use when the user types /delete-comment, asks to clean up comments, or the comment ratchet fails.
---

# /delete-comment

The library bans code comments. `node scripts/comments.js check` runs in `yarn lint:ci`. It fails when a file has more comment lines than `comments-baseline.json`, and when a file has fewer (so the gain is locked in).

The check does not count these comments:

- Tool directives: `eslint-disable`, `eslint-enable`, `@ts-expect-error`, `@ts-ignore`, `prettier-ignore`, `swift-tools-version`.
- TSDoc (`/** */`) in `src/types.ts`, `src/index.ts` and `src/testing.ts`, when the next declaration is exported or is a member. App developers read these in their editor. Still delete one that is a tautology or stale; `list` does not show them, so read those three files yourself.

## Scope

The argument is a path prefix, for example `/delete-comment ios/` or `/delete-comment src/registry.ts`. With no argument, do the whole library: `src/`, `android/`, `ios/`, and the podspec.

## Steps

1. Run `node scripts/comments.js list <prefix>` and save the output to a file in `.claude/work/`.
2. Read each comment next to its code. Give it exactly one category from the table below.
3. Write every comment you will delete to an ids file: a JSON array of `id` strings. Include decision records and excuses.
4. Run `node scripts/comments.js strip <ids-file>` before you make any other edit. The ids are line numbers, so other edits make them wrong.
5. Write or extend the ADRs for the decision records.
6. Draft the issues for the excuses. Show the drafts to the user before you file anything.
7. Run `yarn comments:update`. The baseline only goes down.
8. Run `yarn lint`, `yarn typecheck`, `yarn test`, `cd ios && swift test`, and the Android unit tests (see `.github/workflows/node.yml`).

## Categories

| Category | Test | Action |
| --- | --- | --- |
| Tautology | A reader of the code and its names learns nothing new from it. Section markers (`// MARK:`), restated signatures and "returns X" docs are tautologies. | Delete. |
| Stale | It names code, versions, files, fields or behavior that no longer exist or no longer match the code. Check this: search for each name it mentions. | Delete. |
| Excuse | It explains away a shortcut, a workaround for our own code, a duplicated rule, a magic value, a known gap, or a "for now". The code is the problem, and the comment lets it stay. | Delete. Draft an issue for the pattern. |
| Decision record | It records a non-obvious choice that a careful reader would get wrong without it: platform or OS behavior, a third-party quirk, a compatibility promise to older releases, an invariant across files, or a tradeoff that was weighed. | Move the reason into an ADR, then delete. |
| Keep | Only when deleting it would break a build or a tool, or when it is public API TSDoc that is correct and not a tautology. | Keep. |

When a comment fits two categories, use the first one in this order: stale, excuse, decision record, tautology. A stale decision record is stale. An excuse that also records a reason is an excuse: put the reason in the issue.

Do not rewrite a comment to keep it. If the code needs the comment to be clear, rename or restructure the code instead, in a separate change.

## ADRs

ADRs live in `docs/adr/<topic-slug>.md`, one per topic, not one per comment. Add to an existing ADR when the topic matches. Use this shape:

```markdown
# <Decision, as a short statement>

## Context
<What forces the decision. Platform facts, constraints, the failure it prevents.>

## Decision
<What the code does.>

## Consequences
<What this costs, and what must stay true. Name the files that depend on it.>
```

Write for an outside contributor. The repository is public: name no company, customer, app, server or internal system. Say "the app" or "the server".

## Issues

Group excuses by pattern, not by comment. Each draft has a title, the hack in one or two sentences, every location (`file:line` at the commit before the strip), the deleted comment text, and the fix you propose. Write the drafts to `.claude/work/` and show them to the user. File nothing until the user says so.
