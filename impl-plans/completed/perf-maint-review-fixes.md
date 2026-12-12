# Performance and Maintainability Review Fixes Implementation Plan

**Status**: Completed
**Design Reference**: none (whole-workspace code review of 2026-12-12; this plan is the reference document)
**Created**: 2026-12-12
**Last Updated**: 2026-12-12

---

## Summary

A read-only review of the whole workspace (six reviewers, 93 findings) produced the
performance and maintainability points below. This plan covers the subset that can be
fixed without changing observable behavior and without an owner decision. Everything
else is listed under Deferred.

### Scope

**Included**: the tasks T1-T8 below.
**Excluded**: durability / integrity-guard / security-predicate changes, connection
pooling in noko-httpx, large function splits, workspace membership changes, and gate
restructuring (see Deferred).

## Rules for every task

- Behavior must not change: same outputs, same error values, same persisted bytes,
  same SQL results, same wire strings. If a fix cannot be made without a behavior
  change, skip it and report why.
- Stay inside the files/crates the task names. Other tasks are being implemented
  concurrently in the same working tree; do not touch their crates, do not run
  `git stash`, `git checkout`, `git reset`, or any commit.
- A touched Rust file must stay under 1000 lines. If an edit would push a file to
  1000+, split it along a real module boundary (never by packing code onto long lines).
- Verify with `mise exec -- env CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 cargo clippy -p <crate> --all-targets -- -D warnings`
  and with only the tests that exercise the changed logic:
  `NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 cargo nextest run --profile low-mem -p <crate> -E 'test(<name>)'`.
  No `--workspace`, no `--release`. Cargo may wait a long time on the shared build
  lock; use long command timeouts rather than retrying.
- New tests go next to existing tests of the same module (inline `#[cfg(test)]` or an
  existing integration test file); do not add new top-level `tests/*.rs` files.
- Schema/index additions: first search the crate's tests and `crates/tooling` for
  anything that pins the schema text, index list, or `user_version`. If such a pin
  exists and cannot be updated trivially and consistently, skip the index and report it.
- Report at the end: per finding ID, done / skipped (with reason), files changed,
  and the exact verification commands with their results.

## Tasks

### T1: noko-store-sqlite hot path
**Status**: Completed
**Parallelizable**: Yes
**Crates**: `crates/core/noko-store-sqlite`, plus `crates/core/noko-runner/src/runner/execution/support.rs` (COA-15c only)

- COA-01: `attempt_proof.rs` `check_claim` does a full verified `session::load`, then
  `session::save_claimed_authorized` (`session.rs` ~667) loads the same session again
  in the same transaction. Let `check_claim` return the loaded snapshot and add an
  internal `save_claimed_authorized_with_stored(tx, snap, stored, ...)` that skips the
  second load; keep the existing function as a wrapper. Apply only at call sites where
  no write to that session happens between the two loads in the same transaction;
  leave the others alone.
- COA-04: `fanout.rs:162-172, 381-395` `publish` reloads the parent snapshot per
  branch only to read `root_session_id`, and does `matching.iter().find(..)` per
  branch. Return the parent (or root id) from `check_scope`, hoist it out of the loop,
  and index `matching` with a map.
- COA-05 (partial): `manager_control.rs:261-287` recomputes
  `merged.messages.iter().map(|e| e.created_order).max()` per queued message. Compute
  once and increment. Do NOT change the load-before-queue-check order.
- COA-08: add `CREATE INDEX IF NOT EXISTS inbound_receipt_by_session ON workflow_inbound_receipt_state(session_id)`
  in `inbound_receipts::migrate` (see schema rule above).
- COA-13 (partial): the helper `fn backend(error: impl Display) -> StoreError` (and
  twin `db`) is defined about 28 times across the crate. Define it once as
  `pub(crate)` and use it from every module.
- COA-15c: `effective_step_timeout` in `noko-runner/src/runner/execution/support.rs:98-101`
  serializes a whole node with `serde_json::to_value` to read `timeoutMs`. Read the
  typed field instead if the typed node exposes it with identical semantics; otherwise skip.

**Completion Criteria**:
- [x] Each item done or explicitly skipped with reason
- [x] clippy clean for touched crates
- [x] Targeted tests for attempt_proof, session, fanout, manager_control, inbound_receipts pass

### T2: noko-memory and noko-session
**Status**: Completed
**Parallelizable**: Yes
**Crates**: `crates/core/noko-memory`, `crates/core/noko-session`

