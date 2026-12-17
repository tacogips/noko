# Workflow compiler implementation

## Terra remaining consumer differentials (stage remains open)

The three differentials left open by the previous increment are now
implemented in `odin/flowplan/consumer/main.odin`, still with no
production compiler or bridge changes:

- Oversize source: a valid literal workflow padded with spaces to exactly
  1,048,576 bytes runs identically through `flowrun.plan_compile` +
  `flowrun.run` and the new compiler bridge (output `x`, one issue); at
  1,048,577 bytes both compilers reject with `Limit`, the new diagnostic
  being `Syntax`/`Limit` at offset 0 with no related location.
- All five `flowrun/tests/check.py` cross-wave join tails are now
  consumer rejections with exact `Role_Conflict` graph diagnostics:
  join to another wave's worker or join (unconditional), and join branch
  into a worker, into a join, and into a worker and a join.
- `compare_advisory_invalid` feeds empty and 4097-byte agent replies
  (Ok completions) through an advisory plan and the finite equivalent:
  both runners fail settlement with no output and two issued steps, the
  recorded disposition stays `Ok`, and the advisory fallback is never
  selected. Only an explicit recoverable disposition converts.

Checked and optimized consumer runs now report
`inspect=12 pure=30 agent=18 wave=4 reject=48 ext=7 preflight=2 conc=1`,
exit 0 (`.raven/flowplan-terra-consumer-remain1.log` and the speed
consumer log under `.raven/flowplan-check.5xdfmsqz/`).
`python -B odin/flowplan/check.py` exited 0 in both modes including
witnesses, replay and mutation controls
(`.raven/flowplan-terra-check-remain.log`). The full `mise run test`
outcome remains the recorded exit 1 at `test:aicli` in
`.raven/flowplan-terra-suite-new.log` (out-of-package pty exhaustion);
it is not a passing suite and was not rerun for this consumer-only
increment. RC1–RC4 and RC6–RC7 consumer cases, the excluded-ID
replacement fixtures (`workflow` gate), P6 service lines 903/905/969
and 1162/1171/1221, and CLI, GraphQL and restart coverage remain
pending downstream. Neither independent gate has accepted this stage;
acceptance remains false.

## Terra consumer matrix completion retry (stage remains open)

This increment closes the remaining identifiable P1-1 consumer gaps from
`review.md` (session-3 rejection) in `odin/flowplan/consumer/main.odin` only;
no production compiler or bridge code changed.

- `inspect_finite` now also inspects the issue-boundary fixture
  (`tests/issue-boundary-local.json`, 2 nodes / 59 steps / 29 fanout edges)
  against the real `flowrun` plan records, in addition to running it at
  budgets 255 and 256.
- `compare_rejection` gained the remaining finite malformed shapes from
  `odin/flowrun/tests/check.py` (`bad_docs`) as differential comparisons
  against `flowrun.plan_compile`, each asserting legacy code, new code,
  phase, exact byte offset and related-location presence: wrong format and
  shell kind (`Unsupported`), label/condition/executable/env/tools fields
  on untaken routes and agent nodes (`Unsupported`), ambiguous two-equality
  branch (`Invalid_Guard` at the second target, related to the first),
  dangling target, unreachable orphan step, literal join (`Role_Conflict`
  with related entry step), concurrency 3, ninth fanout item, escaped NUL
  and null literal text, junk suffix, invalid UTF-8, empty input, a balanced
  depth-64 root array, wrong-namespace entry (node ID used as entry step),
  cross-wave join into another wave's worker, and dynamically built
  4097-byte literal and fanout-item texts. Rejection family count is now 43.
- `compare_unknown_grant` checks that an unknown root field on an agent
  workflow rejects in both compilers before any grant is consulted, and
  that executing the resulting zero handle returns `Internal` with zero
  driver starts and joins.

Evidence (complete foreground logs, checkout-hashed scratch under
`/private/tmp/noko-flowplan-build` via `scripts/odin_paths.py`): checked and
optimized consumer runs report
`inspect=12 pure=29 agent=18 wave=4 reject=43 ext=6 preflight=2 conc=1`,
exit 0 (`.raven/flowplan-terra-consumer-new8.log`,
`.raven/flowplan-terra-speed-current.log`); package tests pass 63 and local
tests 25 in both modes (`.raven/flowplan-terra-current1.log`,
`.raven/flowplan-terra-speed-current.log`); `python -B odin/flowplan/check.py`
exits 0 including witnesses, both-mode replay/consumer and mutation controls
(`.raven/flowplan-terra-check-new.log`); and
`RIELA_WORKFLOW_EXECUTION_ID=noko-flowplan-session-4 sh scripts/verify-design.sh flowplan recheck`
exits 0 (`.raven/flowplan-terra-design-recheck.log`). The full foreground
`MISE_OFFLINE=1 mise run test` for this increment exited 1 after 788.74
seconds at `test:aicli` (`pty.openpty` raised `OSError: out of pty
devices` in `odin/aicli/tests/check.py:352`, after its 36 unit tests
passed); complete log and final status are in
`.raven/flowplan-terra-suite-new.log`. This is a failed integrated suite
outside `odin/flowplan`, not a passing check; prior complete runs failed
the same way at other out-of-package stages (pdfcli AF_UNIX socket bind,
Quint evaluator fetch).

Earlier increments in the dirty tree (already present before this retry)
had closed the other review items: observable inherited-wave parameter
binding with poisoned source/bindings and exact `Invalid_Plan`, both
concurrent completion orders and failing-sibling cases, reversed and shared
agent nodes, agent whitespace/case replies, invalid agent results including
the 4096-byte maximum, cancellation/deadline parity, maximum 196,633-byte
joined output, prefix/constant and advisory comparisons, bounded-loop
comparison against unrolled finite paths, direct preflight parity, two
front-end digest vectors with grant/default/whitespace mutation, concurrent
shared-plan execution with different grants, the graph precedence ladder
through public `compile`, and the hard dimension boundaries in
`plan_test.odin`. This retry verified that state rather than re-claiming it.

Remaining gaps at that point (closed by the next increment above): the
oversize-source differential, four cross-wave join tails, and the
advisory-plus-invalid-output comparison. RC1–RC4 and RC6–RC7
consumer cases, the excluded-ID replacement fixtures (`workflow` gate),
P6 service lines 903/905/969 and 1162/1171/1221, and CLI, GraphQL and
restart coverage remain pending downstream exactly as recorded below and
in `review.md`; package and consumer checks do not establish them. Neither
the independent command gate nor the review gate has accepted this stage;
acceptance remains false pending those gates.

## Terra workflow ID boundary (stage remains open)

The public compiler now has an independent 128/129-byte workflow ID boundary
case in `plan_test.odin`. It checks successful compilation at the limit and
the complete schema diagnostic and zero plan above it. Both checked and
optimized package runs passed 47 tests with memory tracking, exit 0; see
`.raven/flowplan-terra-id-boundary-final.log`. The remaining P1-1 consumer,
precedence, dimension and concurrency matrix and independent gates remain
open. The source mappings, excluded IDs and replacement fixtures, RC1–RC7,
and P6 historical corrections remain recorded below and in `review.md`;
package tests do not establish pending CLI, GraphQL or restart consumers.
The required foreground `mise run test` exited 1 at `test:cliargs` after
437.82 seconds: Quint could not fetch Rust evaluator release v0.8.0 under the
isolated HOME and network restriction. Complete log and final status:
`.raven/flowplan-terra-id-suite.log`. The suite and stage remain unaccepted.

## Terra public compiler precedence retry (stage remains open)

`compile_schema_binding_inheritance_precedence` exercises four faults through
public `compile`, peeling malformed schema, 65 external bindings, a missing
parent and invalid binding text in order. It checks the exact code, phase,
source or binding path, byte offset and absence of a related location. Both
checked and optimized package runs passed 46 tests with memory tracking, exit
0; complete output is `.raven/flowplan-precedence-retry.log`. This is package
coverage, not stage acceptance. The foreground `mise run test` hit its
180-second bound and exited 124; `.raven/flowplan-precedence-suite.log` is
incomplete and is not a passing suite.

The remaining blocking P1-1 consumer inspection, concurrent agent, finite
runner and malformed rejection matrix, plan-1 differential execution and
independent front-end digests remain open. The graph precedence ladder, hard
bounds, direct preflight comparison and shared-plan concurrency also remain
open. RC1–RC7, excluded IDs and replacement fixtures, P6 historical lines and
corrections, and pending CLI, GraphQL and restart consumers remain as recorded
below. Only the independent command and review gates can accept this stage.

## Terra binding redaction retry (stage remains open)

Public `compile` now exercises duplicate bindings and the 270,337-byte
external binding limit with a secret canary, checking that a failed compile
returns no plan and the formatted diagnostic omits the canary. The compiler
package passed 45 tests in each of `-o:none` and `-o:speed`, exit 0; complete
output is `.raven/flowplan-binding-redaction-attempt.log`. The first scratch
attempt was denied at the default build root; the successful run used a
checkout-hashed root under `/private/tmp`.

The foreground `mise run test` timed out after 120 seconds during the design
gate, exit 124, in `.raven/flowplan-binding-redaction-suite.log`; it is not a
passing suite. The independent command and review gates have not accepted this
stage. The review's consumer inspection and runner parity, plan-1 extension,
precedence, dimension boundary and shared-plan concurrency gaps remain open.
RC1–RC7, replacement evidence, P6 corrections and pending CLI, GraphQL and
restart consumers remain as recorded below. These compiler tests do not prove
those downstream outcomes.

## Terra diagnostic redaction retry (stage remains open)

Public `compile` now has formatted-diagnostic canary tests for an invalid
binding name, an unknown binding name and an invalid binding value. The local
production `execute` preflight also checks that duplicate capability
dependencies do not appear in the formatted admission diagnostic. The
independent `check.py` run exited 0 in both Odin modes, including replay,
consumer and pristine/mutant/restored controls; complete output is
`.raven/flowplan-terra-redaction-check-retry.log`, with individual evidence in
`.raven/flowplan-check.tl8dkc46/`. An earlier attempt exited 1 because the
build root was sandbox-denied (`.raven/flowplan-terra-redaction-check.log`).

