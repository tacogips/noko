# Local loop read commands

First design. Keep implementation closed until independent read-only design review explicitly approves this contract. No verification has run.

## Scope and source

The historical reference is Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
Use the six CLI bindings in `catalog_rows.rs` and the reachable branches in
`src/commands/session.rs`, `session/loops.rs` and `session/gates.rs`.
The integration cases in `cli_session_loop.rs` distinguish a populated JSON
envelope, a trusted rejection, absent policy, absent gates and pending decisions.
The GraphQL composition in `composition/graphql_views/loops.rs` shares the
filters and page totals. Its owner scope, source lookup and input options
do not extend CLI authority.

Only existing committed local review heads qualify. A confirmed open head
can report incomplete progress. Never discover runs, import SQLite snapshots,
resolve a registry, contact a provider, launch a job or start a listener.
No start, recovery, baseline, promotion, repair or durable write.

## Admission before effects

Add exact `noko loop VERB` dispatch in `odin/cmd/noko` for the six rows below.
Leave other verbs to existing dispatch. Do not scan tails for routes or
intercept session, workflow serve or future loop commands. Support standalone
`-h` and `--help` for the family and each verb with accurate options and
local field limits. Help exits 0 without opening a store.

Require one `--root ROOT` and one to eight repeated `--run ID:REV:DEF` grants.
A single-session verb requires exactly one grant and one matching positional ID.
Use `runhost.root_spelling_ok` and reject the filesystem root. Use
`runhost.canonical_run_id` for positive decimal u64 IDs. REV is canonical
decimal 1 through 4096. DEF is the exact 64 lowercase hex digits of the
admitted source SHA-256. No implicit root, latest revision or wildcard.
Use `loopviews.batch_init` to reject duplicate IDs even across revisions.
Keep each definition paired with its slot. Filters never confer access.

Accept separate and attached long values. Only `--check` is a boolean.
Reject empty, missing, unknown, repeated singleton, conflicting, extra,
overflowing or malformed arguments with usage exit 2 and zero store calls.
This tightens Rust's last-value and ignored-argument behavior. Reject mixed
help and execution. JSON is compact with deterministic sorted object keys
and one final LF. Arrays retain their specified order.

| Binding | Accepted query and answer |
| --- | --- |
| `Cli.loop.status` | ID and optional `--output json`. Emit the local snapshot object even for a failed run. |
| `Cli.loop.evidence` | ID and optional `--output json`. Emit the step manifest below. |
| `Cli.loop.gates` | ID, optional `--output json`, `--gate review\|accept` and `--check`. Emit the selected decision array. |
| `Cli.loop.list` | Optional positional workflow or `--workflow DEF`, `--status LABEL`, `--gate-decision LABEL`, `--limit N` and `--output json\|table`. Emit the selected page. |
| `Cli.loop.history` | Same options and page as list. Each run appears once. No revision walk. |
| `Cli.loop.stats` | Optional positional workflow DEF and `--limit N`. Emit only numeric `sessions` and `gates` in one JSON object. |

Rust admitted but ignored gate flags on status and evidence. Reject both
there to prevent false check success. Stats shares selection code but its
catalog admits only the limit flag among historical options. Reject named
filters and explicit output there. Reject simultaneous positional and named
workflow selection instead of silently preferring the flag.

## One publication invariant

Every emitted answer must derive from exactly the granted set under one
root in one confirmed interval. No subset may answer after a refusal.

1. Freeze the parsed request. Open one `runhost.loop_reader_open` and
   `batch_open`. Demand every slot once, even past the limit or outside a
   filter. Require a fresh load. Call `loop_reader_load` with that exact triple.
   Rely on its private root and lock checks, receipt, binding, review header,
   source admission, journal replay, result validation and repeated reads.
2. Require matching returned run ID, revision and definition before
   `batch_confirm` with the actual revision. Map enums explicitly.
   Map cause None to incomplete and other causes by name. Reject unknown
   values and Absent dispositions. Use the returned contract, accepted bit
   and closed rows with `loopviews.project`. Check bounds before slicing.
   Never infer acceptance from a pass or parse agent output.
