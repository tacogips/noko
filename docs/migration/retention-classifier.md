# Run-end retention and specialist classification

Design only, against ff09d770. Both outcomes remain open. Paths below are relative to
`odin/` unless they start with docs or tests. The command additions are proposals.
The evidence here is source inspection. No gate verdict follows from it.

## What survives the migration

Use the [migration agreement](README.md), [R5](runtime.md#L119), and the
[operation discriminators](parity-runtime.md#L141). The reference tree is
`a5e62e1aa6e2420f1a24de437dcba95ebf516340`. The "ported" rows in
[capabilities.tsv](capabilities.tsv) describe inventory coverage.

* **C470, C1184, automatic-retention.** In that tree
  `crates/core/noko-retention/src/config.rs:154–198` resolves automatic (default true)
  and minutes (default 60). `src/commands/maintenance/gc.rs::run` is explicit collection.
  The reference `crates/core/noko-retention/tests/executor_run.rs:69–114` checks preview
  and mismatched pending cleanup. The interval has no production reader outside the
  configuration code in that tree. There is no demonstrated run-end scheduler to copy.
  The later [owner decision and N1–19](noko-gc.md#L10) require affirmative deletion
  consent. [Section 13](noko-gc.md#L863) leaves automatic runs open.
  Today `cmd/noko/gc_darwin.odin::gc_run` merges both switches, but
  `gcsweep/policy.odin::resolve` returns only category policy. The call to
  `gcsweep/remove.run_store` is in the explicit command. The production exits in
  `runhost/main_darwin.odin:99–147` render and close tracing. Neither they nor
  `planhost/cli/cli.odin:261–295` attempt due cleanup. Session prune, definition
  retention, memory GC and compact each have different authority. The missing link
  is an authorized, interval-limited pass on real completion.
* **C740, C1188, specialist-classifier.** Reference
  `crates/core/noko-specialist/src/router.rs::settle` and `tests/router.rs` decide among
  supplied specialist decisions. The production `src/commands/work/specialist/serve.rs:301–320`
  builds routing from paired flags. There is no production provider of those decisions
  in the reference call path. The execute test cited in [parity-runtime](parity-runtime.md#L175)
  proves completion only. Current `specialist/matrix.odin::matrix_route` recognizes
  controls. `cmd/noko/specialist_matrix_darwin.odin:180–205` builds one fixed payload.
  `specialistmatrix/lanes_darwin.odin:287–298` and
  `specialisthost/matrix_darwin.odin::matrix_route_waiting` apply it to queued work.
  `cmd/noko/specialist_exec_darwin.odin:291–371` uses a binding, payload or fallback.
  None obtains a provider decision. Keep the shipped lease, catalog admission, monitor,
  dispatch and delivery. Add the missing selection between authenticated intake and
  dispatch. [D2 and D3 are separate](parity-plans.md#L213). Tracker ownership stays
  in [serviceoperations](serviceoperations.md#L44). Director budgets remain an
  independent part of the combined parity case.

## R — retention owner

**Invariant.** A normal finish can trigger at most one pass per due target per
interval across processes. Every removal needs standing owner consent for that
target, current policy and all the same live evidence as explicit apply. A failed
maintenance pass cannot change the run outcome.

### Consent and scope

Keep `noko gc`, `noko gc --yes`, `noko gc --dry-run` and the combined dry-run
precedence exactly as shipped. A past one-shot deletion never grants future rights.
Propose one explicit way to record standing `--yes` because existing configuration,
including a checkout's JSON and the old default true, was inert. This is a new
authority decision for review. Without that approval keep automatic deletion closed.

```sh
# HOME/.noko/config.json contains {"retention":{"automatic":true,"minIntervalMinutes":60}}
noko gc --scope user --arm-automatic --yes
noko workflow run --store "$ROOT" --run-id 1 "$FILE"
noko workflow run --store "$ROOT" --run-id 2 "$FILE"
noko gc --scope user --disarm-automatic
```

Arm/disarm only the named user or project scope, one at a time. Require explicit
scope, reject overrides, mixed actions and missing arm confirmation before effects.
Dry-run always observes only. These actions never sweep. Show the resolved targets,
enabled state, interval and consent match in their own report. Disarm must work
even after policy becomes invalid. Under the same target lock clear authorization,
retain the last attempt time and leave the lock file alone. Return the existing GC
usage/policy, runtime or success codes. No background timer or new service.

* R owns `cmd/noko/gc_darwin.odin` and new `gc_automatic_darwin.odin`. Extract the
  current validated inputs and pass body from `gc_run`. Return typed results to
  the existing explicit renderer or a bounded automatic diagnostic. Never synthesize
  argv, invoke the CLI recursively or print a second stdout document.
* Add `gcsweep/automatic.odin` for scheduling from validated Config. Keep
  `decode_file`, `decode_env`, `merge`, `resolve`, category replacement, all keep IDs,
  removed-key rejection, 1–10080 minutes and existing bounds. Resolve user from home,
  project from home then project, then apply environment and finally
  `NOKO_RETENTION_AUTOMATIC` as today. False disables. Missing values use the
  reference defaults behind the consent check. An override can disable or narrow
  authority but cannot arm or expand it. Bind consent to canonical target identity,
  resolved runtime paths and normalized destructive limits including independent
  messages and keeps. Reject changed limits until re-armed. Additional keeps always
  protect. Validate both sources and configtoml before any pass. Reopen and compare
  under lock. Unsafe or ambiguous input skips all deletion.
* Resolve the complete ordinary all-scope target list **before** filtering due
  targets. HOME equal to cwd is user only. The first target owns the shared store
  exactly once. Never hand it to a project when user is disabled, busy or early.
  Bind store authority to the user configuration and resolved database/artifact
  roots. A project arm covers its own logs only. Refuse ambiguous shared ownership.
  Resolve project from the host's canonical launch directory, never a workflow
  payload, child workdir or agent HOME.

### Trigger, exclusion and recovery

1. R adds `cmd/noko/run_retention_darwin.odin`. Have the outer CLI pass an optional
   caller-owned completion bit, initially false, down the existing synchronous call.
   Set it only on a newly produced terminal result after execution and worker join.
   For durable runs use the committed terminal transition in `runhost/execute.odin`,
   surfaced through `runhost/{main,effective,media_binding}_darwin.odin`. A reopened
   terminal snapshot alone cannot set it. Wire file, catalog, direct and named starts
   and resume/continue through `cmd/noko/{main.odin,catalog_run_darwin.odin,direct_run_darwin.odin,package_named_run_darwin.odin,public_workflow_darwin.odin,media_darwin.odin,default_session_darwin.odin}`.
   For `noko workflow run "$FILE"` and the HTTP form carry the actual joined result
   through `planhost/cli/{cli.odin,host_darwin.odin}` and `workflowhttp/cli_darwin.odin`.
   Preserve existing callers via default arguments. Consume once after return,
   report, trace flush and release of run/catalog owners, before process exit.
   Include completed and terminal failed runs. Skip cancellation, stop, waiting,
   validation, status, help, replayed results, nested calls and ambiguous commits.
   Never infer completion from exit zero. No GC import in the engine.
2. R adds `gcsweep/remove/automatic_darwin.odin`. Use one persistent private
   nonblocking flock per target in its private .noko directory, separate from
   the replaceable consent/stamp file. For the shared store serialize by canonical
   database parent and leaf so alternate roots cannot obtain independent intervals.
   Bind the user grant to its HOME. Use the same key for arm, disarm and execution.
   Never hold two target locks together. Require owned private directories, descriptor
   relative no-follow traversal, regular single-link owned files, same device and
   post-lock name/inode agreement as in `locks_darwin.odin`. No creation on an
   unarmed run. Busy skips immediately.
3. Read the bounded versioned record under lock. Absent consent, corrupt, mismatched,
   unreadable or future stamp means no pass. With consent and no previous attempt,
   run immediately. Otherwise require now ≥ previous and checked elapsed seconds
   ≥ minutes × 60. Persist **attempt start** before the first destructive effect
   by private exclusive staging, full write, sync, checked close, atomic replacement
   and parent sync. Fail closed on uncertainty. Hold the lock through cleanup.
   This limits even a failed or killed attempt. A crash after reservation can cost
   one interval. Explicit `gc --yes` remains available and neither reads nor advances
   this throttle. Use existing store, family and log exclusion against manual GC.
4. Reuse `gcsweep/family.odin`, `remove/{facts,store,fences,artifacts,record,logs}_darwin.odin`
   via `run_store` and `remove_logs` with the same limits, clock, kept set, ownership,
   budgets, reclamation and fresh observations. No independent DELETE, vacuum or
   directory walk. Keep session locks, transaction recheck, tombstone/write fences,
   pending cleanup before new work and marker recovery. Protect the full lineage,
   both fanout IDs, live claims, attempts, handovers, pins, baselines and referenced
   rerun evidence. If a reference cannot be resolved, hold the family. Never erase
   native run journals, definitions, memory or generated entries. A native run is
   the trigger. The existing SQLite session families are the collection population.
5. Check stop before reservation, each new family transaction, commit and log removal.
   Thread an optional borrowed stop predicate through remove requests where needed.
   Roll back before commit. After commit leave unfinished artifacts pending and resume
   only with matching ownership. Never clear pending on a refusal. Release locks and
   descriptors on all paths. Use one invocation arena, check every acquisition and
   close, keep errors separate from the saved run exit. Quiet when unarmed. Otherwise
   give a bounded stderr reason and per-target attempted, removed, skipped and pending
   counts without payloads or paths. An attempt stamp never certifies success.

### Offline acceptance

R adds `tests/automatic_retention/check.py` and adjacent Odin decision and fault
tests. Future command `python3 -B tests/automatic_retention/check.py "$NOKO"`.
Use the real public commands above and a fresh process per finish, isolated HOME,
XDG, cwd and runtime paths, and the fixture schemas and byte assertions from
`tests/gcsweep/check.py`. No explicit sweep between seeding and observation.
Use a controlled clock in the test driver only. Compare unarmed, disabled, due,
one second early, equality, backward clock, interval extrema and malformed sources.
Seed another expired family after the first sweep to distinguish throttling from
an empty store. Race two finishes behind a barrier, count reservations and effects,
race manual apply, disarm and a changed plan. Cover standalone, durable, catalog,
resume, failed terminal, suspended, cancelled and already terminal paths.

Age parent and children beside a locked active family, outstanding handover, task,
pin, baseline, independent messages, kept workflow, mismatched pending artifact,
owned and linked logs. Verify exact rows, bytes, protected artifacts, rerun inputs,
resume refusal and unchanged run output/status. Release the last pin and advance
time. Cut at stamp sync, before and after family commit and during artifact cleanup
using the existing remove fault points. Reopen twice, require no early repeat,
no double removal and eventual eligible cleanup. Include invalid bindings, stamp
substitution, failed allocation, full disk and close failures. Repeat the explicit
preview, dry-run plus yes and manual apply controls independently.

## C — classifier owner

**Invariant.** Only a fresh, eligible claim on authenticated unbound work can
select one owner-approved workflow. Neither the message nor the model supplies
launch authority. No classifier result can act as a cancel, change principal,
write a tracker mapping or acknowledge delivery.

### Operator contract

Use one existing published classifier workflow and the normal specialist launch
grant. This reuses the provider adapter, cancellation and joined result bytes.
No provider SDK, callback server, new transport or production canned-result option.

```sh
noko specialist serve --once --transport-config "$MATRIX" --classifier "$POLICY" --state-root "$JOBS" --catalog-root "$CAT" --authorize-launch --claude "$BIN" --home "$PRIVATE"
noko specialist serve --transport-config "$MATRIX" --classifier "$POLICY" --state-root "$JOBS" --catalog-root "$CAT" --authorize-launch --claude "$BIN" --home "$PRIVATE"
noko specialist status "$TASK" --state-root "$JOBS"
noko specialist cancel "$TASK" --state-root "$JOBS"
```

C owns `specialistcli/cli.odin`, new `specialistcli/classifier.odin` and
`cmd/noko/specialist_classifier_darwin.odin`. Add one serve-only option to the
existing leaf parser. Require non-mock Matrix, a complete existing grant and an
explicit private local policy. Reject mixes with fixed workflow, specialist config,
variables, mock, tracker and other transport routes before store mutation or intake.
Keep all old combinations unchanged. No discovery from message, environment or cwd.

Example policy, with the service's existing Matrix account and room identifiers:

```json
{"account":"desk","room":"!desk:example","classifier":"triage","eligible":[{"id":"billing","workflow":"invoice"},{"id":"support","workflow":"help"}],"priority":["support"]}
```

Use the bounded config reader with owner, mode, no-follow and identity checks.
Reject duplicate/unknown keys, noncanonical identifiers, unknown priority entries,
duplicates, empty list, more than 64 candidates or recursive classifier targets.
Use current catalog name and config byte bounds even where smaller. Check scope
against the actual authenticated service. Resolve the classifier and eligible
targets with `specialist_jobs_darwin.odin::job_admit_workflow` and existing root
separation, publication, authority, revision and instance checks. Freeze those
facts and policy digest for the pass. Refuse unavailable or unauthorized entries
before sending any body. Refresh and compare on use. No untrusted specialist config
as instructions. Use `spec_authorize` separately on classifier and destination.
Give that file-private helper package visibility inside `cmd/noko` for reuse.
The classifier grant never bypasses destination checks or supplies a missing grant.

### Confinement of the classifier turn

**Invariant.** Every classifier launch uses the same privately owned, filled,
checked and locked plan and the same validated grant. A missing check means no
launch. The published bytes, catalog identity and destination access never change.

1. In `specialist_jobs_darwin.odin::job_admit_under` use a classifier-only
   admission request. Inspect the original compiled plan before filling and the
   returned plan after recompilation. Require admitted `noko-local-v1`, exactly
   two nodes and two ordinary steps, entry literal with one local edge to a
   distinct terminal agent (`.Finish`), one agent step. Check actual indices,
   kinds, roles and successors. Reject extra nodes, repeated steps, branches,
   fanout, questions, other effects and child calls. An agent cannot carry
   `text` (`flowcore/plan.odin`). Publish fixed instructions including candidate
   IDs in the entry literal followed by a newline and exactly one final
   `{{message}}` line. Require a nonempty prefix and no other placeholder.
   In the classifier path alone, extract that prefix from the decoded literal,
   normalize just its text to the exact placeholder in a temporary canonical
   copy, then use `specialistcli/message.odin::fill_message` with the prefix,
   newline and JSON-quoted body as one string. Require successful replacement,
   unchanged graph and IDs, and exact expected decoded literal after compile.
   Never rescan the body for templates. Refuse overflow or truncation. Ordinary
   workflows retain exact whole-literal substitution with the original body.
2. Follow `agentaccess/agentaccess.odin::resolve` and its test table. Accept
   omission (`.Default`, danger-full-access) or a valid `.Stated` read-only,
   workspace-write or danger-full-access as source only. Require the same pair
   after fill. Reject authored `no-tools`, invalid values and unknown provenance.
   None of the accepted source levels is safe to execute as compiled.
3. On the final classifier plan call `flowrun.plan_lock_access` before use,
   following the narrowing operation in `runhost/access_rule.odin::apply_access_rule`.
   It writes `agentaccess.legacy()` to agent nodes. Treat that internal tag
   solely as the effect of locking. Record the original access and classifier
   restriction separately in the attempt facts. Never fabricate a legacy record.
   Require successful `spec_authorize`, `has_grant`, a valid local specialist
   grant including any standalone node binding, `flowrun.route_expresses(grant.route, .Locked)`
   and no refusal from `flowrun.grant_access_check`. Check the actual agent step
   with `flowrun.plan_step_access` for `.Locked` (a non-agent also reads locked).
   Complete these checks before reservation and repeat the effective checks
   immediately before `flowrun.run`. Any rebuild must repeat admission and locking.
   No unlocked retry, route substitution or shared cached plan. Preserve
   `flowrun/dispatch_darwin.odin::run_grant_step` and `adapter/plan.odin::permission_reason`
   enforcing matching Deny_All, Locked and NoTools through dispatch.

### Selection and custody

1. Keep `specialisthost/matrix_darwin.odin::matrix_accept` atomic with cursor,
   dedupe, principal and continuation. Explicit status and cancel still take the
   current scoped control path and invoke no classifier. In classifier mode pass
   empty fixed routing to the intake lane. Mark new work as requiring classification
   in the same intake transaction. Add a checked additive table in
   `specialisthost/classifier_darwin.odin`, initialized by `store_darwin.odin`,
   keyed by continuation ID with unique task ID. Include source/principal and body
   hash, task version, policy and catalog identities, lease holder/generation,
   phase, bounded outcome and selected ID/pin if any. Bind existing unrouted
   matching work under lease before processing. Never replace a submitted binding,
   prepared/running dispatch, already routed payload or another scope's work.
   Exclude marked rows from `matrix_route_waiting` even after restart.
2. Schedule classification independently of dispatch. `accept_event` stores
   body and route only. `specialisthost/service_darwin.odin::NEXT_JOB` requires
   a text workflow, so neither `spec_service_job` nor repeated generic preflight
   can discover pending work. Keep that dispatch filter intact.

   * Add a separate host lookup joining tasks, intake metadata, continuations
     and optional classification records. Select matching account, room and work
     route, exact source event, queued unowned task, absent workflow key in valid
     work JSON, no binding or dispatch, pending or eligible unmarked work only.
     Handle stranded reservations separately under recovery. Use strictly increasing
     task IDs after an exclusive cursor, at most 200 per page. Exclude durable
     holds and settled decisions before LIMIT. Advance even on a stale row or
     refusal. Copy the cursor before releasing temporary storage. Close the
     statement before admission. Never retain a page across a worker wait.
   * In `specialist_exec_darwin.odin::spec_matrix_pass` after successful intake
     process up to 200 rows by successive one-row lookups before
     `spec_matrix_jobs`. Retain a nonfatal
     refusal through the normal jobs, settlement, renewal and delivery sequence.
     Respect the existing fatal stop rule. No second intake or speculative call.
   * In `specialist_service_darwin.odin::spec_service` keep signal, lane halt,
     lease renewal, `host.change_mark` and 64-row cancel settlement ahead of
     `sp.service_step`. Preserve its 100 ms wait and 30 s held-job retry.
     On Begin reset separate owned classification and dispatch cursors and
     exhaustion flags. On Begin or Continue **before** `host.next_dispatchable`,
     look up one pending row (page size one), advance and process at most one
     classifier turn. After a turn repeat the stop, lane, renewal, mark and
     cancel checks inline before dispatch. If settlement needs another batch,
     remember dispatch is due and resume there after draining. Allow one
     ordinary dispatch lookup per iteration even with a classification backlog.
     A miss on one scan leaves the other active. Sweep holds and call
     `sp.service_pass_end` only after both scans finish. Preserve bounded
     diagnostic suppression and release both cursors on reset and exit.
   * Keep the pass's original mark. Intake commits on another connection,
     including an insert behind either cursor, trigger another pass via
     `specialist/service.odin::service_step`. A selection on this connection
     does **not** change SQLite data_version. On successful selection reopen
     the dispatch scan if exhausted and, if the selected ID is at or behind
     its cursor, schedule a fresh dispatch scan from the beginning after the
     current scan ends, before idle. Coalesce such requests into one flag.
     Never reset classification for a local selection or depend on a later
     event to dispatch it. Non-classifier service keeps its current loop.
   * Force `spec_lease_renew(lease, true)` after preflight. In an immediate
     transaction recheck all lookup predicates, principal, body hash, task
     version, no cancel, policy, exact continuation and unexpired service lease
     holder and generation. Atomically reserve one attempt before provider I/O.
     Only a confirmed commit may launch. Release SQLite before waiting.
3. Extract the joined execution portion of `spec_run` for reuse in
   `cmd/noko/specialist_classifier_run_darwin.odin`. Use the real `flowrun.run`,
   `spec_start/join/cancelled`, configured deadline and existing bounded grant.
   No task claim, completion event or answer publication for this internal turn.
   Keep file-private runner callbacks and their state together in the same
   file as the extracted helper. Expose only that helper within `cmd/noko`.
   Use the existing one-second renewal cadence for the five-second lease while
   polling cancellation. Stop and join on signal,
   timeout, lease/store loss or callback failure. Keep the store on its coordinator,
   worker records stable and borrowed inputs alive through join. Release plans,
   results, poll arena and owned config exactly once. Copy only validated facts
   before result release. Keep all existing provider usage and cleanup obligations.
4. Add pure `specialist/classifier.odin`. Decode the complete successful result
   via strict bounded JSON in `specialistcli/classifier.odin` before any answer
   truncation. Example `[{"specialistId":"support","kind":"claim","reason":"help"}]`.
   Require a single array up to the eligible count, one row at most per ID,
   exact fields, valid UTF-8, no NUL, duplicate keys, trailing bytes or extra
   actions. Keep the existing result bound. Limit reason projection to 512 Unicode
   scalars as in the reference and discard raw text. Reject foreign IDs at the
   provider boundary. The pure settlement still ignores ineligible votes.
   Status/cancel inputs always give status. For work, status plus claim gives
   routing clarification, status without claim gives status, otherwise choose
   the first ranked claimant then lexical ID among ties/unranked. Without claims,
   clarify gives needs clarification, otherwise unclaimed. Only a winning claim
   maps through the frozen eligible list. Never interpret a returned workflow,
   path, command or variables. No fallback on failure.
5. Re-read policy, catalog, lease, cancellation, version, source and attempt
   identity before committing the outcome in one transaction. Store a successful
   selection with the original body and canonical mapped workflow in the existing
   continuation. Keep the job unbound for message filling. Carry the selection
   pin through `spec_prepare`, `spec_pin`, queued preflight and final check.
   In `specialisthost/lifecycle_darwin.odin::start_dispatch` require that exact
   durable selection and current policy/lease for marked jobs inside the claim
   transaction. Explicit execute without that authority and ordinary serve cannot
   consume them. Preserve the normal dispatch lock, version increments, owner,
   launch phases, settlement and head-only delivery. No new dispatch protocol.
6. Persist non-claim outcomes as non-dispatchable with a bounded reason visible
   via status. Use existing principal-scoped status reply for status and a fixed
   clarification or unclaimed reply through the existing outbox, once per event.
   Never run a model-suggested control. Invalid output, provider failure or changed
   authority holds work without sending model text. A once pass reports refusal,
   continuous serve suppresses repeated diagnostics and continues other work.
   Fatal store/allocation errors stop the pass before further effects. Cancellation
   wins and uses existing cancellation settlement. A stale worker cannot publish.
   On reopen reuse a committed selection only after fresh matching admission.
   A stranded reserved turn is indeterminate. Fence it under the successor lease,
   report held and require scoped cancellation and a fresh inbound event to retry.
   Never silently repeat a potentially paid call. For a started dispatch retain
   `recover_orphans` and existing reconciliation. Delivery retries reuse receipts.
   Preserve normal task status fields, exposing classification state only for
   marked tasks. Log IDs, phase and reason codes only, no body, token or raw answer.

### Offline acceptance

C adds `tests/specialist_classifier/check.py` and package decision, storage and
allocation tests. Future command
`python3 -B tests/specialist_classifier/check.py "$NOKO"`. Run public CLI refusal cases
with the ordinary binary. For successful serve paths use the same argv and real
CLI entry including parsing in an Odin test process. As in `tests/matrix/driver/main.odin`,
supply only the scripted loopback TLS server's host grant and private CA via
`matrix_lanes.Settings.test` at `spec_matrix_open` under `when ODIN_TEST`. Keep
the setup alive through lane shutdown. Production always passes nil. Use
`tests/matrix/check.py` sync/send scripts, synthetic tokens, isolated HOME,
cwd, state and catalog, published plans and a private fake executable through
the standard adapter. Have the harness own, bound and reap every process.
Keep policy, work and catalog fixed in two fresh stores, changing only the final
provider bytes. Require one classifier invocation and exactly the chosen invoice
or help effect, original message, matching revision, one dispatch and ordered
principal delivery. The destination answer appears in the existing Matrix
completion notice as `task <task-id> is completed\n\n<answer>`. Check the full
notice in the outbox and on the wire. A lost receipt must retry the same notice
with the same Matrix transaction ID. Inspect DB rows, launch counter and receipt across two reopens.
Repeat in continuous mode and with already waiting work.

* Start continuous serve idle with an empty store. Release one sync work event
  and withhold further events. Block the fake on a barrier, inspect the reserved
  row and workflow-free continuation, then release a claim. Require dispatch
  before the retry interval without another intake commit. Repeat with a
  previously passed dispatch cursor sorting after the winning task ID. At package level
  hold the change mark constant across the local selection. Insert a lower ID
  from another connection during a pass and require discovery on the next pass.
  Put more than 200 held rows before eligible work, interleave ready dispatches,
  and check bounded progress, cancellation settlement and renewal across a TTL.
* Use the recording peer pattern in `tests/full_access/fake.py`. For omission
  and each accepted stated level require exactly the locked classifier arguments
  `["--tools", "", "--permission-mode", "dontAsk"]` from the T13 check in
  `tests/full_access/check.py`, no conflicting flags and exact prompt bytes
  including quotes, newlines and a literal placeholder in the body. Independently
  check destination access is unchanged. Refuse authored no-tools at compilation.
  Exercise missing prefix, extra agent, branch, fanout, changed filled shape,
  wrong standalone binding, missing grant and an unlocked rebuilt plan with
  zero launches. Check the locked route table against `flowrun/access_test.odin`.
  Use a package-level false capability result to exercise denial without
  inventing an unsupported local route or exposing a production override.

Exercise all settlement combinations including priority ties, empty, duplicate,
forbidden, malformed, oversize and truncated results. Assert zero target starts
on every refusal and zero provider calls for controls, missing grant, invalid
policy, wrong scope, already bound work and pre-existing cancellation. Test
cross-principal cancellation, mixed fixed flags, mock and tracker rejection,
catalog substitution, stale task, duplicate event, simultaneous services, slow
turn with renewal, timeout, kill after reservation, lease takeover with late
answer, cancel during classification and during dispatch, failure after selection,
after claim and lost delivery acknowledgement. Reopen with fixed routing and
explicit execute to prove no bypass. Check child reap, no leaked locks or handles,
redaction, no duplicate decisions, effects or replies and progress behind a
held row. Keep legacy explicit, mock, control and no-routing cases intact.

## Integration and outstanding work

R and C can proceed independently. R alone edits the workflow entry and GC files,
`guides/text/{gc,workflow}.md` and GC help. C alone edits specialist files,
`guides/text/specialist.md` and serve help. Document the commands, policy examples,
irreversibility, refusals, scope and restart behavior above. Coordinate C's parser,
`specialist_exec_darwin.odin`, `specialisthost/store_darwin.odin` and specialist
guide hunks with tracker T1/T2. Keep their schema changes additive and independently
openable. Neither lane needs a new top-level verb or shared runtime package.
The integration owner combines public index and ODIN-PACKAGES.md changes,
registers checks and records exact revision, fixture, commands, exit statuses,
complete logs and before/after evidence. No live account, desktop or real HOME.

Before implementation the formal owner should assess reuse of the existing
gcsweep, remove, specialist service, Matrix and dispatch contracts. Cover durable
consent, target exclusion, elapsed-time arithmetic and reservation crash cuts,
including cancellation around deletion. Cover eligible deterministic settlement,
lease-fenced single classification, no dispatch after denial/cancel, stale answer
rejection and recovery across selection, claim and delivery. Require negative
controls for swapped target, early repeat, unauthorized winner and stale owner,
and replay against production decisions. Preserve every existing proof, model,
bound, mutation, replay and gate. In particular keep GC preview/delete, definition
retention, workflow/runhost, specialist lifecycle/catalog/serve, Matrix, package,
help, safety, sanitizers and full integration checks. Implementation, formal work,
offline runs and final verification remain outstanding with their respective owners.
