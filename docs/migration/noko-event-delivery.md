# R5 local events and delivery

Proposed for independent read-only review. Require explicit approval before implementation. Keep [R5](runtime.md), [recovery cases](recovery-cases.md) and existing proof gates intact.

## Scope and ownership

One foreground request handles one local envelope and one fixed local sink. At Rust revision `a5e62e1`, `noko-events` waited for dispatch settlement before cursor writes. It merged source receipts into bounded dedupe history and excluded read-only skips. Read-only replay returned the stored receipt without dispatch. Preserve these outcomes with one SQLite ledger. Keep every accepted identity and its original bytes. No FIFO eviction, log import or automatic pruning.

* `odin/eventstore/policy` owns pure decisions and typed effects. Its replay consumer needs no SQLite, file access for decisions, provider, network, CLI or UI.
* `odin/eventstore` owns the public synchronous operations, checked location, schema, transactions and local publication. Follow `catalog/sqlite_darwin.odin` for pinned Hako SQLite and `workcli/host_darwin.odin` for descriptor walks. Keep handles, SQL and publication helpers private. Borrow input through return. Copy SQLite columns before stepping or finalizing. Return owned snapshots with caller allocator and one destroy operation. Release all handles and scratch on every exit.
* Route exact `noko events` in `odin/cmd/noko` before fallback. Add leaves to operator discovery and help. Share the store API with a separate importing consumer. Preserve other routes. Help and syntax errors perform no I/O beyond output.

## Public contract

Require an explicit absolute private store and instance. Only `init` creates a ledger in an empty prepared directory. Bind its identity and instance permanently. Require source and event ID for each event operation. Scope cursors by instance and source. Use bounded nonempty ASCII identifiers and exact binary comparisons. Reject unknown or repeated fields, overflow and malformed input before mutation.

* `receive` reads one bounded regular file under the private inbox. Require exact agreement between request and envelope instance, source, event ID and cursor. Store immutable payload bytes and sink binding. Allocate a unique store-bound delivery token in the same transaction. Return the token and pending state. Never use caller identifiers as paths.
* `replay` returns the original envelope, phase, token, committed cursor and optional receipt. Do not reread the inbox, dispatch, repair or write. Missing state is an error.
* `deliver` requires the full identity, cursor and token. Only this operation can publish. `ack` requires the same tuple and verified durable sink evidence. Return the stable receipt on success. Neither run completion nor successful publication implies acknowledgment. Never mutate run state.

Return structured results including duplicate status. Use exit 0 for success including exact retries, 2 for usage and 1 for refusal or failure. Distinguish conflict, overlap, busy, cancelled, uncertain, invalid evidence and storage failure. Keep errors bounded and free of payloads. A lost response cannot undo a commit.

## Checked transitions

Serialize writers with a bounded exclusive store lock through publication. Reload under lock and use conditional writes in durable SQLite transactions. Check affected rows. Revalidate directory identity, current owner, scope, token and cancellation immediately before each effect. No timeout grants replacement authority. A stale owner cannot publish or settle another claim.

1. Start each source at committed cursor zero. Accept only its next positive signed 64-bit position. Check exhaustion before addition. Compare existing keys first, even behind the cursor. Exact duplicates return the stored result without another claim. Changed bytes, position or binding conflict. Reject another ID at an occupied position. Allow one unsettled row per source. Suppress overlap without consuming the next input. Independent sources may reuse IDs.
2. Commit pending to issued with a unique owner generation before any sink effect. An issued row permits only its original live owner to proceed once. Stage complete framed bytes including the tuple and payload. Sync and publish exclusively without replacement to a token-derived leaf. Sync the directory. Leave successful publication issued awaiting ack.
3. Cancellation before issue leaves pending. After issue, any interrupted attempt or ambiguous result is uncertain. On owner loss classify abandoned issue as uncertain unless durable publication success was recorded. Persist that success marker only after sync. Never infer permission to retry from absence, elapsed time or rollback of a later write. Neither issued nor uncertain may publish again.
4. Under lock, ack may reconcile issued or uncertain only by reopening the exact private final file, comparing the entire frame against stored data and completing durability barriers. Missing, partial or mismatched evidence leaves the cursor unchanged and blocks reissue. An uncertain event without evidence stays unresolved. Pending cannot be acknowledged. Atomically insert one unique receipt, mark confirmed and advance only from the expected predecessor. Exact ack retries return the same receipt without another effect. Reject mismatched retries even after confirmation.