- COA-02: `noko-memory/src/digest.rs:6-23` `canonical_json` builds a sorted deep copy
  of the whole `Value` tree and then serializes it; it runs over the full executions
  array on every session save and load. Replace with a streaming writer that sorts key
  references per object and writes scalars/keys via `serde_json` (same shape as
  `noko-memory/src/cache/canonical.rs:10-64`). Output must be byte-identical because
  digests are persisted: first add a test that keeps the old implementation as a
  test-only oracle and compares bytes over nested objects, arrays, unicode and escaped
  strings, floats, large integers, empty containers, and a property/randomized case.
- COA-09: `noko-session/src/outputschema/regex_engine.rs:40-89` recompiles a pattern
  for every matched value (per array element). Add a per-`validate_output` compile
  cache keyed by pattern (private functions only). Timeout/budget semantics and error
  values must not change.
- COA-12 (partial): `noko-memory/src/store.rs:168-208` `read_matching` issues one
  uncached `tx.execute("INSERT INTO memory_entry_references ...")` per row; prepare
  once outside the loop. Push the `workflow_id` filter into SQL only if results and
  ordering are provably identical. Do NOT change kvstore schema-ensure behavior.

**Completion Criteria**:
- [x] Golden/oracle test for canonical_json passes
- [x] clippy clean; targeted tests for digest, outputschema, store pass

### T3: noko-mesh
**Status**: Completed
**Parallelizable**: Yes
**Crates**: `crates/services/noko-mesh`
Note: `node.rs` (943), `sync.rs` (977), `transport.rs` (952), `delegate_sub.rs` (988) are near the 1000-line limit.

- SVB-01: `handshake.rs:48-59, 143-176` `HandshakeStore` holds only a path; every
  `binding()` / `is_enrolled()` reopens the database, re-runs PRAGMAs and
  `execute_batch(MIGRATION_SQL)`, once or twice per inbound RPC. Open and migrate once
  in `HandshakeStore::open`, keep the connection behind `Arc<std::sync::Mutex<..>>`
  (struct stays `Clone`, no guard across `.await`), use `prepare_cached`.
- SVB-02: `node.rs:480-503` `cache_telemetry` opens and migrates the database and
  builds a new `TelemetryCache` per telemetry notification, and callers re-parse the
  snapshot. Open one `TelemetryCache` per Main node and return the parsed
  `NodeTelemetry` so callers stop re-parsing.
- SVB-05 (partial): `delegate_sub.rs:831-851, 878-886, 283-301`. Handle
  `DroneSignal::Progress` before taking the store lock (that branch never touches the
  store, and the lock is currently held across a network notify). Compute
  `workspace.result_patch(..)` before taking the `store` and `outputs` locks. Leave
  the `claim_expired_wait` transaction mode as is.
- SVB-12: add crate-private `sha256_hex(&[u8]) -> String` (no per-byte `format!`),
  `is_commit_id(&str) -> bool`, and one `now_ms()` and use them at the listed sites
  (`sync.rs:855, 933, 968`, `bundle.rs:108`, `db.rs:187`, `framing.rs:391`,
  `workspace_transport.rs:70, 128`, `node/artifact_staging.rs:393`; base-commit check
  at `sync.rs:177, 523, 889`). For `now_ms`, keep each call site's existing fallback
  value (pass it as a parameter if they differ).
- SVB-13 (comment only): the doc comment above `SubTaskStore::start`
  (`delegate_sub.rs:377-378`) describes a different function; correct it.

**Completion Criteria**:
- [x] clippy clean; targeted handshake, transport, telemetry, delegate_sub, result_spill tests pass

### T4: noko-search, noko-orchestrator, noko-bot, noko-tasks, noko-knowledge
**Status**: Completed
**Parallelizable**: Yes
**Crates**: `crates/services/noko-search`, `noko-orchestrator`, `noko-bot`, `noko-tasks`, `noko-knowledge`

- SVB-03: `noko-search/src/retrieve.rs:134-151, 209-219` loads every authorized stored
  document on every query to build a key set that is only used when
  `query.expand_graph && !lexical.is_empty()`. Build it only inside that branch. Name
  the constants `4096`, `61`, `50`. Add a test asserting identical hits.