3. Require opened and demanded and confirmed masks both equal to
   `(1 << grant_count) - 1`. The shared batch alone allows an empty demand.
   Stage one bounded answer privately. Require `loop_reader_confirm` across
   all pins under the same lease and `batch_fence` on its success.
   Close exactly once, then `batch_settle` with actual close success.
   Require `batch_publish` once before writing stdout.
4. Poison on any failure. Discard staged bytes and close on every early exit.
   Missing, busy, mixed-root, stale, foreign, corrupt, unverified or oversized
   data, lost ownership, cancellation, allocation and encoding failures give
   exit 1 with empty stdout. Never skip a bad member. Use fixed diagnostics
   on stderr for errors, including usage. Never echo argv, paths, private
   bytes, prompts, findings, replies or secrets. A failed output write exits
   1 without retrying publication. Bytes already sent cannot be recalled.

## Represented fields and checks

Use decimal strings for sessionId, revision and executionId, numeric stepId
and lowercase DEF for workflowId. This identifies source bytes, not an authored
workflow name. Use shared status, disposition and decision labels exactly.
Reject invalid filter labels before opening. Preserve closure order and repeats.

* Status keeps Rust snapshot fields `sessionId`, `workflowId`, `status` and
  `executions`, plus `revision`. Each closed execution has `stepId`,
  `executionId` from serial and `status` from disposition. Omit root and parent
  links, failureKind, currentStepId, timestamps, messages, variables, recovery,
  metadata and execution payloads. No open dispatch counts as closed.
* Evidence keeps `schemaVersion` 1, `manifestId` equal to sessionId,
  `sessionId`, `workflowId`, `revision` and `steps` with the same row shape.
  Rust `supporting::project_evidence` sorts serialized steps before the CLI
  sorts keys inside each step. Use local closure order even across repairs.
  Preserve empty `gates` and `verification` from the empty-requirements call.
  Neither certifies a check. Omit unsupported source metadata, digest fields,
  worktree, policy, recovery, convergence, costs, artifacts, changed files,
  commands, mutations, plans, risks, redaction and timestamps.
* Gate rows contain `decision`, `stepId` and `executionId` following the
  shared projection. Rust matched receipts to accepted outputs and authored
  gate and step pairs. Here review and accept select the corresponding pinned
  contract steps. They are local role names. No arbitrary gate IDs.
  Successful Review yields passed or rejected. Only confirmed successful
  Accept yields accepted. Verify, Repair and unsuccessful closures add no
  decision. Omit authored gateId, severity, findings, references, rerun
  policy, risks, acceptance time and diagnostics. No needs_work or skipped
  surrogate. Reject unknown selectors with exit 2 even without a check.
* Without check, confirmed arrays including empty ones exit 0. With check,
  filter first. Any selected rejection exits 3 even after repair. Otherwise
  a missing selected role exits 1 with `gate decisions pending` on stderr.
  The default requires both roles. A review-only pass satisfies only that
  check. A selected accept requires real acceptance. Otherwise exit 0 for
  satisfied roles. Publish the confirmed array also on semantic 1 or 3.
  Rust checked rejection or needs_work, no authored gates (4), pending (1)
  then LoopNotConverging (3). The reader cannot establish absent authored
  policy, a zero-gate workflow or that specific failure kind. Never infer
  them from an empty array or generic cause. No local exit 4. Unverifiable
  policy fails closed instead of Rust's pending object or list skip.

## Page invariant

Rust used stable descending createdAt and retained incoming order on ties.
Its snapshot query supplied no explicit SQL tie order. Local facts have no
creation time. Treat all as tied and order by ascending numeric run ID,
independent of argument order. Never substitute revision, mtime or recency.
Sort complete confirmed session pointers before `loopviews.page`.
Intersect exact definition and status with existential decision matching.
Keep all gates of each matching run. Take the first N matches, default 50,
canonical decimal 1 through 50 in place of Rust's unrestricted usize.
Use `loopviews.totals` on those exact indices. Count every outcome once,
at most 8 sessions and 1024 gates. Empty pages succeed with zero totals.

Default list and history emit an array of snapshot and gate-array pairs.
Explicit JSON wraps rows in `sessions`. Keep `sessionId`, `workflowId`,
`sessionStatus`, `gateOutcomes`, `gateSummary` and add `revision`.
Count accepted, rejected and passed separately. Omit needsWork, skipped,
createdAt, updatedAt and blockingFindingCount where unavailable. Table uses
tab-separated `SESSION WORKFLOW STATUS GATES` headings and values with LF
per line. Use canonical status labels in place of Rust debug spelling.
All ordinary successful reads exit 0.

