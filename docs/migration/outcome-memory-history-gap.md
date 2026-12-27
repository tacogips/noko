# Reject missing revisions inside a raw memory history page

## Decision and scope

The product incorrectly publishes incomplete pages. The existing expectations are correct.
At a5e62e1, `design-docs/specs/command.md:407` describes bounded record history.
The raw key contract comes from `docs/migration/noko-memory-history.md:49–64,76–97`
within the memory surface at `docs/migration/surfaces.md:210`. Each successful fresh
write appends one immutable successor for the exact (scope, key), starting at 1.
Deletion appends a tombstone and recreation continues the chain. Verify the whole
requested page in one snapshot before writing anything.

Only this design, `odin/memory/store/ops_darwin.odin` and
`tests/memory/cli_check.py` change in this slice. Leave schema, writes, undo,
workflow record retirement, dispatch, dependencies, shared harnesses, authority,
ledgers, workflows, proofs and mutation controls unchanged.

## Reproduction on clean cbe14e32e48da0d6880bed230b7c63e154a91712

With ODIN_CHECK_RELEASE unset, ran
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:noko-check --report .raven/completion/history-build.json`.
Exit 0 for the build only, zero acceptance checks. Complete checkout-relative logs
are `.raven/completion/history-build.log` and `.raven/checks.dr2tscj0/builds.log`.
The focused inline `mise exec -- python -B -` probe using the unchanged
`tests/memory/cli_check.py` helpers and `.raven/check/noko` exited **1** with
six failed refusals. Full log at `.raven/completion/history-baseline.log`.
Each CLI invocation below exited 0 with empty stderr. Numbers denote stdout versions.

| Deleted in a/k | History options | Observed | Required versions if intact | Fault |
|---|---|---|---|---|
| 2 | default | 3, 1 | 3, 2, 1 | skipped parent |
| 2 | --limit 2 | 3, 1 | 3, 2 | skipped parent despite full page |
| 2 | --before 3 | 1 | 2, 1 | wrong first row |
| 2 | --before 3 --limit 1 | 1 | 2 | wrong first row despite full page |
| 1 | --before 3 --limit 2 | 2 | 2, 1 | premature end |
| 1 | --before 2 | empty | 1 | premature end before any row |

## Cause

`odin/memoryrecordcli/parse.odin:497–518` selects raw history for these arguments.
`odin/memorycli/run_darwin.odin:414–421` waits for store success before formatting.
In `odin/memory/store/store_darwin.odin:9,326–385,466–491` the schema and decoder
require parent = version − 1 but the parent has no foreign key. Removing one row
leaves valid individual rows and blobs. The indexed head lookup at lines 494–517
still sees version 3.

In `odin/memory/store/ops_darwin.odin:283–291` history uses head existence but
does not anchor the first result to its version and the exclusive cursor.
Lines 318–321 accept any strictly decreasing rows below the bound, including
3 followed by 1. Lines 310–314 accept every SQLITE_DONE, so lines 331–336
publish a short or empty result even when a predecessor is owed. The intact
paging and damaged blob cases at `tests/memory/cli_check.py:160–174,263–272`
cannot expose missing rows. Extend coverage without changing those assertions.

## Minimal store change

Keep the existing input checks, missing-stream result, snapshot, high calculation,
indexed SQL, bindings and LIMIT. Immediately after computing high initialize a
local u64 `expected := min(head.version, high)`. Zero before means unbounded,
otherwise high is before minus one. This handles a cursor above head without
adding one to head.

* In the row guard retain decode, capacity, ordering and upper-bound checks.
  Also return `nil, .Corrupt` if `rev.version != expected`. Keep live blob
  verification before staging and update `expected = rev.parent` after staging
  each accepted revision, including tombstones.
* On SQLITE_DONE, before breaking, return `nil, .Corrupt` if
  `n < limit && expected != 0`. Preserve every other SQLite error path.
  Keep local buffering and the single successful allocation and copy after
  validation. No new ownership, lookahead, count query or scan.

Let H be the initial expected value. After n accepted rows they are exactly
H through H − n + 1 descending, and expected is H − n. Initially the prefix
is empty. Equality with the next positive version and the decoder's parent
check establish the induction step without unsigned decrement in the loop.
Success therefore requires exactly min(H, limit) rows. Before 1 admits zero
rows for an existing stream. Reaching the limit permits an unseen predecessor.
This detects gaps only in the requested window relative to the observed head.
It cannot establish loss of a former head or integrity outside that window.
Existing transition proofs remain intact. The damaged SQLite read requires
independent CLI evidence.

## Regression and acceptance

Extend `paging_cases` with the probe recipe below. Each call uses the existing
private, offline, headless child environment and reopens the store.

1. Use two fresh base stores, one per deleted version. With `put` and `ok`
   create a/k via put, update, update with expected 0, 1, 2 and bytes a1, a2,
   a3. In each store create b/k via put, delete, put with the same expected
   sequence, bytes b1, no input, b3. Use unique deliveries a1 through a3 and
   b1 through b3. Check exact mutation rows and intact descending a/k history.
2. With fixture sqlite3 on memory.sqlite confirm user_version 1. Execute only
   `DELETE FROM revisions WHERE scope='a' AND key='k' AND version=?`
   binding 2 or 1. Assert one affected row, commit and close before reopening.
   Confirm all five blobs remain and only the selected revision disappeared.
3. For each table row require `fails(["history", *base(s), ...], 1, CORRUPT)`
   including empty stdout and exact stderr. The full-page cases isolate the
   first and adjacent checks from the end check. The last two isolate the end
   check from row validation.
4. Preserve the passing controls observed after damage in both stores.
   Require exact a/k version 3 alone for --limit 1, empty success for --before 1,
   and exact b/k live 3, deleted 2, live 1 with correct parents and digests.
   Include an intact above-head cursor and a valid short final page to exercise
   both ways to exhaust the stream.

Resolve the inherited build root before changing HOME with
`root=$(mise exec -- python -B scripts/odin_paths.py)`. For focused reproduction
use `mktemp -d "$root/run.XXXXXXXX"`, set TMPDIR, TMP and TEMP there, give
children a private HOME there and clean only that run on exit. Reuse the
unchanged baseline above. Keep ODIN_CHECK_RELEASE unset and existing check
modes. After implementation use the focused paging cases against the rebuilt
check CLI for local feedback. On the sealed commit run once:

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:memory-history verify:safety
```

Record final exits and complete log paths including prerequisites. Keep the
entire memory gate including linkage, native tests, external consumer, Lean,
Quint replay, mutants, crash harness and real CLI. Both gates remain pending.
The coordinator owns --all at integration.