The foreground `mise run test` retry was interrupted at the silent AI CLI gate;
the attached command exited 130, and the child exit was not recorded. Its
incomplete log is `.raven/flowplan-terra-redaction-suite-retry.log`; it is not
a passing suite. The previous complete suite failure at the PDF CLI socket
fixture remains documented below. These package checks do not establish CLI,
GraphQL or restart coverage. The independent review's consumer parity,
extension, precedence, bounds and concurrency matrix remains open, and neither
command nor review gate has accepted the stage. RC1–RC7, excluded replacement
fixtures and the P6 historical lines and corrections remain as recorded below.

## Terra branch-vector retry (stage remains open)

`lean_branch_public_vectors` checks the reviewed Lean branch vector through
production `compile` and `route`: both declaration orders route green to
step 1 and red to step 2; duplicate equality, duplicate fallback and a shared
target are rejected with `Invalid_Guard` and no plan owner. Both checked and
optimized compiler tests passed (38 tests each, exit 0), with complete output
in `.raven/flowplan-terra-branch-vectors-retry.log`. The initial syntax error
is recorded in `.raven/flowplan-terra-branch-vectors.log` (exit 1).

The foreground `MISE_OFFLINE=1 mise run test` was interrupted after the AI CLI
stage remained silent for several minutes. Its wrapper exited 130 without a
recorded child status; `.raven/flowplan-terra-branch-suite.log` is incomplete
and is not a passing suite. The issue-limit vectors, zero-prefix reconciliation,
complete consumer and adversarial matrix, independent vector execution in
`check.py`, and bridge accessor round trips remain open. Neither command nor
review gate has accepted this stage. RC1–RC7, the historical excluded ID and
replacement fixture, P6 corrections and pending CLI, GraphQL and restart
consumers remain as recorded below. This package test does not establish those
consumer outcomes.



## Terra vector retry (stage remains open)

The production `reserve_span` test now covers an already over-capacity pool
and sequential 3+7 and 3+8 reservations. Public compile, find_node and node
exercise inherited whole-record replacement and dense slot stability, including
an absent lookup. Public compile and project exercise the one-byte prefix with
196633 incoming bytes. The checked compiler package passed 37 tests, exit 0,
`.raven/flowplan-vector-retry-final.log`. A zero-byte parameter binding was
rejected at compile; the zero-prefix Lean vector still needs a valid production
fixture or a reviewed contract reconciliation. The initial failed fixture was
replaced; its result is not a passing check.

The remaining issue-limit and branch vectors, complete differential consumer
and adversarial matrix, and bridge accessor round trips remain open. Neither
command nor review gates have accepted the stage. RC1–RC7, the excluded ID,
replacement consumer and fixture, source mappings, and P6 historical lines and
later corrections remain as recorded in the earlier increments below. These are
package checks; CLI, GraphQL and restart tests remain pending.

The foreground `MISE_OFFLINE=1 mise run test` was interrupted during the
design gate after 85.71 seconds. The wrapper did not record its exit status;
`.raven/flowplan-vector-suite.log` is incomplete and is not a passing suite.

## Terra prefix vector retry (stage remains open)

The production projection fixture now also checks the Lean vector with a
4096-byte prefix and 4096-byte input. Checked and optimized compiler package
tests each passed 34 tests, exit 0, in
`.raven/flowplan-prefix-additional-retry.log`. The first wrapper stopped after
the checked tests because zsh reserves `status`; its incomplete log is
`.raven/flowplan-prefix-additional.log`. The other untested vector cases and
the executable differential matrix remain open. The existing independent
gate does not run these compiler package tests itself; its success alone does
not establish the required Lean/Odin differential check. CLI, GraphQL and
restart consumers, RC1–RC7 and the replacement and P6 outcomes described
below remain pending. No command or review gate has accepted this stage.

The foreground `MISE_OFFLINE=1 mise run test` was interrupted during the
design/proof gate; it exited 130 after 315 seconds. Its captured output and
terminal status are in `.raven/flowplan-prefix-additional-suite.log`. It is
not a passing integrated suite.

## Terra retry: definition-bound precedence (acceptance remains false)

The reviewed schema limit is 16 definitions including the root. The bases loop
now rejects an overflowing definition before reading its fields. The regression
uses 15 valid bases followed by a malformed 16th base and observes Count_Limit
at that object. Compile-time assertions also bind the local bridge's assumed
capacities to the imported flowrun constants. The checked package tests exited
0 (32 compiler tests and 17 local tests), with complete output in
`.raven/flowplan-terra-definition-check.log`. The wave fixture now checks each step and node ID and kind, both item
indices and route fields via flowrun accessors; 17 local tests passed (exit 0)
in `.raven/flowplan-terra-view-roundtrip.log`. A complete round-trip across all
bridge shapes remains open.

The foreground `mise run test` was interrupted after the AI CLI stage
remained silent for several minutes. The wrapper terminated with
KeyboardInterrupt and did not record a child exit status;
`.raven/flowplan-terra-definition-suite.log` is incomplete and is not a passing
suite. Test files changed during that run, so it would not establish a check
of the final source state even if it had passed.

Both blocking findings remain open: the consumer and adversarial matrix is
incomplete, and the five Lean boundary vector sets have not all been exercised
against production Odin. The eight admission cases now run through production compile and admit, and
33 compiler tests passed (exit 0) in `.raven/flowplan-terra-admission-vectors.log`.
The 4096-byte prefix with 192537 and 192538 incoming bytes now exercises
production projection; the first fixture failed compilation (exit 1,
`.raven/flowplan-terra-prefix-vectors.log`) because it used an invalid agent
entry. The corrected fixture passed all 34 compiler tests (exit 0,
`.raven/flowplan-terra-prefix-vectors-retry.log`). The remaining vector sets,
including issue limits and other prefix cases, need explicit production checks. The independent command and
review gates have not accepted this stage. RC1–RC7, P6 line corrections, the
exact excluded ID and replacement fixture, and pending CLI, GraphQL and restart
consumers remain as documented in the bridge increment below. This package test
is not evidence of those consumers.

## Terra independent gate retry (stage remains open)

The current checkout contains `check.py`; the earlier absence reports below
describe earlier attempts. The foreground retry exited 0, with complete output
in `.raven/flowplan-terra-independent-retry.log` and individual command logs in
`.raven/flowplan-check.85m24gg8/`. It ran both local and consumer modes, four
directed replay witnesses, dependency and linkage checks, and four isolated
pristine/mutant/restored replay controls. This script does not yet run the
required Lean/Odin executable boundary vectors or the complete differential
and adversarial matrix, and its success is not stage acceptance. The reviewed
design, proof, command and independent review gates remain authoritative.

The foreground `mise run test` retry was interrupted after the AI CLI stage
remained silent for several minutes. The session terminated but the interrupted
wrapper did not record a child exit status; `.raven/flowplan-terra-independent-suite.log`
is incomplete and is not a passing suite. Earlier complete runs recorded the
PDF CLI socket denial described below.

The bridge evidence and unresolved replacement ID, fixture, P6 corrections,
RC1–RC7 and downstream CLI, GraphQL and restart outcomes recorded below remain
open; the package checks do not establish those consumers.

## Terra retry: cancellation before first issue

The real-runner package fixture `execute_already_cancelled_never_dispatches`
observes Cancelled, zero issues, empty output and no driver start or join when
cancellation is visible at the first scheduler boundary. The checked and
optimized local suites each passed 13 tests (exit 0); complete commands and
output are in `.raven/flowplan-precancel-check.log`. This is an RC5 package
check, not deadline-expiry, partial-write or restart evidence. RC1–RC4, RC6
and RC7 consumer cases, the independent `check.py` and semantic mutation
controls, full differential comparisons, CLI, GraphQL and restart coverage
remain open. The historical paths, replacement ID and P6 line corrections
recorded in the bridge increment below remain applicable. No command or review
gate has accepted this stage.

The independent gate retry exited 2 because `odin/flowplan/check.py` is
absent (`.raven/flowplan-precancel-gate.log`). The foreground offline full
suite exited 1 after 1113.13 seconds when `odin/pdfcli/tests/check.py:248`
could not bind an AF_UNIX socket (`PermissionError`); complete output and
terminal status are in `.raven/flowplan-precancel-suite.log`.

## Terra retry: deadline drain (acceptance remains false)

The independent `local/execute_test.odin` fake-clock fixture tests the real
runner at deadline equality after agent launch: stop precedes physical join,
the borrowed prompt survives until join, and a late success cannot replace the
timeout or publish output. Both Odin modes passed ten local tests each; exact
commands and exit statuses are in `.raven/flowplan-terra-deadline-check.log`.

For RC5, the historical Noko `design-docs/specs/design-workflow-runner.md`
requires verified teardown before retry, and `crates/core/noko-runner/src/runner/execution/support.rs`
rejects timeout routes without verified cancellation. The Riela
`design-docs/specs/design-wall-clock-deadlines.md` and
`Sources/RielaCore/DeterministicWorkflowRunner+StepSupervisor.swift` use
wall-clock deadlines and supervised attempts. This finite local invocation
instead uses the runner's monotonic budget and joins its driver; it does not
implement durable retries or establish wall-clock recovery. RC5's zero-launch
expiry, partial-write and restart consumers remain pending, as do RC1–RC4 and
RC6–RC7, CLI and GraphQL checks, independent `check.py` and mutation controls.
The stage is not accepted by command or review gates.

The foreground `MISE_OFFLINE=1 mise run test` retry was interrupted after
the AI CLI stage stopped producing output for several minutes. The wrapper
exited 130 and did not record a child status; its captured output and terminal
status are in `.raven/flowplan-terra-deadline-suite.log`. This is not a
passing integrated suite. The prior complete socket-denial result remains
documented below.

The internal prepare procedure now owns a source copy and compile scratch.
It checks syntax, closed schema, binding byte limits, inheritance and
parameter references in order. It returns an intermediate representation.
The caller must discard it after lowering or on failure. No effect may be
dispatched from that representation.

The public compile procedure resolves graph references, assigns wave
ownership, checks cycles, reachability and input bounds, then publishes an
immutable owner. Inspection, admission, routing and explicit source export
use the same dense tables. The replay package drives the production compiler,
admit, route and release operations with the actions in model.qnt.

Remaining work includes bridging the real flowrun scheduler in local,
the independent executable consumer and negative and differential controls
in check.py. Use the approved design for authority order, physical join
ownership, scope of recovery and the test matrix. A successful compiler or
replay does not establish actual dispatch or integration.

