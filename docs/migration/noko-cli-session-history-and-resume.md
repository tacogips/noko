# Session history and recovery

First design on the joined candidate at `87cbcbec`. Implementation waits
for independent Neon approval. Only Neon revises this design. A separate
reviewer judges revisions. No build, proof, replay or test result is claimed.

## Command contract

At `a5e62e1a` use `crates/core/noko-surface/src/{catalog_rows,cli_arity}.rs`
and `src/commands/session.rs` for scanning and help. The handlers below
are under `src/commands/session/`. In this checkout `cmd/noko/main.odin`
already calls `runhost.session_main`. All five verbs currently reach its
usage fallback. Add one exact selector there before status. Leave main,
GraphQL, workflow verbs, other session branches and their order intact.

Each row follows `noko session`. Show options in this order on action help.

~~~text
continue ID [--scope S] [--output json] [--mock-scenario FILE] [--message-json OBJECT] [--message-file FILE] [--prompt-variant V] [--continue-session ID] [--resume-step-exec E] [--follow]
progress ID [--output json|text] [--include-children] [--follow] [--poll-interval V]
rerun ID STEP [--scope S] [--output json] [--mock-scenario FILE] [--max-steps N] [--preserve-history]
resume ID [--scope S] [--output json] [--mock-scenario FILE] [--max-steps N] [--retry-failed-step] [--acknowledge-interrupted E]... [--cancel-interrupted]
step-runs ID [--message-json V] [--message-file FILE] [--prompt-variant V] [--continue-session ID] [--resume-step-exec E] [--follow V] [--output json]
~~~

Action first. Interleave options before, between or after operands. Accept
separate values and nonempty `--name=value`. Never consume a flag as a
value. Last scalar wins. Collect all acknowledgements. Reject unknown,
removed, cross-action, missing-value and attached switch forms and invalid
formats with exit 2. After scanning, `-h` or `--help` prints usage and
options with exit 0 before IO. Reads use the first positional as Rust did.
Missing ID or wrong mutation arity exits 1. Preserve bounded diagnostics
on stderr and empty stdout on early error. Stage sorted JSON with a final
LF. Report IO or write failure as 1 without retrying a mutation.

### Selection and ownership

* With no locator use the configured existing Hako SQLite store. Follow
  `src/composition/session_store.rs` and the config admission in
  `odin/taskreconcile/local/config_darwin.odin`. Read `noko/config.toml`
  under XDG_CONFIG_HOME or HOME/.config. Use `[paths].database` or the
  default `~/.noko/nokoapp/sessions/runtime-message-log.sqlite` when unset.
  Preserve opaque session and execution IDs. Enforce local ownership.
  Resolve the stored workflow using caller visibility from the working
  directory and registered provenance as in `execution/resolve.rs`.
  Scope defaults to automatic. Explicit project or user narrows workflow
  selection only. Invalid scope at resolution exits 1.
* Also accept one explicit `--store ROOT` with canonical positive u64 ID
  or the existing `--profile-dir ROOT --profile NAME` pair with pinned
  localconfig settings and effective leaves. Refuse mixed, partial or
  repeated authority. Keep native private absolute paths, identity,
  no-follow, local volume, owner and grant checks. Never create or repair
  a missing store, migrate a schema, switch stores on error, infer grants
  from flags or start live workers. No Turso or network.
* Keep typed parsing and the pure decision in `odin/sessioncli`, free of
  IO, runhost, storage, provider and GraphQL imports. Runhost owns adapters,
  locks, clocks and publication. Borrow argv and replay rows for one call,
  copy retained data and defer release of allocator-owned buffers, handles
  and statements on all exits. Check sizes, conversions and increments.
  Keep the public receipt projection in sessionstatus unchanged.

## Observable behavior

**Reads** follow `inspect.rs`. Emit one JSON object even for progress
text, follow, include-children or poll interval. These options never start
polling or expand the family. Step-runs takes a value for follow and
ignores the six non-output options without reading files. Return only
`stepRuns` with every persisted `StepExecution` in order, including retries,
imports, failures, nulls and nested values per `noko-session/src/model.rs`.
Empty history is an empty array.