## Ownership and acceptance

Keep parsing decisions, selection, check precedence and release conditions
in pure `odin/loopcli` over `odin/loopviews` and pure library code.
Keep host validation, enum conversion, reader lifetime and output in a
narrow Darwin command file. Borrow argv through close. Use caller-owned
bounded storage and checked allocator results. Defer release, wipe scratch
and retain no reader pointers. Keep helpers private. Check compiler source
lists with the package skill's `deps.py`, require loopviews and forbid
runhost, runstore, command, GraphQL and provider dependencies in the pure
consumer. Compile an external API consumer and require a private probe to
fail for the intended visibility error.

Add `tests/loop_cli` and `verify:loop-cli` in mise.toml with an additive
test aggregate dependency. Require all of the following offline.

1. Build the real CLI checked with debug information and with `-o:speed`.
   Run identical subprocess goldens against both. Use the supplied fixture
   and producer for private stores, including barrier exits. Assert exact
   stdout, stderr and exit codes for all six verbs, help, modes and empty
   pages. Derive expected rows independently from scripted closures.
   Check Initial, Dispatched, Passed_Only, Drift, Repeat and repaired runs.
   Assert pending versus rejection versus acceptance and filtered checks.
2. Grant Other_Source 2, Repaired 10 and Clean 11 in reverse order.
   Expect unfiltered IDs 2, 10, 11 and seven gates. Common workflow with
   limit one must select 10 and count three gates in stats. Accepted matches
   10 without losing its rejection. Rejected plus succeeded isolates 10.
   Check both list and history, positional stats, alternate verifier with
   the same definition, zero matches and equal-status ties. Swap grant order.
3. Count opens at the production dispatch boundary. Require zero for invalid
   gate, limit 0, 51, overflow, wrong output, malformed root, mismatched ID,
   duplicate grants, ninth run and unsupported flags. Require a positive
   control. Exercise missing and wrong-root members, wrong source, stale
   last revision beyond the page, swapped receipt, staging and broken replay.
   Force late confirmation, close and buffer failures through a test adapter.
   Check empty failure output, redaction canaries, unchanged store tree and
   bytes, descriptor cleanup and tracked allocations on success and failure.
4. Run a package-local Lean proof that for any ordered input, predicate and
   bound, the selection fold equals take after filter and its totals equal
   length and sum of full gate counts on that prefix. Prove by induction.
   Run empty, skipped-first and boundary examples. Reject a take-first
   counterexample. No admits, new axioms or FFI. This proves the abstract
   page law only.
5. Check a bounded Quint model of admission, demand, confirmation, fence,
   close and single publication with absorbing refusal. Record operation
   and inputs after each step. Require seeded traces and deterministic
   witnesses for success, skipped grant, wrong identity, stale second run,
   late failure, repeated publication and gate precedence. Replay init and
   every action through public production decisions using inputs alone.
   Compare masks, refusal, selected IDs, totals, check exit and publication.
   Require replay mismatches on independently compiled consumer mutants
   allowing a subset, ignoring identity or close, limiting before filtering,
   counting off-page gates and accepting a pass as terminal. Compile errors
   never count as detections. Retain seed and minimized failing regressions.

Use pinned mise tools and fail on missing prerequisites or incomplete logs.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME and temporary paths.
Set TMPDIR, TMP and TEMP there. Separate unique build, trace and mutant
directories under `.raven`. Clean only owned scratch. Use synthetic data,
foreground children and no external services, live credentials or user files.

## Integration handoff

Keep all six provisional files byte-identical and untracked here. Never
duplicate the reader or change runhost, provider tests, journal, models,
profiles, gitlinks or other lanes. Verification owns `git diff --check HEAD`,
the supplied six-file pin and tracking check and
`mise run --jobs 1 verify:loop-cli`. Record complete log paths and final
statuses separately. Independent provider review remains open. After merge,
reconcile only shared routing and task additions, rerun both scoped gates
against the accepted reader and have the coordinator run `mise run test`.
Joint verification and independent final review remain open.