Checked execution accessors now expose literal and guard operands, wave
items, agent input projections and advisory recovery to the future bridge.
Prefix projection returns two borrowed pieces, which the bridge must copy to
stable per-job storage. Only an explicit recoverable failure can select an
advisory value. The next production dependency is `odin/flowplan/local`:
construct the checked flowrun view and call the real runner, preserving job
storage through physical join. No executable consumer exists yet.

## Terra bridge increment (acceptance remains false)

Independent view checks now cover reversed branch declarations and both exact
match and fallback after releasing the source plan, plus every allocation
failure in view construction. Their results and limitations are in tests.md.
These are package checks; `local.execute` and the consumer remain the next
production dependency, and no command or review gate has accepted the stage.

For the bounded fanout comparison, `riela.tsv` points to
`.raven/durable/evidence.n_3a76_h/riela/design-docs/specs/design-bounded-fanout-join-workflow-execution.md`
and `impl-plans/completed/bounded-fanout-join-workflow-execution.md` under the
same evidence root. Their dynamic JSON-pointer items and branch subpaths are
an alternative to this reviewed finite static-item contract, not evidence of
parity. `Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift` preflights
write ownership, selects a dependency wave, and drains siblings. The archived
Noko `crates/core/noko-workflow/src/validate/fanout_refs.rs` checks each
`includeStepOutputs` reference; that field is not supported by this finite
view and must not silently execute. Execution and unsupported-field consumer
fixtures remain unresolved.

`local/view.odin` constructs an invocation-owned flowrun descriptor from the
checked public plan accessors. It copies IDs and data to a bounded owned pool,
uses dense indices, maps worker follow and fanout items, and clears both
allocations on release. It intentionally never sets `admitted`. The package test
`local/view_test.odin` checks the finite left/right wave against flowrun's actual
accessors; this is a package test, not an execution or parity test. Checked and
optimized test results and full-suite status are recorded in
`.raven/flowplan-terra-bridge-verification.log`.

Next production operation: implement `local.execute` preflight in the reviewed
order, then copy per-agent projected input into stable job slots and forward
completion, recoverable advisory disposition, stop, remaining time and physical
join to the actual `flowrun.run`. Set the view's admitted bit only after complete
conversion and admission. Add allocation-failure and branch conversion tests,
then the external consumer and independent differential, replay and negative
controls. `odin/flowplan/check.py` is still missing. No command or independent
review gate has accepted this stage; proof and model checks do not prove the ABI
copy, allocator lifetime or execution parity.

Evidence reconciliation for this increment: `references.tsv` maps the workflow
runner and config DB designs and `p4a-02-noko-workflow` and
`d39-08-cli-workflow-commands` plans to
`.raven/durable/evidence.n_3a76_h/noko/{design-docs,impl-plans}`; the Rust
inheritance implementation is in the adjacent `crates/core/noko-workflow/src`.
The archived plan's YAML and dynamic policies are alternatives, not instructions
to implement them here: the reviewed closed JSON contract rejects unsupported
fields. `riela.tsv` maps `design-fanout-dependency-waves-and-change-evidence.md`
and `workflow-runner-module-split` to the corresponding
`.raven/durable/evidence.n_3a76_h/riela/{design-docs,impl-plans}`; its actual
`Sources/RielaCore/DeterministicWorkflowRunner+InputFilters.swift` demonstrates
filter/skip semantics that cannot be silently treated as pass. Its dependent
fanout and durable selective retry remain outside this finite bridge.

The capability rows `cli:workflow inspect`, `cli:workflow validate`, and
`cli:workflow run` are historical port classifications, not current shared-plan
consumer evidence. The workflow replacement gate requires an edit, validate,
publish and launch fixture with reload and pinned inputs; no exclusion is
inherited, and those catalog/CLI consumers remain pending. The historical
`service.tsv` server line 903 precedes the owned-ingress correction at 905 and
later correction at 969; plugin line 1162 precedes Gather recovery at 1171 and
correction at 1221. Neither this package test nor the previous compiler tests
establish CLI, GraphQL, service restart or durable dispatch coverage.

RC1 requires pinned history and damaged-history recovery, RC2 suspended-answer
recovery, RC3 bounded handover after prompt overflow, and RC4 ownership-transfer
timer fencing. The shared immutable plan contributes only pinned definition
semantics; their journal, restart and consumer tests are pending downstream and
are not claimed by this increment.

Specific excluded historical ID `vemna-feature:cli-4.md:Part D - resolution,
workflow run, validate/inspect, versions, self-improve` maps to replacement gate
`workflow`: the consumer is the catalog/CLI workflow journey, and the required
fixture edits, validates, publishes and launches fanout while reloading. Its
outcome is unresolved. `cli-differences.tsv` also lists the missing catalog path
`noko workflow versions --before-snapshot` and unlisted `noko gql
workflow-session`; neither is covered by this package test. Deferred catalog
`desktop:workflow-detail` and `desktop:workflows` are separate consumers.

Initial full suite verification exited 1 in `test:cliargs`: the isolated HOME
lacked the cached Rust evaluator, and Quint attempted a forbidden release fetch
(QNT516). The complete log is `.raven/flowplan-terra-bridge-verification.log`.
The offline retry copies the existing cached evaluator into isolated scratch;
its complete log and final command statuses are in
`.raven/flowplan-terra-bridge-offline-verification.log`. Neither suite result
substitutes for the missing flowplan consumer and independent acceptance gate.

The offline retry exited 1 after 1182.86 seconds: `odin/pdfcli/tests/check.py`
line 248 received `PermissionError` binding its AF_UNIX socket. Its full log
and final status are in `.raven/flowplan-terra-bridge-offline-verification.log`.
The two local bridge tests in that log each exited 0. The suite failure is not a
passing check and does not establish CLI or GraphQL coverage for flowplan.

## Terra execution increment (acceptance remains false)

`local/preflight.odin` checks the plan handle, run identity and clock, original
limits, whole-plan capabilities, grant and required callbacks before bridge
allocation or effects. `local/execute.odin` converts the checked records,
passes the authored issue ceiling to `flowrun.run`, and forwards agent jobs via
invocation-owned slots. Each slot holds the projected prompt through the
physical join. The driver reports a separate disposition for each ticket;
only an explicit recoverable disposition can use an advisory value. The
runner still owns issue, routing, settlement, cancellation and drain.

`local/execute_test.odin` exercises a prefix and recoverable advisory through
the real scheduler. `consumer/main.odin` compares code, issue count and output
for `examples/workflows/fanout.json`, a branch and explicit failure at three
issue budgets with the existing `flowrun.plan_compile` and `flowrun.run`.
An additional offline agent comparison drives both schedulers through real callbacks. These ten comparisons do not constitute full differential or integration evidence. Logs for this attempt are
`.raven/flowplan-terra-final-package.log`, `.raven/flowplan-terra-consumer-final.log`
and `.raven/flowplan-terra-suite-current.log`; their final exit lines determine
whether each check completed. A previous scratch attempt failed because the
default build root was not writable; this attempt uses the checkout-hashed root
under `/private/tmp/flowplan-odin`.

Still open: extend the consumer to every supported example, fault precedence,
adversarial limits, cancellation and physical drain, out-of-order completion,
concurrent runs and allocation failures; independently verify and review the
bridge and callback ownership; implement the missing independent `check.py`
and negative controls. Inspect and validate any remaining compiler gaps against
the reviewed design. CLI, GraphQL, persistent restart and the RC1–RC4 consumer
cases remain pending as described above. The comparisons do not prove
parity and no command or review gate has accepted the stage.

Current targeted evidence: the checked and optimized local tests each exited 0
(six tests each), including failures at all five allocations before the first
driver start. The consumer comparison exited 0 for ten finite executions, including one offline agent dispatch.
The dependency helper exited 0 and confirms the consumer transitively imports
flowrun, flowgraph, adapter and Miko; this does not establish headless compiler
or linked-binary dependency checks. See
`.raven/flowplan-terra-dependencies.log`. The Lean theorems and Quint model
remain the prior reviewed artifacts; these bridge changes have no new proof or
fresh replay claim.

The current integrated `mise run test` exited 1 after 1084.53 seconds.
`odin/pdfcli/tests/check.py:248` received `PermissionError` when binding its
AF_UNIX fixture socket. The complete foreground log and final status are in
`.raven/flowplan-terra-suite-current.log`. The PDF CLI package had passed 34
unit tests before that error, but the integrated suite did not pass. The socket
failure is outside `odin/flowplan` and cannot be remedied by changing this
package. Acceptance remains false.

## Terra retry: runner differential increment (acceptance remains false)

The executable consumer now compares terminal cause in addition to code, issue
count and output. For the agent workflow it also compares the real runner and
bridge for successful completion, refusal to start and failed completion, with
independent driver contexts checking the projected prompt and start/join counts.
Checked and optimized consumer runs each reported twelve comparisons and exited
0 in `.raven/flowplan-terra-retry-consumer.log`. These cases do not exercise
concurrent completions, cancellation, all examples, adversarial limits or the
independent `check.py` gate. The remaining consumer, replay negative controls,
CLI, GraphQL, restart and RC1–RC4 cases listed above remain open. No stage
acceptance is claimed.

The retry of `mise run test` ended with terminal status 137 before its wrapper
recorded a child exit; `.raven/flowplan-terra-retry-suite.log` is incomplete
and is not a passing check. The prior complete suite log and its socket failure
remain recorded above. Re-run the complete suite and independent command and
review gates after completing the outstanding consumer and verification work.

## Terra retry: cancellation drain (acceptance remains false)

`local/execute_test.odin` now exercises cancellation after an agent starts
through the actual flowrun scheduler. The test requires one start, a stop
signal before the physical join, one join, an intact borrowed prompt at join,
no output and the Cancelled result. Both debug and optimized local package
checks passed nine tests each; complete commands and statuses are in
`.raven/flowplan-terra-cancel-check.log`. This is a deterministic package
fixture, not a concurrent worker, CLI, GraphQL or restart test. The broader
consumer comparisons, `check.py`, independent negative controls and review
remain open. RC5 still requires deadline and partial-write consumer evidence;
RC1–RC4 and RC6–RC7 remain downstream as recorded above. No acceptance is
claimed.