Progress returns the unwrapped camelCase `ProgressDigest` from
`noko-observe/src/digest.rs`. Pin sessionId, parentSessionId, workflowId,
status, previousStatus, failureKind, currentStep, currentStage,
newExecutionCount, effectiveStepBudget, gateVisitCounts,
latestBackendEventAgeMs, activeBackend, createdAt and updatedAt.
Exclude imports from new work. Prefer persisted budget and gate counts,
then the nested metadata forms. Derive missing gate totals without failed
or cancelled visits. Sample UTC once, clamp future event age to zero and
keep unknown age null. Use the latest running attempt for backend selection
with the Rust fallback. Share confirmed native reads with
`session_read_observed`, `progress_view_read` and `session_activity_read`.
Never invent timestamps, outputs or attempts from a receipt or dispatch.

**Terminal answers** follow `resume.rs` and `terminal.rs`. Check ownership
and message retirement before reporting completed or cancelled sessions.
Resume and continue without message flags need no definition or execution.
Resume defaults to `session ID is already completed` plus LF. Continue
defaults to JSON. Completed JSON has exactly type `resume_result`, exitCode
0, status, sessionId, sourceSessionId and recovery. Match the full recovery
object including resume entry mode, existing-session reuse, actual root,
source and parent IDs, attempt 1, reason and empty child and evidence lists.
Cancelled exits 1 with the rerun hint on stderr in text mode or type,
exitCode, sessionId, status and error on JSON stdout. Failed is recoverable.

**Continue** follows `mutations.rs` and the Rust execution service in
`crates/services/noko-graphql/src/execution/continuation.rs`. Reject the
last four options with UNSUPPORTED_OVERRIDE and exit 2. Accept one inline
or file JSON object, default empty. Conflicts, malformed or non-object
input and payloads over 1 MiB serialized fail with 1. Empty resumes.
Nonempty input to a finished session returns accepted false with the
undelivered diagnostic. For a monitored or projection target bind the
current step and latest completed accepted execution. Append one delivered
direct message wrapping the object under `continuation`. Deduplicate by
session, target, anchor execution and payload commitment across restart.
Conflicting pending input gives CONTINUATION_PENDING. Never discard input
or turn arbitrary JSON into a Boolean answer. For a native parked question
require its exact pending key, revision, grant and Boolean answer.
CONTINUATION_UNSUPPORTED exits 2. Return accepted, status and diagnostics.

**Rerun** adds sessionId to that JSON shape. Both commands exit 0 for
accepted and 1 for refused results, even when accepted work later fails.
Follow `execution/rerun.rs`. Resolve the named step in the frozen workflow.
Allocate and exclusively claim a fresh destination. Inherit the admitted
budget unless a positive bounded override is supplied. Default history
is off. Keep the source's family parent and use the destination as root
for a top-level source, otherwise retain the family root. Preserve-history
uses source as parent, keeps its root and imports only the validated prefix
with accepted values and provenance. In both cases record recovery lineage
separately with source, target, last matching execution, recovery root,
child and incremented attempt. Leave source history intact.

**Resume** checks retirement before definition loading. Cancel-interrupted
precedes terminal reporting, conflicts with acknowledgement and requires
an exclusively locked orphaned Running session. Persist cancellation once
without loading a workflow. Print `session ID is cancelled` or sessionId
and status cancelled. Reject busy or ineligible runs with 1. Otherwise
follow `src/commands/run{.rs,/execute.rs}` and `src/composition/execution/provider.rs`.
Require the exact set of interrupted branch execution IDs before replaying
unknown effects. Report INTERRUPTED_STEP_UNKNOWN_EFFECT with both recovery
choices. Never adopt interrupted git effects. Reject acknowledgements with
retry or budget overrides. Preserve wrapper validation errors as 1 and
provider UNSUPPORTED_OVERRIDE as 2.

Resume ordinarily keeps the ID and skips accepted steps. A positive
max-steps extension after MaxStepsExceeded updates the same recovery
witness. Other failed runs with a budget override derive from the current
step. Retry-failed-step derives from the last failed execution. Both derived
paths preserve history. Reject absent targets and live budget changes.
Print the destination ID diagnostic for retry or budget override. Default
text prints the last accepted value as a string or pretty JSON, null if
absent. JSON carries sessionId, matching session.sessionId, status and
equal rootOutput and output. Preserve run diagnostics and final exits
0 completed, 5 suspended, 3 loop not converging and 1 other failure.

## Checked invariant and persistence