On ambiguous transaction outcome reopen and inspect before reporting success. Never reset corrupt state or recreate missing stores. Refuse unsafe paths, links, shared permissions, unexpected sidecars, identity changes and unsupported platforms. Pin private directories and validate database, journal, inbox and sink files before use. Bound reads and allocations before conversion to native sizes. Assume a cooperating local owner and working filesystem sync and locking. No distributed exactly-once claim.

## Acceptance evidence

Use synthetic private fixtures only. Resolve the build root with `python3 -B scripts/odin_paths.py` before changing HOME. Create a fresh `run.XXXXXXXX` there. Isolate HOME, TMPDIR, TMP and TEMP within it. Clean only that run. Separate build and trace directories under `.raven`. No user data, credentials, UI, sockets, live sources, external services or background activity.

* Exercise real debug and `-o:speed` binaries and the public consumer across process restarts. Compare exit, diagnostics, returned fields, reopened rows and actual sink bytes and count. Check both directions of discovery. Track allocations, failed allocation, cancellation cleanup, descriptor release and output failure.
* Cover GAP-EVENTS-01 through 06 locally. Reject malformed, oversized and truncated files then accept valid input. Remove or replace the root and verify refusal without recreation. Check read-only replay leaves files unchanged. Race two processes at issue and ack with barriers. Require one publication and one receipt. Reject stale owners. Repeated overlap leaves one pending item. Test independent sources and wrong instance, source, cursor, token and payload separately.
* For GAP-BATCH20261203-234 through 236, replace the input after receive. Replay stored bytes. Repeat duplicates through three opens and beyond 10,000 later confirmations. Retain old receipts and unresolved rows. Inject failed writes, corrupt cursor, busy store and full disk. Assert no partial settlement or forgotten identity.
* Stop a child before and after issue commit, exclusive publication, directory sync and ack commit, including lost replies. Cancel at the same boundaries. Reopen independently. Check pending before issue, blocked uncertainty without proof, recovery from matching publication and stable confirmation after commit. Delete or alter evidence before ack. Check zero extra writes and unchanged cursor. Test run success without receipt and confirmation without run success.

## Proof and integration

Prove in runnable Lean over reachable histories that each cursor equals its contiguous confirmed prefix, never decreases or wraps, and advances only with one matching receipt. Prove duplicate ack is identity and wrong authority cannot advance. Check zero and maximum values. Reject proof holes and new axioms. This proof assumes atomic commits and truthful evidence checks. Native tests own those assumptions.

Model two owners and sources in Quint with deterministic crash, cancellation, overlap, conflict and retry witnesses plus seeded Rust simulation. Record operation and inputs in each post-state. Replay from init through production policy using inputs alone. Compare decisions, effects, ownership, phase, token, cursor and receipts after every step. Require pristine success, targeted failure for mutants allowing wrong-token ack, premature cursor advance, overlap or uncertain reissue, then restored success.

Add `verify:event-delivery` to `mise.toml` and the test aggregate. Depend on Raven preparation, pinned Hako, package checks and CLI build. Check compiler import reports for policy isolation and consumer reachability. Reject private helper imports and system SQLite linkage. Fail closed on missing tools, witnesses or evidence.

Verification owns `git diff --check HEAD` and `mise run --jobs 1 verify:event-delivery ::: verify:discovery`. Record final status and complete log path per command against exact source and pins. The coordinator runs `mise run test` after integration. Keep hooks, schedules, multi-rule dispatch, live supervision, remote delivery and distributed recovery open.

## Implementation and integration notes

Status. The sources, tests and gate are written. No command was run by the implementing step. Verification owns the first compile, proof and test results.

Package map.