The foreground `MISE_OFFLINE=1 mise run test` retry, with
`ODIN_BUILD_ROOT=/private/tmp/flowplan-odin` exported and checkout-hashed
scratch, exited 1 after 982.99 seconds. `odin/pdfcli/tests/check.py:248`
failed to bind its AF_UNIX socket with `PermissionError`; the complete log
and final status are `.raven/flowplan-terra-cancel-suite.log`. The integrated
suite is not passing and this failure is outside the authorized package scope.

## Terra retry: refused-start ownership (acceptance remains false)

The bridge now zeroes the projected prompt and clears the slot immediately when
`driver.start` returns false. The driver contract says that refusal means no job
started, so there is no physical join to perform that cleanup. The regression
invokes the production bridge with a refusing driver and checks the slot's
borrowed pointers, input and complete prompt buffer after return. This does not
change the handling of a started job: its input remains live through join.
Checked and optimized local package tests each passed 11 tests, exit 0;
`.raven/flowplan-refused-start-check.log` contains complete commands and output.

The remaining contract is not accepted: the independent `odin/flowplan/check.py`
command is still absent, and the executable comparison still lacks the reviewed
adversarial and extension matrix, independently checked fault precedence,
concurrent completion and mutation controls. RC2 question-contract consumer,
RC5 pre-launch expiry and partial-write/restart, and RC7 review convergence
remain pending; this slot cleanup is a package check only. CLI, GraphQL, P6
service restart and durable recovery are not established. The exact excluded
ID, workflow replacement consumer, required edit/validate/publish/launch and
reload fixture, and unresolved outcome remain recorded in the bridge increment
above. P6 server line 903 and correction lines 905 and 969, and plugin line
1162 and later lines 1171 and 1221, remain applicable but are not satisfied by
this test.

For this retry the pinned Noko `design-docs/specs/design-workflow-runner.md`,
`impl-plans/active/p4-workflow-model-validate.md` and actual
`crates/core/noko-workflow/src/validate/fanout_refs.rs`, and Riela
`design-docs/specs/design-fanout-dependency-waves-and-change-evidence.md`,
`impl-plans/completed/bounded-fanout-join-workflow-execution.md` and
`Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift` were inspected
under their respective `.raven/durable/evidence.n_3a76_h` roots. Riela's
multi-step dynamic branches and dependency wave are an alternative outside this
finite local plan; unsupported fields must be rejected, not dropped. The
current package check observes prompt cleanup, not branch recovery or service
parity. Archived instructions remain historical evidence.

Re-running the prior failing independent command `MISE_OFFLINE=1 mise exec --
python -B odin/flowplan/check.py` confirmed exit 2: the file remains absent.
The complete command output and status are in
`.raven/flowplan-refused-start-gate.log`. Creating an incomplete substitute
would not satisfy the reviewed gate; it remains open.

The foreground `MISE_OFFLINE=1 mise run test` retry stalled without further
output in the AI CLI stage and was interrupted by SIGINT. The Python wrapper
terminated with `KeyboardInterrupt` without recording its child's status;
`.raven/flowplan-refused-start-suite.log` contains the captured output and
interruption marker. It is incomplete and is not passing suite evidence.
The earlier complete suite failure at the sandbox-denied PDF CLI AF_UNIX bind
remains recorded above; it is not a result for this retry.

## Terra retry: cancellation before settlement

The local execution test now completes an agent job successfully and makes
cancellation observable before settlement. The production runner returns
Cancelled without output, joins once and retains the borrowed prompt through
join. Both checked and optimized local runs passed 12 tests (exit 0 each);
`.raven/flowplan-race-check.log` records commands, seeds and full output.
This package fixture contributes to RC5 cancellation ordering; partial-write,
restart and zero-launch deadline consumers remain open. RC2 question recovery
and RC7 review convergence remain pending. It does not establish actual
concurrent completions, CLI, GraphQL or P6 restart coverage. The historical
source mappings, excluded ID and unresolved workflow replacement fixture,
and P6 lines 903/905/969 and 1162/1171/1221 are recorded immediately above.
The independent check.py, full differential and semantic mutation controls,
and command and review gates remain open; this stage is not accepted.

The foreground offline `mise run test` retry exceeded its 180-second bound and
exited 124; it did not complete. Captured output and wrapper status are in
`.raven/flowplan-race-suite.log`. This is not passing suite evidence.

## Terra retry: consumer source ownership and rejection comparisons

The executable consumer now overwrites its copied source after both real
compilers return, then compares the runner results for the fanout, branch and
failure cases. It also compares independently specified compiler outcomes for
malformed JSON, duplicate keys, a missing entry, a cycle and an unsupported
field. The rejected flowplan must have no owner. The self-loop fixture uses a
literal entry: a pass entry fails earlier with `Invalid_Entry`, as required by
the reviewed diagnostic order. Checked and optimized consumer builds each
passed twelve executions and five rejections; complete output and individual
exit statuses are in `.raven/flowplan-consumer-increment.log`.

This increment does not establish the full consumer contract. Record-by-record
inspection, independent fault-precedence and adversarial matrices, extension
equivalents, concurrent completion orders, mutation controls and the absent
independent `check.py` remain open. The approved design and proof remain
unchanged. The historical source paths, alternatives, exact excluded ID and
unresolved catalog/CLI edit-validate-publish-launch-reload fixture, RC2 and RC5
consumer gaps, and P6 historical lines and later corrections remain recorded
above. These are package checks; CLI, GraphQL and restart coverage remain
pending. Neither command nor review gate has accepted the stage.

The required foreground `MISE_OFFLINE=1 mise run test` was stopped by a
60-second timeout during the design-gate stage; the wrapper recorded exit 124
in `.raven/flowplan-consumer-suite.log`. It is incomplete, not passing suite
evidence. A subsequent process inventory was denied by the sandbox, so child
termination beyond the reaped wrapper could not be independently confirmed.

## Terra retry: authority and callback ordering

The public local execution test now repairs missing capability, missing grant,
invalid grant, missing start and missing join in that order. It checks each
result and verifies zero driver starts and joins on every preflight failure.
The checked and optimized package runs each passed 14 tests (exit 0), with
complete output in `.raven/flowplan-authority-check.log`. This is a package
check, not CLI, GraphQL, P6 service restart or durable execution evidence.

The required `mise run test` was bounded at 120 seconds and timed out; its
wrapper recorded exit 124 in `.raven/flowplan-authority-suite.log`. The suite
is incomplete and not passing evidence. The previous complete PDF socket
failure remains documented above. Acceptance remains false: `check.py`, the
full runner differential and adversarial matrix, mutation controls, command
and independent review gates are still missing. RC2 question recovery, RC5
pre-launch expiry and partial-write/restart, and RC7 review convergence remain
pending consumer tests. The Noko and Riela source mappings, rejected dynamic
fanout alternative, exact excluded workflow ID and unresolved edit/validate/
publish/launch/reload fixture, and service historical lines 903/1162 and
corrections 905/969 and 1171/1221 remain as recorded in the bridge increment.
Output appeared after the timeout marker, so termination of all descendants is
not established. The sandbox denied `ps`; the wrapper reaped its direct child,
but descendant termination could not be verified.
# Independent test increment: expiry before issue

The RC5 fixture in `local/execute_test.odin` advances the monotonic clock
between the real runner's initial sample and its first scheduling check to
the exact elapsed deadline budget. It observes Timeout and zero issued jobs,
driver starts, joins or waits. Checked and optimized local package runs each
passed 15 tests; `.raven/flowplan-expiry-check.log` contains their output and
exit statuses. This does not establish wall-clock persistence or the pending
partial-write, restart, CLI and GraphQL consumers. The independent gate,
complete differential matrix, mutation controls and review remain open.
The full offline `mise run test` exited 1 on the PDF CLI fixture's denied
AF_UNIX bind (`.raven/flowplan-expiry-suite.log`); the independent check
exited 2 because `check.py` is absent (`.raven/flowplan-expiry-gate.log`).


## Terra retry: malformed-document and duplicate-key precedence

The real-runner comparison consumer now checks two multi-fault inputs: a
malformed document containing an unsupported field and an incomplete root
containing a duplicate ID key. The legacy compiler returns Invalid_Json and
Invalid_Plan respectively; flowplan returns Invalid_Json and Duplicate_Key,
with no owner in either rejection. Checked and optimized consumer executions
both exited 0, with twelve runner comparisons and seven rejection comparisons;
full output and statuses are in `.raven/flowplan-precedence-retry.log`.

This is a package consumer check, not acceptance. The independent `check.py`,
complete adversarial and extension differential matrix, semantic mutation
controls and independent command and review gates remain open. RC2 question
recovery, RC5 partial-write/restart and RC7 review convergence still require
their downstream consumers. CLI, GraphQL and P6 restart are not established.
The source mappings, dynamic-fanout alternative, excluded ID and unresolved
workflow edit/validate/publish/launch/reload fixture, and P6 lines 903/905/969
and 1162/1171/1221 remain recorded in the earlier bridge increment.

The foreground offline `mise run test` completed with exit 1 after 1155.42
seconds: `odin/pdfcli/tests/check.py:248` was denied an AF_UNIX socket bind.
The complete log and final status are `.raven/flowplan-precedence-suite.log`.
The suite is not passing; this failure is outside the authorized flowplan scope.

## Terra retry: atomic source export

The public export test exercises every short capacity and checks the entire
destination remains unchanged, then checks the exact-capacity copy and guard
bytes after caller source mutation. A separate supplied binding is excluded
from the exported authored bytes. Use after release also fails without a write.
The 29 package tests passed in checked and optimized modes (exit 0 each); see
`.raven/flowplan-export-check.log`. This does not test catalog publication or
independent digest vectors. The independent gate remains absent and exited 2;
`.raven/flowplan-export-gate.log` records the command and result.

The pinned Noko workflow design and D39-08 workflow command plan, together
with `crates/core/noko-workflow/src/validate/fanout_refs.rs`, describe the
historical registry export and indexed validation. The replacement is the
reviewed immutable source export; the old database and wire format are not
required. The pinned Riela fanout dependency-waves design, bounded-fanout plan
and `Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift` describe
dynamic dependency selection and preflight; that alternative is outside this
finite export test and cannot be silently accepted. These files are under the
Noko and Riela evidence roots mapped in the earlier bridge increment.