For each command bind store identity, owner, workflow, session, revision,
chain or execution witness, pending key and cancellation state. Reads,
terminal replies and refusals leave durable state unchanged. Every admitted
effect consumes exactly its confirmed predecessor once. A successor keeps
identity and history prefix or creates one fresh correctly linked destination
without replacing the source. Cancellation fences later dispatch. No stale
observation, duplicate delivery or failed publication can claim a new success.

Revalidate under the existing owner before each effect. Reuse guarded
`control_request`, `control_execute`, resumed step driving, progress chain
validation and `rerun_derive_fenced` with final receipt confirmation for
native runs. For SQLite verify header, execution count and witness, ordered
rows, messages, admission and lineage together. Use parameterized Hako
transactions with conditional updates and checked affected counts. Roll
back the entire uncommitted transition on any fault. Keep committed
checkpoints across later failures. Reopen uncertain commits before further
work. Never truncate corrupt history, dual-write independent stores or
repeat an effect on output failure. Reject unprovable joins and unsupported
native evidence explicitly. A native receipt alone lacks full Rust execution
data. Record any remaining coverage gap separately and keep parity open.

## Implementation status

The first increment is partial and parity stays open. It routes the five
verbs, parses their full grammar and reads the configured store without
writing. It serves `step-runs`, `progress`, completed and cancelled replies
of `resume` and `continue`, and the undelivered reply for nonempty input.

Still missing are `rerun`, resume execution, cancel-interrupted, delivery of
continuation messages, the explicit `--store` and `--profile-dir` forms,
native run evidence, the effect proof with its stale revision mutant, and the
multi-step workflow journeys. Every missing effect exits 1 and says that
nothing was changed. The reply for nonempty input does not yet resolve the
workflow first. The message limit also applies to the raw bytes.

## Acceptance plan

1. Add `verify:session-command-parity` to `test` with normal Raven, package,
   Hako and shared CLI build dependencies. Preserve inherited task commands,
   order, assertions, proofs, mutants and counts. Check imports with deps.py
   for the pure package, external replay consumer and runhost. Require the
   production decision in both consumers. Keep GraphQL out of runhost.
2. Under `tests/session_commands` prove the invariant by induction in Lean
   over typed decisions and commit outcomes including refusal, stale revision,
   cancellation, deduplication and fresh child creation. No holes or new
   axioms. Model the same observables independently in Quint. Record op and
   inputs from init onward. Check fixed-seed exploration and require nonempty
   named ITF witnesses for reads, resume, repeat delivery, interrupted cancel,
   retry, both rerun modes, stale owner, rollback and reopen. Replay inputs
   only through production Odin and compare every observable at every state.
   Require a stale-revision bypass mutant to fail on the intended transition
   and the original to pass. Preserve minimized real regressions. The proof
   covers decisions. Native tests establish parsing, storage and process behavior.
3. Run checked and optimized native tests with bad memory fatal and real
   CLI processes in both modes. Resolve the build root before isolating HOME,
   XDG, cwd and temp paths per AGENTS.md. Keep generated traces and binaries
   under .raven. Use synthetic private existing stores and deterministic fake
   agents only. Launch a multi-step workflow, capture returned IDs, stop at
   durable cuts, reopen in fresh processes and compare exact streams, exits,
   provider calls, persisted rows, revisions, status, activity, directory,
   history and lineage. Include multiple workflows, scopes, siblings and
   unrelated untouched records. Pin Rust `tests/integration/cli_session_terminal.rs`,
   `cli_run_overrides.rs`, `cli_list_envelopes.rs` and `cli_gc_retention.rs`
   cases including deleted definitions, entry-step filtering, retired messages,
   repeated input, bounded destination and failed retry output.
4. Cover every flag, order, default and error above. Inject wrong owner,
   definition drift, stale question, partial acknowledgement, contention,
   corrupt middle row, torn tail, overflow, allocation, write and commit
   failures. Verify rollback and restart using independent persisted reads
   and zero unexpected calls. Require both canonical SQLite and explicit
   native journeys. No fixture-specific dispatch or canned output.
5. Verification owns the scoped checks and the five tasks in order, parity,
   maintenance, reports, activity and directory. Retain complete log paths
   and final exits. The coordinator owns full integration. Independent Neon
   review checks hardcoding, readability, behavior and proof and test integrity,
   reports P0/P1 findings and lists remaining gaps separately.