- SVB-04 (partial): `noko-search/src/indexer.rs:228-296` `sync_with_commit` allocates a
  50 MB writer and commits even when both feeds are empty: return early when there is
  nothing to apply (watermark semantics unchanged). `adapters.rs:12-58, 63-107`: dedupe
  change-log rows by entity id within one sync (keep last seq, emit in seq order) only
  if the indexer's seq-monotonic check and final index state stay identical; add a
  test with repeated changes to one item. Skip the dedupe if not provable.
- SVB-10: `noko-orchestrator/src/archetypes.rs:152-159, 262-276` `Archetypes::load()`
  re-validates all embedded (`include_str!`) archetypes on every call. Cache in a
  `OnceLock` and return `&'static Archetypes` (update callers `resolver.rs:87`,
  `send.rs:365`, tests).
- SVB-07 (partial): `noko-bot/src/activity.rs:209-294` the long-poll loop re-prepares
  its SELECT and builds a new current-thread tokio runtime (and sometimes an OS
  thread) per 50 ms iteration. Build the helper runtime once per `read` call and use
  `prepare_cached`. Do not change the polling interval.
- SVB-08: `noko-tasks/src/autonomous.rs:89-186` `eligible` re-queries and re-parses the
  "active zones for this repo" set per candidate. Load once per `repo_id` before the
  loop; in `claim`, keep the map correct if a claim inside the loop changes the active set.
- SVB-09: add indexes following each crate's migration pattern (see schema rule):
  `comments(item_id, created_at, id)`, `autonomous_tasks(topic)`,
  `autonomous_tasks(repo_id)`, `drone_events(drone, attempt)`, `note_links(dst)`.

**Completion Criteria**:
- [x] clippy clean for touched crates; targeted tests pass; new tests for SVB-03 and SVB-04

### T5: noko-distributed, noko-work, noko-specialist, noko-pkg, noko-retention
**Status**: Completed
**Parallelizable**: Yes
**Crates**: those five under `crates/core/`, plus the single caller `crates/services/noko-graphql/src/handover/disk.rs` (COB-02 only)

- COB-01 (a, b, c only): `noko-distributed/src/controller.rs`. (a) add `get_job(id)`
  and use it in `dispatch.rs:91-98` `poll` instead of cloning all jobs and `find`.
  (b) build a `HashSet<&str>` of `terminal_order` once per transaction instead of
  `Vec::contains` per terminal job (line ~170). (c) serialize the state once and reuse
  the bytes for both the size check and the save, only if the saved bytes are
  identical to today's. Do NOT skip saves, and do NOT change the archive re-read check.
- COB-02: `noko-work/src/workstore/handover.rs:218-250` `latest_answer` opens a
  database and scans/deserializes all decisions per call; `noko-graphql/src/handover/disk.rs:405`
  calls it per pending handover. Add a batched `latest_answers(root, &[(handover_id, question_id)])`
  (open once, scan once, newest-rowid-wins preserved) and use it from the caller. Add a
  multi-handover test.
- COB-03 + SVA-13: `noko-work/src/workstore/schema.rs` add `IF NOT EXISTS` indexes
  `work_decisions(task_id, session_id)`, `work_evidence(task_id, session_id)`,
  `work_findings(task_id, session_id)`, `work_handovers(task_id)` (see schema rule;
  mind the read-only open path, which cannot create indexes).
- COB-05: `noko-specialist/src/delivery.rs:188-202` add
  `WHERE state NOT IN ('delivered','permanent_failure')` to the DISTINCT stream query
  only after confirming the head query can return rows for no other state; use
  `prepare_cached` for the head statement.
- COB-13 (first part): `noko-retention/src/executor_messages.rs:158-176, 236-243`
  `reader.sessions()` runs twice on the same connection; have `metadata()` return the
  id set it already builds.
- COB-14: `noko-pkg/src/scanner.rs:153-166` the sort comparator NFC-normalizes both
  paths per comparison; use `sort_by_cached_key` with an identical ordering.
- COB-15 (partial): one `pub(crate) fn backend` in noko-work instead of nine copies.

**Completion Criteria**:
- [x] clippy clean for touched crates (including noko-graphql); targeted tests pass; new test for COB-02

### T6: noko-sandbox, noko-adapter, noko-graphql test-module moves
**Status**: Completed
**Parallelizable**: Yes
**Crates**: `crates/services/noko-sandbox`, `crates/services/noko-adapter`, and two files in `crates/services/noko-graphql`