The excluded ID `vemna-feature:cli-4.md:Part D - resolution, workflow run,
validate/inspect, versions, self-improve` remains unresolved: its replacement
consumer is catalog/CLI, with edit, validate, publish, launch and reload fixture.
RC1 pinned history, RC2 question recovery, RC5 partial-write/restart and RC7
review convergence remain pending. CLI, GraphQL and restart are not package
coverage. P6 server historical line 903 and corrections 905/969, and plugin
line 1162 and later 1171/1221 remain open. The independent differential and
mutation controls, command gate and independent review have not accepted this
stage.

The foreground offline `mise run test` exited 1 after 1012.58 seconds:
`odin/pdfcli/tests/check.py:248` was denied an AF_UNIX socket bind. Complete
output and final status are in `.raven/flowplan-export-suite.log`; this is not
a passing suite and the failure is outside the authorized package scope.

## Terra retry: wave issue budgets

The real-runner consumer now compares budgets 3 and 4 as well as 1, 2 and
256 for the fanout example, branch and failure fixtures. The two additional
fanout budgets cover rejection before the next issue and completion of the
four-issue wave. Both checked and optimized executions passed eighteen runner
comparisons and seven compiler rejections, exit 0; the complete commands and
outputs are in `.raven/flowplan-wave-budget-check.log`. These are differential
package checks and do not independently establish all expected records or the
complete adversarial and extension matrix. The independent command
`odin/flowplan/check.py` remains absent and exited 2; see
`.raven/flowplan-wave-budget-gate.log`. Neither command nor review gate has
accepted the stage.

The evidence mapping and excluded ID, consumer and unresolved fixture recorded
above remain applicable. Noko's `p4a-02-noko-workflow.md` and
`crates/core/noko-workflow/src/validate/fanout_refs.rs` describe the historical
dynamic fanout and indexed validation; Riela's
`design-fanout-dependency-waves-and-change-evidence.md` requires whole-graph
dependency validation. The reviewed finite wave replaces those capabilities
only for its closed inputs; dynamic dependency waves remain unsupported. RC1,
RC2, RC5 and RC7, CLI and GraphQL consumers, and restart coverage remain open.
P6 server line 903 and corrections 905/969, and plugin line 1162 and later
1171/1221, remain downstream gates, not results of this package comparison.

The foreground offline `mise run test` exited 1 after 1199.53 seconds when
`odin/pdfcli/tests/check.py:248` was denied an AF_UNIX socket bind. Its
complete output and final status are in `.raven/flowplan-wave-budget-suite.log`.
This is a failed repository suite, not flowplan acceptance.

## Terra review retry: diagnostic and completion fixes (acceptance false)

The reviewed execution contract says error bytes are never forwarded to the
scheduler and invalid handles identify `config.plan`. `local.complete` now
passes bytes only for Ok or successful advisory recovery; it retains every
other disposition even when supplied more than 4096 bytes. `local.execute`
rejects a nil allocator procedure after preflight. Invalid handles in admit,
route and execution accessors now identify `config.plan`. The non-allocating
8192-byte diagnostic formatter checks enum values, location bounds and a static
field whitelist, and stages output before copying so a short destination or
untrusted field cannot partially write. Tests cover the location, a poisoned
field, a short destination, nil allocator and error payloads of one and 4097
bytes. Package tests passed in checked and optimized modes: 31 compiler tests
and 17 local tests respectively, logs `.raven/flowplan-review-final-check.log`
and `.raven/flowplan-review-local-final.log` (the former includes the initial
local fixture failure; its compiler test exits are zero; the latter records the
corrected local fixture). The formatter still needs the complete canary and
boundary matrix demanded by the review.

The existing `check.py` is present (contrary to older retry notes) but its
precedence control still renames a diagnostic instead of changing the parser's
phase order. The complete independent consumer matrix, Lean/Odin vector
cross-check, semantic precedence control and accessor round-trip checks remain
open, as detailed in `review.md`; no command or review gate has accepted this
stage. RC2 question recovery, RC5 partial-write/restart and RC7 review
convergence remain pending consumer tests. The package checks do not establish
CLI, GraphQL, restart or P6 service behavior. The excluded ID
`vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve`
still needs its catalog/CLI edit, validate, publish, launch and reload fixture;
its outcome is unresolved. The prior evidence mapping and alternatives remain
as recorded above. P6 server line 903 is superseded by corrections 905 and
969; plugin line 1162 is followed by corrections 1171 and 1221. None are
satisfied by these package tests.

The foreground `MISE_OFFLINE=1 mise run test` completed with exit 1 after
1555.44 seconds. `odin/pdfcli/tests/check.py:248` could not bind its AF_UNIX
fixture (`PermissionError`); the complete log and terminal status are in
`.raven/flowplan-review-suite.log`. This repository-wide check failed outside
flowplan and does not establish stage acceptance.

## Terra retry: semantic precedence negative control

The replay control now mutates `tape.odin` at the root trailing-syntax gate,
allowing the malformed `badTail` document to proceed to missing-parent
resolution. The generated witness observes exactly `syntax` versus
`missingParent`; pristine and restored copies pass. All four controls exited 0
in `.raven/flowplan-semantic-controls.log`, with individual build and replay
logs under `.raven/flowplan-controls.0o17og60/`. The independent `check.py`
retry was interrupted before completion during optimized local tests;
`.raven/flowplan-semantic-control-check.log` is incomplete. This fixes one
negative control, not the full diagnostic precedence matrix, Lean/Odin vectors,
or the independent review and command gates. Stage acceptance remains false.

The historical Noko workflow runner design and `p4-workflow-model-validate`
plan map through `references.tsv` to the Noko evidence root, including
`crates/core/noko-workflow/src/validate/fanout_refs.rs`; Riela's fanout
dependency-waves design and bounded-fanout plan map through `riela.tsv` to
the Riela evidence root and `Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift`.
The reviewed bounded plan replaces the finite supported operation; dynamic
dependency waves remain unsupported. The excluded ID
`vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve`
still requires the catalog/CLI edit, validate, publish, launch and reload
fixture; its outcome is unresolved. RC2 question recovery, RC5 partial-write
and restart, and RC7 review convergence remain pending. P6 server historical
line 903 and corrections 905/969, and plugin line 1162 and later 1171/1221
remain downstream gates. This replay check is package evidence, not CLI,
GraphQL or restart coverage.

The foreground `MISE_OFFLINE=1 mise run test` retry was interrupted during
the repository design/proof gate. The wrapper did not record a child exit;
`.raven/flowplan-semantic-suite.log` is incomplete and is not a passing suite.
The earlier complete suite failure at the denied PDF CLI AF_UNIX bind remains
recorded in `.raven/flowplan-review-suite.log` (exit 1).

## Terra retry: projection and issue-limit vectors (acceptance false)

The public compiler/project test accepts 196633 incoming bytes with no prefix
and rejects 196634. The local test runs the eight reviewed caller/authored
budget pairs through compilation and, when compilation succeeds, execution.
Self-loop fixtures check actual Step_Limit and issued counts for the three
valid authored ceilings; invalid authored bounds fail compilation and invalid
caller bounds fail preflight. The 256 default case currently executes only a
one-step sink, so it does not prove 256 issued tickets. Checked and optimized
compiler tests passed 39 each (exit 0), and local tests passed 18 each (exit 0):
`.raven/flowplan-limits-retry.log` and `.raven/flowplan-limits-local-final.log`.
The first local run had a test syntax error; the subsequent fixture initially
formatted JSON incorrectly, recorded in `.raven/flowplan-limits-local.log` and
`.raven/flowplan-limits-debug.log`. Both were corrected. The initial default
scratch root was denied; the successful runs used the checkout-hashed root
under `/private/tmp/flowplan-odin`.

The reviewed independent consumer matrix, forced default-256 issue boundary,
full field accessor round trips, command gate and review remain open. RC1,
RC2, RC5, RC6 and RC7 downstream consumers remain pending. Package tests do
not establish CLI, GraphQL or restart coverage. `references.tsv` maps Noko's
`design-docs/specs/design-workflow-runner.md` and
`impl-plans/active/p4-workflow-model-validate.md` to the Noko evidence root;
`crates/core/noko-workflow/src/validate/fanout_refs.rs` validates referenced
fanout declarations. `riela.tsv` maps Riela's
`design-docs/specs/design-fanout-dependency-waves-and-change-evidence.md` and
`impl-plans/completed/bounded-fanout-join-workflow-execution.md` to the Riela
root, whose `Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift`
selects dependency waves. The bounded finite plan is the reviewed replacement
for supported shapes; dynamic waves remain unsupported. Historical CLI rows
and the deferred workflow surfaces are not established by these tests. The
excluded ID `vemna-feature:cli-4.md:Part D - resolution, workflow run,
validate/inspect, versions, self-improve` still needs the catalog/CLI edit,
validate, publish, launch and reload fixture; its outcome is unresolved.
P6 server line 903 precedes corrections 905/969; plugin line 1162 precedes
1171/1221. These service gates remain open. No stage approval is claimed.

The foreground `MISE_OFFLINE=1 mise run test` retry was interrupted after
prolonged silence during the AI CLI stage. The Python wrapper exited on
KeyboardInterrupt and did not record the child exit status; the incomplete
output is `.raven/flowplan-limits-suite.log`. Sandbox policy denied `ps`, so
descendant termination could not be independently verified. This is not a
passing check. The prior complete repository suite failure at the denied PDF
CLI AF_UNIX bind is recorded in `.raven/flowplan-review-suite.log` (exit 1).

## Terra session 3: independent finite-runner output oracles (acceptance false)

`consumer/main.odin` now compares each real runner independently against five
hand-written output and issue-count oracles: the checked-in fanout, a branch,
a converging fallback, eight repeated/escaped fanout items, and sequential
waves with reordered keys. The source buffer is poisoned after both compilers
return. Checked and optimized consumer builds and executions exited 0; the
complete commands and statuses are in `.raven/flowplan-session3-oracle-final.log`.
This adds five comparisons; it does not complete the independent matrix in
`review.md`, including ticket fields, both agent completion orders, extension
parity, diagnostic paths/precedence and resource limits. No review or stage
acceptance is claimed.

