# odin/retrieval contract

Disposable in-memory search over a committed workboard snapshot. The workboard
store is the only authority. Hako (`vendor/hako/search`) owns FTS5, matching and
ranking. This package contains no SQL, no SQLite call and no scorer. It does not
implement learned relevance, a CLI or a notes store.

## API

| Name | Meaning |
| --- | --- |
| `open(store, source, allocator)` | Bind one live `workboard/store` handle and one `Source` until `close`. Starts empty. |
| `refresh(session, view)` | Build a fresh staged index for `view` and the current grant, then publish it atomically. |
| `search(session, view, text, limit, allocator)` | Query the exact published view. Returns owned `Results`. |
| `request_interrupt(session)` | Ask the running or next build to stop. Callable from another thread; the next `refresh` clears an idle request. |
| `close(session)` | Consumes the session and releases Hako handles and the watermark. Results stay valid. |
| `results_release` | Frees results with the allocator they were made with. |

`Failure`: `Invalid` (selector, text, limit), `Unavailable` (nothing published for
this view, or re-entrant call), `Denied` (inactive grant), `Stale`,
`Interrupted`, `Allocation`, `Source` (store, provider or counter) and `Engine`.
Failures carry no hits and no corpus detail.

## Host obligations

The host serializes session calls. `Source.enter`/`leave` bracket one consistent
read of the grant and of every board writer; at each final check the generation
is read while the guard is held. The grant is never taken from a search request.
`Grant` lists granted topics, tasks and comments (strictly ascending, at most
4096 each) with a principal, a never-reused epoch and an `active` flag. Any
permission change, including revoke then restore, advances the epoch.

## Selection and eligibility

A view is `{kinds, topic?, mode}`. Only `Kind.Task` titles and the bodies of
comments on eligible tasks are indexed. A task is eligible iff its topic is
granted, the optional selected topic matches and the task id is granted. A
comment additionally needs its own grant and an eligible parent. Everything else
never enters the index, so it cannot change a score, rank or count.
An unknown or ungranted topic yields an empty success and mutates nothing.
Comment hits carry the parent's id and bounded title only when the parent is
eligible. Source kinds are keyed separately (`t`+20 digits, `c`+20 digits) so a
committed-notes projection can later add its own kind and revision.

## Matching

- Literal (default): each scalar is encoded as `~` plus six symbols from a set of
  16 ASCII punctuation marks. The field is tokenless, so Hako always verifies
  whole-substring containment; the query is encoded the same way. Case, spaces,
  combining marks, quotes and `OR` are data. Result order is Hako's tie order:
  binary key, so comments (`c…`) precede tasks (`t…`) at equal score.
- Word: raw text, Hako strict word match with its native substring fallback,
  including one- and two-scalar Japanese scans. Relaxation is always off.

Text is trimmed at its outer edge, at most 4096 bytes, valid UTF-8, no NUL. Limit
1–50. `Hit` has kind, task and comment ids, the committed `State.version` of the
snapshot, one-based rank, Hako stage and score, a bounded title and a bounded
snippet (each at most 200 scalars, 800 bytes, cut on scalar boundaries around the
first match; literal offsets map back by scalar index).

## Publication and return

A `Generation` is `{authority incarnation, u64 board version, principal, grant
epoch, exact permissions, view}`. The incarnation is a process-wide, never
reused, checked counter value owned by one open session. Equality is lossless.

1. `refresh` takes a unique attempt number, captures grant and snapshot under the
   guard, builds into a staged `open_memory` index by checked upserts in id order
   and releases the snapshot.
2. Under the guard it captures a fresh generation and publishes only if the attempt
   is current, uninterrupted and complete and the generations are equal. Handle
   and watermark change together. Otherwise both are untouched and the staged index
   is discarded. Nothing retries.
3. `search` checks freshness before querying and again under the guard together
   with preparing owned output. The returned result therefore belongs to exactly
   the published generation, including empty results. A mismatch, revocation or
   failed read returns an error and no hits. Counter wrap, version rollback,
   principal change and epoch reuse with different permissions are `Source` errors.
4. An engine failure in a query retires the live handle and watermark.

The pure decisions are `publish_verdict`, `return_verdict`, `capture_verdict`,
`task_readable` and `comment_readable` in `lifecycle.odin`. The session calls
them verbatim; `proofs/Retrieval.lean` states them and `replay/` drives them
from `model.qnt` traces.

## Lifetimes and budgets

- Session: one live Hako handle, one watermark (a deep grant copy), no persisted
  state. Reopening a store starts a new session that must `refresh`.
- During `refresh`: one snapshot of the board plus one staged index; at most two
  indexes and one snapshot are live. The snapshot is released before the final
  capture. Each upsert encodes one field (at most 28,672 bytes) and frees it.
- During `search`: one query-scratch arena inside Hako, at most 50 hits, one
  snapshot for hydration and output of at most 50 titles and snippets (800 bytes
  each). Board limits (4096 rows per table, 4096 bytes per text) bound everything.
- Literal mode multiplies field bytes by seven in the staged and live index; word
  mode stores raw text. Each view keeps only its selected representation.
- Every exit frees Hako hits, snapshots, scratch, displaced handles and partial
  results. `close` frees the rest. Untracked SQLite memory is not accounted.

## Out of scope

Learned relevance, CLI exposure, graph traversal, a committed-notes store and
cross-session caching.