- SVA-04: `noko-sandbox/src/mount_broker/output.rs:110-133` reads container output
  through a 256-byte buffer (about four syscalls and one allocation per 256 bytes).
  Raise to a named 16 KiB constant. If a test pins 256-byte chunk granularity as a
  contract, skip and report.
- SVA-05: `noko-sandbox/src/plugin_launch/stream.rs:66-112` the JSONL framer appends
  one byte per call and redacts by testing every offset against every secret. Split
  on `b'\n'` and append whole segments; copy runs between matches; skip the redaction
  pass when there are no secrets. Preserve exactly: the oversize rule at
  `max_line_bytes`, longest-match redaction, zeroization. Add boundary tests (line
  exactly at / one over the limit, chunk split mid-line, overlapping secrets).
- SVA-03 (partial): `noko-adapter/src/workflow_plugin/kv.rs:228-231` "get" and
  `workflow_plugin/memory.rs:504-554` run SQLite inline on the executor while kv
  set/delete in the same file use `spawn_blocking`. Offload them the same way. Leave
  `routine.rs` alone.
- SVA-14: `noko-graphql/src/execution/native_dispatch.rs` (988 lines) and
  `noko-graphql/src/handover/producer.rs` (946 lines) hold large inline
  `#[cfg(test)] mod tests`. Move them to sibling files with `#[path = ".."] mod tests;`
  as `offload.rs` and `recovery.rs` already do. No other change to those files.

**Completion Criteria**:
- [x] clippy clean for touched crates; targeted tests pass; new boundary tests for SVA-05

### T7: noko-redact, root composition redactor cache, x-write HTTP helper, webhooky TLS
**Status**: Completed
**Parallelizable**: Yes
**Crates**: `crates/foundation/noko-redact`, root package `src/composition/mod.rs` (and struct-literal sites of `Composition`), `crates/plugins/x/write`, `crates/plugins/webhooky/stream`

- AFB-02: `noko-redact/src/lib.rs:69-203`. The composition redactor holds one needle
  per environment value, and `reserve_matches` compares every needle at every byte
  offset; `redact_str` copies even with no match; `register_secret` re-sorts per
  insert; `is_sensitive_key` allocates per key. Keep the reservation algorithm and
  results byte-identical, but: find candidates with `memchr::memmem` (finder built at
  registration if practical), add a no-match fast path that avoids the copy where the
  return type allows, sort once at the end of `register_env_values`, and make
  `is_sensitive_key` allocation-free. The existing
  `deferred_allocations_match_original_algorithm` test and proptests are the oracle and
  must pass unmodified. No public API change.
- AFB-03: `src/composition/mod.rs:59-63` `Composition::redactor()` is rebuilt from the
  environment at 37 call sites. Cache one `Redactor` in `Composition` (`OnceLock`) and
  return clones; behavior for callers unchanged.
- PLG-02: the X write "build client, send, map status, read 1 MiB, parse JSON" block is
  copied in `x/write/src/runtime.rs:667-701`, `social.rs:164-184`, `oauth1.rs:119-150`,
  `attachments.rs:220-250`, `media.rs:334-362`. Extract one `pub(crate)` helper in
  `x/write` plus a status-to-`XErrorCode` function; name the 1 MiB constant. Preserve
  the existing difference that the `social.rs` path has no outer `tokio::time::timeout`
  (make it a parameter). `runtime.rs` is 929 lines.
- PLG-13: `webhooky/stream/src/lib.rs:190-198` rebuilds the rustls root store and
  `ClientConfig` on every (re)connect; cache the default in a `OnceLock<Arc<ClientConfig>>`.

**Completion Criteria**:
- [x] redact proptests and oracle test pass unmodified
- [x] clippy clean for touched crates; targeted tests pass

### T8: noko-ai-agents stream handling and TUI redraw
**Status**: Completed
**Parallelizable**: Yes
**Crates**: `crates/ai-agents/noko-ai-agents`, `crates/tui/noko-tui`, `crates/app/noko-app-core` (additive API only)

- AFB-10: `noko-ai-agents/src/driver/httpturn/sse.rs:59-73` pushes SSE bytes one at a
  time with a per-byte limit check. Split with `memchr` and `extend_from_slice`
  segments. Preserve the exact boundary (error when a byte would be appended to a line
  already at `max_line_bytes`) and CR handling; add boundary tests.