The historical mappings remain: `references.tsv` points to Noko's
`design-docs/specs/design-workflow-runner.md` and
`impl-plans/active/p4-workflow-model-validate.md` under
`.raven/durable/evidence.n_3a76_h/noko/`, with the actual
`crates/core/noko-workflow/src/validate/fanout_refs.rs`; `riela.tsv` points to
`design-docs/specs/design-fanout-dependency-waves-and-change-evidence.md` and
`impl-plans/completed/bounded-fanout-join-workflow-execution.md` under the
corresponding `riela/` root, with
`Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift`. The reviewed
finite immutable plan replaces supported bounded workflows; dynamic waves and
durable recovery remain downstream. The package comparisons demonstrate
finite in-process outputs, not restart behavior.

The excluded `vemna-feature:cli-4.md:Part D - resolution, workflow run,
validate/inspect, versions, self-improve` remains unresolved: the catalog/CLI
consumer must edit, validate, publish, launch and reload the fanout fixture
with pinned run identities. RC1, RC2, RC5, RC6 and RC7 consumer tests remain
pending. The historical P6 server line 903 and later corrections 905/969,
and plugin line 1162 and later 1171/1221, remain service gates; these package
checks do not establish CLI, GraphQL or restart coverage. Capability, CLI
difference and deferred-surface assignments are recorded in `review.md`.

The foreground `MISE_OFFLINE=1 mise run test` completed with exit 1; complete
log `.raven/flowplan-session3-oracle-suite.log`. `odin/aicli/tests/check.py:37`
could not create its fixture under the environment-selected
the checkout-specific Odin build directory (`PermissionError`). The
run used private TMPDIR/TMP/TEMP, but did not override ODIN_BUILD_ROOT for the
child's independent path resolution; a retry should export
`ODIN_BUILD_ROOT=/private/tmp/flowplan-odin` before invoking the suite. This
failure is not a passing check and does not establish stage acceptance.

## Terra retry: issue ceiling and bridge hardening

Acceptance remains **false**: the independent review's P1-1 consumer and
adversarial matrix remains open. The finite fixture
`tests/issue-boundary.json` has 29 waves, 226 worker issues and 30 ordinary
issues. `local/execute_test.odin` checks the default summary limit of 256,
its implicit status, failure at caller budget 255 and success with exactly
256 issues. `local/execute.odin` initializes unknown completion dispositions
as Internal. `local/view_test.odin` adds accessor checks for local routes,
agent and fail nodes. The earlier checked and optimized local run completed
with exit 0 in `.raven/flowplan-boundary-retry.log`; subsequent verification
and suite outcomes are recorded in their own logs.

P1-1 still requires the full `review.md` matrix: inspection and ticket parity,
concurrent completion orders, extension oracles, exact rejection diagnostics,
all dimension and multi-fault ladders, capability shapes, concurrent shared
plan runs, result lifetime and real diagnostic canaries. These are package
consumer obligations, not evidence for downstream CLI, GraphQL or restart
coverage. The exact excluded IDs, historical source mappings, P6 corrections,
RC1/RC2/RC5/RC6/RC7 and pending consumer fixtures remain as recorded above
and in `review.md`; none is accepted by this increment.

The follow-up local checks, including the accessor test, passed 21 tests in
both `-o:none` and `-o:speed` (exit 0; complete log
`.raven/flowplan-local-accessors-retry.log`). The integrated `mise run test`
retry hit its 180-second timeout (exit 124; complete captured log
`.raven/flowplan-suite-terra-retry.log`) while running design checks. It is
not a passing suite or stage gate.

## Terra retry: capability shape preflight

`local/execute_test.odin` now exercises 64 valid unused dependencies and the
65-entry limit through the production execution API. A fault ladder removes
count overflow, invalid ID and duplicate ID in turn to expose unknown role
bits. It checks admission phase, duplicate related indices and zero clock
callbacks on every rejection. Checked and optimized local runs passed 22 tests
in each mode (exit 0); complete log `.raven/flowplan-capabilities-test.log`.
This is package coverage; the remaining P1-1 consumer and adversarial matrix,
independent command and review acceptance remain open. The historical source
mappings, alternatives, excluded IDs and unresolved catalog/CLI fixtures,
RC1/RC2/RC5/RC6/RC7 and P6 historical lines and corrections remain as recorded
above and in `review.md`. CLI, GraphQL and restart coverage remain pending.

The foreground `MISE_OFFLINE=1 mise run test` completed with exit 1 after
1771.17 seconds. The AI CLI checks reached 571 conditions with zero failures;
`odin/pdfcli/tests/check.py:248` then encountered sandbox `PermissionError`
binding its AF_UNIX fixture. The complete log and terminal status are in
`.raven/flowplan-capabilities-suite.log`. The repository suite is not passing.

## Terra retry: replacement, projection and lifetime

Acceptance remains **false**. Public compile and admission now exercise an
inherited reviewer-agent replaced by a literal: its node-only dependency,
reviewer role and agent grant disappear, while the workflow dependency still
requires a grant. Explicit inherited incoming input on the replacement is
rejected as Unsupported. Local execution now tests a parameterized UTF-8
prefix (`猫🙂seed`), a missing parameter reference, and result bytes retained
after releasing the plan. The executable consumer also compares the real
runner and bridge at budgets 255 and 256 on the finite local-dialect fixture
`tests/issue-boundary-local.json`, adapted from the reviewed boundary fixture.
These are package and offline consumer checks, not CLI, GraphQL or restart
coverage. Exact historical source mappings, exclusion IDs, P6 corrections,
and RC1/RC2/RC5/RC6/RC7 assignments remain documented above and in review.md.

P1-1 remains open: inspection and full ticket parity; both concurrent agent
completion orders; agent branch/output, cancellation, expiry and sibling
parity; extension and independent digest oracles; exact rejection locations;
hard dimension and multi-fault ladders; concurrent sharing; and formatted
secret-canary scans still require the specified consumer or package cases.
Only the independent command and review gates can accept the stage.

The foreground `mise run test` retry was interrupted (SIGINT, wrapper exit
130) during design checks; complete captured output and terminal status are
in `.raven/flowplan-implementation-test.log`. This is not a passing suite.
The default build-root attempt also failed with PermissionError before the
suite started; the retry used the checkout-hashed root under `/private/tmp`.

The optimized flowplan package and local package tests and executable consumer
completed with exit 0; full command output and individual exit statuses are
in `.raven/flowplan-current-increment.log`. These checks do not close P1-1 or
replace the independent stage gates.

## Terra retry: independent gate wiring

Stage acceptance remains false. `check.py` now runs the existing package
allocation-failure and reviewed vector tests in both Odin modes itself and
expects the current finite issue-boundary consumer marker. Its foreground run
exited 0; complete output and individual statuses are in
`.raven/flowplan-terra-gate-package-latest.log`. This does not provide the
required direct Lean/Odin differential harness or close P1-1. The existing
review rejection and its consumer matrix, RC1/RC2/RC5/RC6/RC7, excluded IDs,
P6 server line 903 and corrections 905/969 and plugin line 1162 and later
1171/1221 remain as documented above. Package checks do not establish pending
CLI, GraphQL or restart coverage.

The foreground `MISE_OFFLINE=1 mise run test` with writable checkout-hashed
scratch timed out during the design gate, exit 124; complete captured output
and status are in `.raven/flowplan-terra-suite-latest.log`. It is not a pass.

## Terra retry: consumer inspection and agent ticket observations

Acceptance remains false. The real-runner consumer now checks summary, node,
step, edge and ID lookup views for the agent fixture. Both callbacks check the
borrowed step and node IDs while valid; the consumer compares every ticket field
and checks the expected run, serial, step, wave and item. Checked and optimized
consumer builds and runs exited 0; `.raven/flowplan-ticket-inspection.log` has
complete output and statuses. This covers a single ordinary agent, not concurrent
fanout or the full inspection and adversarial matrix in P1-1. The first test
attempt incorrectly retained borrowed bridge IDs beyond the callback; checking
them within the callback fixed the test.

The previous evidence mapping, excluded ID and its unresolved catalog/CLI
fixture, RC1/RC2/RC5/RC6/RC7, P6 historical lines and corrections remain as
recorded above. Package checks do not establish CLI, GraphQL or restart coverage.
Only the command and independent review gates can accept this stage.

The foreground `MISE_OFFLINE=1 mise run test` wrapper hit its 180-second
limit and recorded exit 124 in `.raven/flowplan-ticket-suite.log` during the
design checks. It did not record the suite child's final status and is not a
passing check. Process inspection was denied by the sandbox, so descendant
termination could not be independently verified.

## Terra retry: consumer allocation tracking

Acceptance remains false. The real-runner consumer now runs its comparison
suite using `mem.Tracking_Allocator` and exits nonzero for leaked allocations
or bad frees. `check.py` requires the explicit clean-memory marker in both
checked and optimized builds. The foreground independent package gate exited
0, including both compiler and local test modes, replay and four
pristine/mutant/restored controls; complete log and terminal status are in
`.raven/flowplan-terra-memory-gate.log`, with per-command evidence under
`.raven/flowplan-check.yr3s18su/`. This does not close the P1-1 consumer,
adversarial or Lean/Odin differential gaps in `review.md`.

`references.tsv` maps `design-docs/specs/design-workflow-runner.md` and
`impl-plans/active/p4-workflow-model-validate.md` to the Noko evidence root;
`crates/core/noko-workflow/src/validate/fanout_refs.rs` checks declared fanout
references. `riela.tsv` maps `design-docs/specs/design-fanout-dependency-waves-and-change-evidence.md`
and `impl-plans/completed/bounded-fanout-join-workflow-execution.md` to the
Riela evidence root; `Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift`
selects dependency waves. The bounded immutable plan replaces finite supported
shapes; dynamic waves remain unsupported. The exact excluded IDs, catalog/CLI
consumer fixtures and unresolved outcomes are recorded in `review.md` and
remain open. RC1, RC2, RC5, RC6 and RC7 consumer tests remain pending. P6 server
line 903 precedes corrections 905/969 and plugin line 1162 precedes 1171/1221;
these service gates remain open. Package checks do not establish CLI, GraphQL
or restart coverage. Only the command and review gates can accept the stage.