* `odin/eventstore/policy` holds `policy.odin` (receive, deliver, settle and ack decisions, cursor), `frame.odin` (bounded envelope parser and sink frame writer), `ledger.qnt`, `proofs/Delivery.lean` and the `replay` runner with its mutants.
* `odin/eventstore` holds the public `store_init`, `receive`, `replay`, `deliver`, `ack` and `snapshot_destroy`. Handles, SQL, descriptor walks and fault hooks are private. The package links only libc and the pinned Hako archive.
* `odin/cmd/noko/events_darwin.odin` routes `noko events`. Discovery has five new operator leaves `noko.events.init` to `noko.events.ack`.
* `tests/eventstore_consumer` imports only the public package. `tests/event_delivery/check.py` drives real executables. `odin/eventstore/check.py` is the gate behind `verify:event-delivery`.

CLI grammar. Each flag is required exactly once. `init` takes `--store --instance`. `replay` adds `--source --event`. `receive` adds `--cursor --file` where the file is a leaf in the private `inbox`. `deliver` and `ack` take `--source --event --cursor --token`. Output is one JSON line. Exit 0 is success including exact retries, 2 is usage or invalid input and 1 is refusal or failure with a bounded slug on stderr.

Store layout. `lock`, `events.db`, an optional `events.db-journal`, `inbox/` and `sink/`. The sink leaf is the delivery token. A crash can leave `sink/.stage-<token>`, which is never treated as evidence.

Fault hooks. They exist only in a binary built with `-define:EVENTSTORE_FAULTS=true`. `NOKO_EVENTS_FAULT=ACTION@POINT` selects crash, cancel, fail or hold. `NOKO_EVENTS_BARRIER` names the directory for hold files. The shipped binaries never read the environment, and the CLI fixtures check this.

What the tests exercise.

* Native tests cover receive, duplicate, conflict, overlap, gap, bounded envelopes, wrong authority, altered, deleted and squatted evidence, cancellation, busy lock, replaced and loosened roots, corrupt cursor, replaced input after receive, the signed limit and allocation failure.
* The retention test seeds more than 10,000 confirmed rows by direct SQL because a durable sync per real operation is too slow. It checks that old identities and receipts survive and duplicates still resolve. It does not run 10,000 real confirmations.
* Exhaustion at the signed maximum is covered by Lean and native policy tests. The Quint model uses three positions.
* The CLI fixtures crash a child at every receive, deliver and ack fault point and restart. They check the sink holds at most one publication, the cursor never moves without a matching ack, and a confirmed row always has its sink leaf. They also cover a delivered SIGTERM while held, a racing second owner, injected full-disk failures and shipped binaries ignoring the fault variable.
* Quint replay rejects the mutants `wrong_token_ack`, `premature_cursor`, `allow_overlap`, `uncertain_reissue` and `unchecked_evidence`.

Recovery contract checked by the CLI fixtures.

* Receive decisions follow policy priority. An occupied position is `conflict`, then an unsettled source is `overlap` (positions 2 and 3 while e1 is pending), then `gap` only when the source has no unsettled claim.
* A crash at `publish-linked` leaves the token leaf and `.stage-<token>` as two links of one inode with identical bytes. Only the token counts as publication. A staged-only file is never evidence (`evidence_missing`). `ack` removes only the exact known staging name. Any extra or unknown link keeps `evidence_mismatch` until it is gone.
* A crash at `issue-write` or `ack-write` leaves a hot `events.db-journal`. Read-only `replay` refuses it with `unsafe_store` and writes nothing. The next authorized locked `deliver` or `ack` lets SQLite roll the journal back, then the cursor, single issue, single publication and single receipt are checked.

Assumptions. Commits are atomic, `F_FULLFSYNC` is honest, `flock` works on the store filesystem and writers are cooperating local processes. There is no distributed exactly-once claim. Run completion is never read or written by this feature.

Open items. Event hooks, schedules, multi-rule dispatch, live source supervision, remote or webhook delivery and distributed recovery remain unimplemented. The store and command are Darwin only, like the other darwin command files.