- AFB-17: `driver/lineexchange/mod.rs:163` allocates a 16 KiB read buffer per loop
  iteration (keep it in the struct); `driver/proc/framer.rs:48-53` `StderrTail::push`
  drains from the front on every line (use a `VecDeque<u8>` or trim only past twice
  the cap, with the same visible tail). Leave the 20 ms overflow poll alone.
- AFB-18 (partial): `driver/codex/appserver.rs:126-128` uses
  `child.stdout.take().expect("piped stdout")` in non-test code where
  `codex/session.rs:219-230` returns an error for the same condition; return the same
  kind of error.
- AFB-01: `noko-tui/src/app.rs:160-267, 330-364` and
  `noko-app-core/src/tui_bridge.rs:183-185`. The TUI loop deep-clones the whole host
  snapshot, re-derives views, and sends a full cloned frame every 33 ms even when
  nothing changed. Add an additive `UiBridge` method to detect change
  (`watch::Receiver::has_changed`), re-derive only on change, and keep a dirty flag
  (set by input, host change, and terminal resize, plus the first frame) so a frame is
  sent only when dirty. Rendered output must be identical.

**Completion Criteria**:
- [x] clippy clean for touched crates; targeted tests pass; new boundary tests for AFB-10

### Done by the architect session
- AFB-05: dev-profile optimization for `libsqlite3-sys` and hashing/regex dependencies in root `Cargo.toml`.

## Deferred (not in this plan)

Owner decision needed (behavior, durability, integrity, or security semantics):
- COA-03 skip `release_root` on pure appends; COA-05 queue-first check; COA-06 gate cache
  admission scan; COA-10 runtime store WAL `synchronous` level and per-open DDL;
  COA-12 kvstore schema-ensure-once; COB-01 d/e/f skip unchanged saves and archive
  re-read; COB-06 streaming tree digests; COB-07 second registry snapshot copy;
  COB-08 recovery re-hash; SVA-10 consolidating security admission SQL; SVA-11 launcher
  digest offload inside a TOCTOU sequence; PLG-08 `env_snapshot()` non-Unicode handling;
  PLG-15 gmail `Retry-After` and wrike regex limits; AFB-04 process-group reap-first
  (reasoned for Linux, not run); AFB-07 hakari excludes; AFB-09 thin-LTO gate profile.
- AFB-06: `noko-desktop`/gpui as workspace members unify heavy features into
  `--workspace` builds; move to `exclude` or gate.
- AFB-08: `mise run check` re-runs audit/archtest/formal gates already covered by `p10:cutover`.
- PLG-09 / AFB-16: `noko-httpx` opens a new TCP+TLS connection per request; keep-alive
  pool needs SSRF-guard design review.

Larger refactors (each its own plan):
- Long functions: COA-07 `run_validated_snapshot` (680 lines), SVA-01 graphql
  recovery/rerun/inbound (570-840 lines each), SVA-07 `bind_persona`, SVA-08
  `HttpApplication::dispatch`, SVB-11 mesh/orchestrator, COB-11 pkg/registry/work/gitexec,
  AFB-13 `build_with_actions` (781 lines), AFB-15 command `run` functions, PLG-04
  `run_writer`, PLG-11 plugin functions.
- Duplication: PLG-01 Google OAuth login flow (5 copies, drifted scope checks),
  PLG-03 OCR `include!`d common file and substring-derived exit codes, PLG-05 flag
  parser, PLG-06 tier `main`s, PLG-07 Notion read path, PLG-10 redaction boilerplate,
  PLG-12 YouTube helpers, AFB-11/AFB-12 duplicate subprocess stacks, COB-09 SHA-256 hex
  helper across crates, COB-10 `store_txn` path helpers, SVA-09 routine compare-write,
  SVA-12 offload helpers, SVA-15 rejection-code constants, SVB-13 stringly-typed phases,
  SVB-14 flattened errors and `eprintln!`, COA-13 remainder (claim-phase enums,
  `attempt_proof` split), COB-15 remainder.
- Other: SVA-02 and COA-11 blocking store calls on async threads in the runner and
  graphql recovery; SVA-03 routine plugin offload; SVA-06 module-level
  `#[allow(dead_code)]`; SVB-06 blocking artifact hashing in mesh sync; SVB-15 polling
  intervals; COA-14 non-unix cache branch; COA-15 remainder; COB-04 retention lock
  ownership; COB-12 `flat.rs` split; PLG-14 OCR JSON round trips; AFB-14 the 46 files
  at 940-999 lines kept under the limit by long lines (consider an archtest max-width rule).