The foreground `MISE_OFFLINE=1 mise run test` completed with exit 1 after
2105.69 seconds. `odin/pdfcli/tests/check.py:248` was denied an AF_UNIX socket
bind (`PermissionError`); the complete output and terminal status are in
`.raven/flowplan-terra-memory-suite.log`. This repository-wide failure is
outside flowplan and is not a passing suite or stage acceptance.

## Terra retry: aggregate precedence and diagnostic confidentiality

Acceptance remains false. Public compilation now has regression cases for the
simultaneous missing entry and empty nodes/steps ladder, asserting the exact
resolution phase, root field path, closing-brace byte offset and lack of a
related location. Real compile, admit and local.execute failures are formatted
and scanned for synthetic secret values. The checked package run passed 42
tests with exit 0; complete evidence is `.raven/flowplan-precedence-retry.log`.
These cases cover only part of the outstanding precedence and canary matrix;
the consumer, bounds, concurrency, digest and remaining P1-1 obligations in
`review.md` are still open. The defensive merge offset is also unresolved:
its input contains token indices rather than byte offsets, so populating it
requires an explicit source-location input rather than treating an index as
an offset. The pre-existing modification to `odin/flowrun/tests.md` remains
outside this stage and was not changed.

The Noko evidence mapping, Riela alternatives and excluded ID and fixture are
recorded in the preceding retry: finite supported plans replace those runner
shapes, while dynamic waves and the catalog/CLI edit, validate, publish,
launch and reload fixture remain unresolved. RC1, RC2, RC5, RC6 and RC7
consumer checks remain pending. Historical P6 server line 903 is followed by
corrections 905/969; plugin line 1162 is followed by corrections 1171/1221.
These are package tests, not CLI, GraphQL or restart coverage. Only the command
and independent review gates can accept the stage.

The optimized compiler run also passed 42 tests (exit 0), and checked and
optimized local runs each passed 25 tests (exit 0). Their complete logs are
`.raven/flowplan-precedence-speed-suite.log` and
`.raven/flowplan-canary-local.log`, respectively. The first scratch attempt
failed because the default build root was sandbox-denied; the successful runs
used `ODIN_BUILD_ROOT=/private/tmp/flowplan-odin` and checkout-hashed scratch.

The repository-wide `mise run test` was interrupted during the design gate;
the foreground wrapper exited 130 and did not record the suite child's exit.
The captured output and wrapper status are in
`.raven/flowplan-precedence-speed-suite.log`. This is not a completed or
passing suite. The independent command and review gates have not accepted
this increment.

## Terra retry: public digest vectors

Acceptance remains false. The independent test in `plan_test.odin` uses fixed
Python `hashlib` SHA-256 vectors for public compilation with omitted, equal
explicit and overridden parameter defaults. It poisons the original source and
binding buffers and checks public summary and source export. Checked and
optimized package runs passed 43 tests each, exit 0; complete evidence is
`.raven/flowplan-digest-test-final.log`. The initial test build failed on
variable redeclarations (exit 1, `.raven/flowplan-digest-test.log`) and was
corrected. Independent frontend comparisons, source/default/grant mutation
matrix and the remaining P1-1 consumer and adversarial cases remain open.

The prior Noko and Riela source mappings and replacement decisions remain in
the preceding entries and `review.md`: the finite immutable plan replaces
supported finite workflows, while dynamic waves remain unsupported. The exact
excluded workflow IDs and unresolved catalog/CLI fixtures are listed in
`review.md`; no exclusion is inherited. RC1, RC2, RC5, RC6 and RC7 consumer
checks remain pending. P6 server historical line 903 precedes corrections
905/969, and plugin line 1162 precedes 1171/1221. This package test does not
establish CLI, GraphQL or restart coverage. Only independent command and review
gates can accept this stage.

The foreground `MISE_OFFLINE=1 mise run test` retry was interrupted during the
repository design gate. Its wrapper exited 130 without recording the suite
child's exit status; `.raven/flowplan-digest-suite.log` contains the incomplete
captured output. This is not a passing suite. The latest previously completed
suite, `.raven/flowplan-terra-memory-suite.log`, exited 1 at the sandbox-denied
PDF CLI AF_UNIX bind.

## Terra retry: execution diagnostic confidentiality

Acceptance remains false. The local execution test separately supplies invalid
executable, working directory, home and model grant values containing a
synthetic secret, and an invalid capability dependency containing the same
secret. It checks the real failure code and phase and scans each formatted
diagnostic. Checked and optimized local tests passed 25 tests with memory
tracking, exit 0; complete log: `.raven/flowplan-grant-canary.log`. The other
P1-1 consumer, bounds, precedence, concurrency and digest obligations in
`review.md` remain open.

The Noko workflow-runner design and P4 validation plan map through
`references.tsv` to `.raven/durable/evidence.n_3a76_h/noko/`; the Rust
`crates/core/noko-workflow/src/validate/fanout_refs.rs` validates declared
fanout references. The Riela fanout dependency design and bounded fanout plan
map through `riela.tsv` to `.raven/durable/evidence.n_3a76_h/riela/`; its
`Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift` selects dependency
waves. The finite plan replaces supported finite shapes; dynamic waves remain
unsupported. The excluded ID `vemna-feature:cli-4.md:Part D - resolution,
workflow run, validate/inspect, versions, self-improve` still requires the
catalog/CLI consumer to edit, validate, publish, launch and reload a fanout
fixture; its outcome is unresolved and no exclusion is inherited. RC1, RC2,
RC5, RC6 and RC7 consumer checks remain pending. P6 server line 903 precedes
corrections 905/969, and plugin line 1162 precedes corrections 1171/1221.
This is package coverage; CLI, GraphQL and restart coverage remain pending.
Only independent command and review gates can accept the stage.

The foreground `MISE_OFFLINE=1 mise run test` was interrupted during the
design gate. The Python wrapper ended with `KeyboardInterrupt` before recording
the child status; `.raven/flowplan-grant-canary-suite.log` is incomplete and
does not establish a passing suite. The last completed suite and its AF_UNIX
sandbox failure are recorded above.


## Terra omitted aggregate precedence retry

`compile_root_aggregate_precedence` now covers omitted entry, nodes and steps,
including omissions across a root and its inherited base. It asserts a nil plan,
the exact code, resolution phase, source field path, root closing-brace byte
offset and absence of a related location. Checked and optimized package runs
passed 43 tests each (exit 0); complete commands and statuses are in
`.raven/flowplan-terra-omitted-aggregates.log`. This is package coverage only.

The foreground `MISE_OFFLINE=1 mise run test`, with writable exported
`ODIN_BUILD_ROOT` and checkout-hashed scratch, reached its 180-second bound
and exited 124. Its captured output and wrapper status are in
`.raven/flowplan-terra-omitted-suite.log`; it is not a passing suite.
P1-1, direct Lean/Odin differential cases and independent command and review
acceptance remain open. RC2, RC5 and RC7 downstream consumer cases, CLI,
GraphQL and restart checks remain pending; see `review.md` for the source
mapping, exclusion fixtures and historical P6 lines and corrections.
# Retry increment: owned inspection consumer

The external consumer now compiles a parameterized fanout with a workflow
requirement, poisons the source and binding, and checks independent expected
parameter, requirement, item length, fanout and exported-source records. The
checked and optimized consumer binaries produced the expected success and
tracking-allocator output. The optimized wrapper itself exited 1 after the
successful binary because zsh reserves `status`; see
`.raven/flowplan-increment-consumer-speed.log`. `mise run test` was interrupted
with exit 130 after it stopped producing output; its incomplete log is
`.raven/flowplan-increment-mise-test.log`. Neither is stage acceptance.

P1-1 remains open: this is one inspection fixture, not the full finite and
extension matrix, malformed diagnostic and hard-bound matrix, concurrent
shared-plan/preflight comparisons, or independent front-end digest vectors
listed in review.md. CLI, GraphQL, restart and recovery consumers remain
pending. RC2, RC5 and RC7 remain end-to-end obligations, not established by
this package fixture. P6 entry and dispatch gates remain open; service.md
records that server line 903 precedes owned ingress at 905 and the later 969
correction, while plugin 1162 precedes durable Gather at 1171 and correction
1221. The prior review and independent gates are unchanged.

## Terra retry: measured execution allocation failures

`local/execute_test.odin` measures the allocations of a completed production
execution and injects failure at every observed allocation, checking zero
starts and joins, empty output and no live allocations. Both checked and
optimized local package runs passed 25 tests, exit 0; complete output is
`.raven/flowplan-terra-dynamic-allocation-final.log`. This does not close P1-1,
the direct Lean/Odin differential harness or the command and review gates.

The Noko `design-workflow-runner.md` and `p4-workflow-model-validate.md`
evidence and `crates/core/noko-workflow/src/validate/fanout_refs.rs` map
through `references.tsv` to `.raven/durable/evidence.n_3a76_h/noko/`.
The Riela fanout dependency design, bounded fanout implementation plan and
`Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift` map through
`riela.tsv` to the corresponding `riela/` root. The finite plan replaces
supported finite shapes; dynamic waves remain unsupported. Excluded ID
`vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve`
still requires the catalog/CLI consumer's edit, validate, publish, launch and
reload fanout fixture; its outcome is unresolved. No exclusion is inherited.
RC1, RC2, RC5, RC6 and RC7 consumer checks remain pending. P6 server line
903 precedes corrections 905/969; plugin line 1162 precedes corrections
1171/1221. This package check does not establish CLI, GraphQL or restart
coverage. Only the command and review gates can accept the stage.

The foreground `MISE_OFFLINE=1 mise run test` completed with exit 1 after 1709.37 seconds: `odin/pdfcli/tests/check.py:248` was denied an AF_UNIX socket bind. Complete output and final status are in `.raven/flowplan-terra-dynamic-suite.log`. This is not a passing suite or stage acceptance.

## Terra retry: public syntax ceilings

The reviewed syntax invariant is that source and token limits are enforced
before a plan is published, while malformed JSON after token exhaustion
still wins over the token limit. `compile_source_byte_ceiling` compiles a
valid workflow padded to 1,048,576 bytes and rejects 1,048,577 bytes.
`compile_token_ceiling_and_malformed_tail` reaches schema validation at
65,536 tokens, rejects 65,537 valid tokens, and reports invalid JSON for a
malformed tail. These are public compiler tests, not consumer parity.
Checked and optimized package runs each passed 49 tests (exit 0), recorded in
`.raven/flowplan-terra-boundary.log` and
`.raven/flowplan-terra-boundary-speed.log`. The foreground `mise run test`
reached the 180-second timeout (exit 124); its incomplete output is
`.raven/flowplan-terra-boundary-suite.log` and is not a passing gate.

P1-1 remains open: the consumer parity and extension matrix, other hard
bounds, graph precedence, direct preflight parity, and concurrent shared-plan
execution remain outstanding as detailed in `review.md`. The inherited
P2 merge-offset observation remains open; the unrelated flowrun tests file
was not changed by this retry. Existing source mappings and the exact excluded
ID, consumer and unresolved fixture are retained in the preceding retry
report; no exclusion is inherited. RC1, RC2, RC5, RC6 and RC7 downstream
consumer checks remain pending. P6 server 903 predates 905 and 969; plugin
1162 predates 1171 and 1221. Package results do not establish CLI, GraphQL or
restart coverage. Acceptance remains false until the command and independent
review gates pass.

## Terra retry: parser nesting boundary

The public compiler test `compile_nesting_ceiling_precedes_trailing_syntax`
checks a root object with 63 nested arrays against the 64-frame ceiling, then
checks that a 65th open is rejected at its exact byte offset even when the
input also has malformed trailing syntax. The within-limit malformed input
instead reaches the trailing syntax error. Checked and optimized package runs
passed 50 tests each, exit 0, with memory tracking; complete commands and
statuses are in `.raven/flowplan-terra-depth.log`.

This is package coverage only. P1-1's remaining consumer parity, extensions,
hard limits, graph precedence, preflight and shared-plan concurrency remain
open. The source mappings, replacement alternatives and excluded IDs with
their unresolved catalog and CLI fixtures are retained in `review.md` and
the preceding entries. RC1, RC2, RC5, RC6 and RC7 consumer tests remain
pending. P6 server line 903 precedes corrections 905 and 969; plugin line
1162 precedes 1171 and 1221. CLI, GraphQL and restart coverage remains
pending. Only the independent command and review gates can accept the stage.

The foreground offline `mise run test` retry was interrupted during design
checks; the wrapper exited 130 without recording the suite child's status.
Captured output is `.raven/flowplan-terra-depth-suite.log`. This is incomplete
and is not a passing suite.

## Terra retry: inherited wave consumer

`consumer/main.odin` now compares a parameter-bound inherited fanout plan
against a handwritten flattened `noko-local-v1` workflow through the real
`flowrun.run` and `local.execute`, at budgets 1, 2, 3, 4 and 256. It also
checks that the legacy compiler rejects the new format and asserts the exact
successful output and issue count. Checked and optimized consumer builds and
executions passed with zero tracked leaks and bad frees; command output and
statuses are in `.raven/flowplan-inherited-wave.log`.

This one fixture does not close P1-1: the inspection, concurrent agent,
failure, extension, digest, precedence and boundary matrix in `review.md`
remains open. The historical source mappings, alternatives, excluded ID and
replacement fixture recorded above remain applicable; CLI, GraphQL, restart
and RC1, RC2, RC5, RC6 and RC7 consumer cases remain pending. P6 server line
903 precedes corrections 905 and 969; plugin line 1162 precedes corrections
1171 and 1221. The package consumer comparison is not those service checks.
Acceptance remains false pending the command and independent review gates.

The foreground offline `mise run test` timed out after 120 seconds during
design checks; the wrapper exited 124. Its captured output and status are in
`.raven/flowplan-inherited-wave-suite.log`. This is not a passing suite.

## Terra retry: fanout item boundary

The public compiler now has an independent 8/9-item fanout boundary fixture:
eight items compile, while the ninth returns no plan and identifies the exact
item offset and indexed schema path. Checked and optimized package runs each
passed 51 tests with memory tracking, exit 0, in
`.raven/flowplan-terra-fanout-final.log`. This is one package check and leaves
the remaining P1-1 consumer, limit, precedence and concurrency matrix open.

The archived Noko workflow design and validation plan and Rust
`crates/core/noko-workflow/src/validate/fanout_refs.rs`, and the Riela fanout
design and implementation plan and `Sources/RielaCore/DeterministicWorkflowRunner+Fanout.swift`,
are mapped through `references.tsv` and `riela.tsv` to their respective
`.raven/durable/evidence.n_3a76_h/` roots. The finite compiler replaces the
supported finite fanout shapes; dynamic fanout remains unsupported. Excluded
ID `vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve`
remains unresolved for the catalog/CLI consumer's edit, validate, publish,
launch and reload fixture; no exclusion is inherited. RC1, RC2, RC5, RC6 and
RC7 consumer cases remain pending. P6 server line 903 precedes corrections 905
and 969; plugin line 1162 precedes corrections 1171 and 1221. CLI, GraphQL
and restart checks remain pending. Only command and review gates can accept
this stage.

The foreground offline `mise run test` was interrupted after 1032 seconds
while running AI CLI verification and exited 130. Its captured output and
exit status are in `.raven/flowplan-terra-fanout-suite.log`; it is incomplete
and is not a passing suite or command gate.

## Terra retry: P1-1 consumer and boundary matrix (stage remains open)

This retry addresses the blocking P1-1 findings in `review.md` directly.
The executable consumer (`odin/flowplan/consumer/main.odin`, now 1141 lines)
compares the production compiler/bridge against the real current
`flowrun.plan_compile`/`flowrun.run` with per-family counters that fail on
skipped fixtures (inspect=11 pure=29 agent=18 wave=4 reject=19 ext=6
preflight=1 conc=1 in the passing run):

- Inspection of ten finite examples (fanout example, both branch orders,
  fail, escaped items, sequential waves, converged branches, join-to-
  ordinary, agent wave, agent chain) cross-checked summary/node/step/edge/
  item/find/literal/operand/item_text/route accessors against the runner's
  own plan records plus hand-written expected counts, after poisoning the
  mutable source copies.
- Agent branch replies green/Green/`green `/` green`/`green\n`/red in both
  declaration orders with prompt and ticket equality; invalid agent results
  (empty, blank, NUL, invalid UTF-8, 4097 bytes) fail and a 4096-byte reply
  succeeds on both paths; already-cancelled and deadline-expiry parity with
  physical join; concurrent agent fanout in both completion orders and with
  either child failing first (sibling joined, no partial output); the
  maximum 196633-byte joined output from eight 4096-byte control-byte items.
- Nineteen compiler rejections compared against the legacy compiler code
  with exact new code, phase, byte offset, related-location presence and
  canary-free formatted diagnostics: escaped duplicate keys, truncated
  escapes, `otherwise:false`, fractional concurrency, wrong-namespace
  references, invalid entry kind, shared worker, cross-wave local jump to a
  worker, cycle plus disconnected step, unused invalid effect, malformed
  suffix over duplicate keys, and depth-65-before-trailing-syntax.
- `noko-plan-1` extensions against finite equivalents through the current
  runner: observable parameter-bound inherited fanout items with poisoned
  source/bindings and exact legacy `Invalid_Plan`; prefix and constant
  (parameter-bound) projections; advisory recovery converting only a
  recoverable refusal with its recorded disposition; bounded cycles exiting
  exactly on the final unit, refusing one unit fewer, and capped by the
  authored ceiling, with ticket serials mapped onto an unrolled equivalent.
- Extension compile cases: join projection overflow, missing dependency on
  an untaken arm (admission and execution denial with zero dispatches),
  schema validation of a replaced row, escape-decoded alias resolution and
  duplicate alias, inheritance cycle; two-front-end digest checks with an
  independent consumer SHA-256 stream (default/override/whitespace/default-
  mutation relations, poisoned inputs, grant independence); direct
  preflight parity (clock-only, missing clock, denial, malformed grant);
  and two concurrent executions of one immutable plan with different grants
  and independent tracking allocators.
- Package tests now cover the remaining hard dimensions through public
  `compile`: empty fanout items, the 16/17 definition chain, raw nodes and
  steps 512/513, raw transitions 256/257, effective nodes/steps 128/129,
  parameters 64/65, dependency occurrences 256/257, distinct dependencies
  64/65, the exact 270336-byte external binding ceiling plus one byte,
  huge and non-integer decimal tokens, and deep unknown members. The
  graph-phase precedence ladder (non-agent input, cycle, unreachable,
  projection limit, then clean compile) is exercised through public
  `compile` with exact codes, phases, paths and offsets. The review P2
  merge-edge offset is fixed: merged transition records carry their byte
  offset (`Transition_Ref`), with a direct capacity test.

Checked and optimized runs pass: compiler package 63 tests, local package,
replay (4 traces), consumer comparisons with zero tracked leaks/bad frees,
and 4/4 pristine/mutant/restored replay controls, all through
`odin/flowplan/check.py` exit 0 (`.raven/flowplan-terra-p1-check2.log`,
individual logs in `.raven/flowplan-check.kqxi20j7/`). An earlier attempt
failed in check.py's evidence assertion for replay output (exit 1,
`.raven/flowplan-terra-p1-check.log`); the assertion now scopes the
consumer counts line to the consumer target only.

Source mapping, alternatives and exclusions are unchanged from the entries
above and `review.md`: `references.tsv`/`riela.tsv` rows map to
`.raven/durable/evidence.n_3a76_h/{noko,riela}/`; dynamic Riela fanout and
input-filter skipping remain rejected alternatives, never silently dropped;
the exact excluded ID
`vemna-feature:cli-4.md:Part D - resolution, workflow run, validate/inspect, versions, self-improve`
still requires the catalog/CLI edit/validate/publish/launch/reload fixture
and remains unresolved, with no exclusion inherited. RC1-RC7 consumer
cases and the P6 lines 903/905/969 and 1162/1171/1221 corrections remain
downstream obligations; these package and consumer checks do not establish
CLI, GraphQL, service restart or durable recovery coverage. The
independent command and review gates have not accepted this stage;
acceptance remains false until they pass.

The foreground offline `mise run test` completed with `mise_exit=1` after
923.04 seconds: `odin/aicli/tests/check.py` failed at `pty.openpty()` with
`OSError: out of pty devices` in this sandbox. Complete output and final
status are in `.raven/flowplan-terra-p1-suite.log`. That failure is outside
`odin/flowplan`; the integrated suite is not passing and this stage is not
accepted.