## Round 2: fixes from the re-review

The second review of the T1-T8 diff found no must-fix regression but several behavior
differences. The same "Rules for every task" apply, with one change: every cargo
command must be prefixed with `NOKO_SCCACHE=0` (the shared sccache daemon is hung),
i.e. `NOKO_SCCACHE=0 mise exec -- env CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 cargo ...`,
run in the foreground with long timeouts.

### R1: noko-mesh
**Status**: Completed
- R1-a: `src/handshake.rs`. All methods now share one mutex-guarded connection, so
  `binding()` and `is_enrolled()` (called per inbound stream) wait behind
  `handle_hello` / `enroll_peer` / `publish_bundle`, which can sit in `BEGIN IMMEDIATE`
  for the 5 s busy timeout. Before the change, reads used their own connection and
  were never queued behind a writer. Give the two read methods their own connection
  with its own mutex (opened once, same dev/inode reopen check, `prepare_cached`),
  separate from the write connection.
- R1-b: `src/node/telemetry_sink.rs`. The cached `TelemetryCache` is kept even after a
  failed write, where the old per-notification open always got a fresh connection.
  Reset the slot to `None` when `put` fails so the next call reopens.
- R1-c: `src/delegate_sub.rs` `supervise_admitted`. Computing
  `workspace.result_patch(..)` before the `store`/`outputs` locks widened an existing
  cancel race from microseconds to the duration of the git work (a cancel arriving
  during the patch is acknowledged while the successful result is still committed).
  Restore the original order: compute `result_patch` while holding the locks exactly
  as before the T3 change (see `git show HEAD:crates/services/noko-mesh/src/delegate_sub.rs`).
  Keep the progress-before-lock change and the `result_commit.rs` split.

### R2: noko-tasks, noko-search, noko-store-sqlite, noko-redact manifest
**Status**: Completed
- R2-a: noko-tasks. The v14 migration makes older binaries (max 13) refuse the
  database, including read-only opens, for an index-only change. Remove the v14
  migration step and restore `max_supported_version` to 13 and the `user_version`
  assertions in `tests/schema.rs` to their HEAD values. Create the three indexes
  (`comments_by_item`, `autonomous_tasks_by_topic`, `autonomous_tasks_by_repo`) with
  `CREATE INDEX IF NOT EXISTS` on an idempotent path that runs on every read-write
  open without changing `user_version` (as noko-knowledge does for `note_links_by_dst`),
  making sure it also runs for databases already at version 13 and for databases a
  development build already stamped 14 is NOT a concern (never released). Keep the
  test assertion that the three indexes exist, and add one that `user_version` is
  still 13 after open. noko-search's `tests/store_adapters.rs` must still pass.
- R2-b: noko-search `src/indexer.rs`. The early return for empty feeds skips the
  `self.reader.reload()` that the old path always performed, so a second
  `SearchIndex` instance on the same path can miss documents another instance just
  committed. Call `self.reader.reload()?` in the early-return branch (still no writer,
  no commit). Add a two-instance test: A syncs changes, B syncs with empty feeds, B's
  retrieve sees A's documents immediately.
- R2-c: noko-store-sqlite `src/session.rs` `save_claimed_authorized_with_stored`: add
  `debug_assert_eq!(known.session_id, snap.session_id)` for the `Some(known)` case.
- R2-d: `memchr` was added to `crates/foundation/noko-redact/Cargo.toml` as
  `memchr = "2"`, outside the convention (exact pins in root `[workspace.dependencies]`,
  `{ workspace = true }` in crates). Add an exact pin matching the version already in
  `Cargo.lock` to the workspace table and use `{ workspace = true }`. `Cargo.lock`
  must not change any resolved version. Also report whether the cargo warning
  "unused dependency `noko-workspace-hack`" on that manifest predates the memchr
  change (compare with sibling foundation crates); do not remove the dependency.

### R3: noko-sandbox, noko-tui
**Status**: Completed
- R3-a: `noko-sandbox/src/mount_broker/output.rs` (Linux-only module, not compiled on
  macOS). The 16 KiB read chunk also flows through `HelperSession::execute(Observe)`
  into `HelperReply::Progress { bytes }` (`mount_broker/helper.rs` ~226), a
  deliberately small single-datagram reply bounded until now by the 256-byte buffer
  (`MAX_PACKET` 256, `ReadOutput` cap 256, a test asserting a 256-byte reply serializes
  under 2048 bytes). Make the chunk size a constructor parameter of `OutputStream`:
  the helper path passes 256 (a named constant shared with the existing `ReadOutput`
  cap if practical), the in-process consumer
  (`noko-adapter/src/native/owned_broker.rs` ~223, via whatever constructs the stream)
  passes `READ_CHUNK_BYTES`. Add a helper-path test that a large frame still yields
  `Progress` fragments of at most 256 bytes. Because the host cannot compile this
  module, re-read every changed line for type correctness and state in the report
  that it is unverified by a compiler unless you could build it.
- R3-b: `noko-tui/src/app.rs`. Frames are now drawn only when dirty, so a terminal
  size change that arrives without a resize event is no longer picked up (the old
  33 ms redraw let ratatui notice it). Detect size changes cheaply in the loop (for
  example compare the terminal size each tick or at a slower fixed interval) and mark
  dirty when it differs, following how the loop already obtains its terminal/size;
  if the loop has no access to the size, fall back to a low-frequency unconditional
  redraw (about once per second).
- R3-c: `noko-tui/src/app_tests.rs` `idle_loop_draws_only_when_dirty` asserts draws
  within fixed 300 ms windows and fails on a loaded machine. Wait for expected draws
  with a generous `recv_timeout` (several seconds) and keep sleeps only for the
  "stays quiet" checks, accounting for the R3-b size check or periodic redraw.

## Accepted trade-offs from the re-review (documented, not fixed)

- Error precedence on corrupt data only: noko-search adapters/indexer page-then-resolve,
  graphql `handover/disk.rs` batched answer lookup, noko-tasks eager SQL row error in
  `load_active_zones`.
- noko-distributed: the size check measures the sorted encoding (same length for the
  current `State`); `get_job` relies on map key == `job.id`.
- noko-retention: one `reader.sessions()` read instead of two removes a window in which
  a concurrently deleted session was routed to `execute_orphan`.
- noko-session: cache hits no longer include compile time in the elapsed budget.
- noko-sandbox output: up to one chunk past the total limit is forwarded to
  `on_chunk`/`on_line` before `FileTooLarge` (was up to 255 bytes).
- webhooky: default-config connections now share the rustls session cache.
- noko-mesh: per-call `noko_fsafe` directory/descriptor checks run at open and reopen
  only; the 100 ms progress timeout covers the notify only; a panic in the bot
  activity helper thread now propagates instead of being swallowed.
- Known unrelated test issues: 11 noko-tasks outbox tests fail when `TMPDIR` is a
  symlinked path (`nofollow` open option, tests do not canonicalize);
  `noko-mesh` `stalled_artifact_finish_times_out_and_releases_priority_gate` races two
  equal 250 ms timeouts under load (failed 1 of 3 runs).

## Progress Log

### Session: 2026-12-12
**Tasks Completed**: review, triage, AFB-05
**Tasks In Progress**: T1-T8 implemented and re-reviewed; round 2 (R1-R3) dispatched
**Blockers**: None
**Notes**: Fixes implemented by the rust-coding (Sonnet) agent per the request of this session.

### Session: 2026-12-12 (close-out)
**Tasks Completed**: T1-T8, re-review, R1-R3, final verification
**Blockers**: None
**Notes**:
- Skipped within tasks (reason in the agent reports): COA-15c (needs a typed accessor in
  noko-workflow), COA-12 SQL filter push-down (would hide corrupt rows that error today),
  AFB-03 (Composition.env is mutated after construction), SVB-09 `drone_events` index
  (orchestrator pins a hash per migration), SVA-03 memory.rs offload (store borrows a
  non-'static clock), SVB-13 comment (already correct).
- Final verification: combined clippy `-D warnings` over the 22 touched crates, clippy on
  `noko`, `noko-server`, `noko-runner`, `cargo fmt --check`, and 1,037 targeted tests
  passed (noko-tasks run with a non-symlink TMPDIR). `noko-sandbox` also passes clippy
  `--all-targets` for `aarch64-unknown-linux-gnu` (cross C compiler: zig); its Linux-only
  tests were compiled but not executed.
- All cargo runs used `NOKO_SCCACHE=0` because the shared sccache daemon was unresponsive.
