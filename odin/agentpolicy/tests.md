# Independent test stage re-run (Terra)

The full gate was re-run independently in the foreground with
`ODIN_BUILD_ROOT=$PWD/.raven/build-root python3 -B odin/agentpolicy/check.py`:
exit 0, `PASS: agentpolicy command gate`, zero `FAIL:` lines (complete
log `.raven/agentpolicy-test-stage-check.log`; per-stage logs under
`.raven/agentpolicy-check/control.96o4_ria/`). Observed stage exits:
all five differentials, Lean proof audit, three dependency closures,
Claude fixture and wrapper builds, native suites in both `-o:none` and
`-o:speed` (package 71, worker 50, integration 49, transitiontest 7,
each `All tests were successful`), Quint check, 28 directed runs,
1000 seeded replay traces, 18 trace controls (pristine/mutant/restored),
6 checked-in regression traces, 3 malformed controls (each exit 1 with
`kind DECODE`), settlement controls, and 3 production mutants
(`prod-charged`, `prod-published`, `prod-oom`) failing at the predicted
field with verified restore. The F1–F5 audit found the fixes present in
code (exact closures, paired mutants, full-schema replay with no legacy
fallbacks, launch-marker denials and blocked-write `blocked-ready`
synchronization, `Missing_Authority`/`now_ms`, exhaustive
admission/assessment matrices); no test or production change was needed
this turn. `mise run test` was not run because its PDF listener
conflicts with the no-network scope.

This is package evidence only. RC3/RC5 contributions stand as recorded
in `design-review.md`; RC1, RC2, RC4, RC6, RC7 consumers, CLI, GraphQL
and restart coverage, and P6 teardown/restart gates
(`p6-plugin-host-catalog.md:325`, correction `:1221`) remain pending.
Excluded ID `vemna-feature:agent-gateway.md:15. Tests (\`Tests\`)` and
the other 23 IDs in `design.md` remain unresolved; no exclusion is
inherited. Acceptance remains false pending independent re-review.

# Independent test stage: blocked-write synchronization and malformed traces (Terra)

The independent command-gate re-run first exited 1 in integration
`-o:speed`: `codex_blocked_write_withdrawal_never_publishes` expected one
fixture launch and observed zero
(`.raven/agentpolicy-test-check.log`,
`.raven/agentpolicy-check/control.zk3z0jt6/integration-speed.log`). The
300 ms fixed timer could withdraw before the fixture process started.
The Codex fixture now writes a `blocked-ready` marker just before
stalling, and the withdraw thread polls for that marker (bounded at
900×10 ms, then a 200 ms grace inside the 3 s stall) before
revoking/cancelling; `launch_count` became `marker_count(cwd, name)`.
The single test passed 6/6 runs (3 per mode; logs
`.raven/agentpolicy-test-probes/blocked-{none,speed}-{1,2,3}.log`, all
exit 0).

`check.py` gained three malformed-trace controls against
`finish_refusal.itf.json`: removing `verdict`, adding a `bogus` field,
and replacing an operation with `bogus_op` must each exit 1 with
`kind DECODE` and the exact detail (`Missing_Field: verdict`,
`Unexpected_Field: bogus`, `unknown operation`). The full gate then
exited 0 (`PASS: agentpolicy command gate`,
`.raven/agentpolicy-test-check2.log`; per-stage logs under
`.raven/agentpolicy-check/control.ehibyl9c/`): five Lean/Odin
differentials, proof audit, dependency closures, native suites in both
modes (package 71, worker 50, integration 49, transitiontest 7), Quint
check, 28 directed runs, 1000 seeded replay traces, trace/production
mutants, checked-in traces, settlement controls, malformed controls.
Runs used `ODIN_BUILD_ROOT=$PWD/.raven/odin-builds` after the default
scratch root was denied by the sandbox before any test ran.

This is package evidence only. RC3/RC5 contributions stand as recorded
in `design-review.md`; RC1, RC2, RC4, RC6, RC7 consumers, CLI, GraphQL
and restart coverage, and P6 teardown/restart gates
(`p6-plugin-host-catalog.md:325`, correction `:1221`) remain pending.
Excluded ID `vemna-feature:agent-gateway.md:15. Tests (\`Tests\`)` and
the other 23 IDs in `design.md` remain unresolved; no exclusion is
inherited. `mise run test` was not run because its PDF listener
conflicts with the no-network scope. Acceptance remains false pending
independent re-review.

# Independent uncertainty verification (Terra)

The checked and optimized worker package suites each passed 42 tests with vet
and allocation tracking (exit 0; seeds 137898644532542 and 137962853862277).
Complete foreground logs and commands are in
`.raven/agentpolicy-terra-independent-uncertainty/none.log` and `speed.log`.
The unchanged independent gate exited 1 (`gate.log` in that directory): its
partial replay controls passed, but the Lean/Odin differential, complete
allocation-failure and worker fixtures, full model/replay, and further
negative controls remain incomplete. The stage remains unaccepted.

The uncertainty test exercises the combining helper for four flag combinations;
it does not prove propagation through a real Miko close error and receipt. The
existing unknown-terminal process fixture checks unresolved settlement but does
not assert the reported uncertainty flag. These fixture gaps remain open.
RC3 provider launch and usage recovery, RC1, RC2 and RC4 recovery, CLI,
GraphQL and restart consumer checks remain pending. P6's historical close
failure at `p6-plugin-host-catalog.md:325` and its correction at `:1221`
still require teardown and restart evidence. Historical source mappings,
alternatives and the unresolved exclusion
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)`, provider fixture and
consumer are recorded in `design-review.md`; no exclusion is inherited.
The full `mise run test` was not run because its PDF listener conflicts with
the explicit no-network restriction.

# Expiry before progress delivery (Terra)

The worker test samples an already expired deadline before an event. It checks
that the sink receives nothing, event counters remain zero, later events stay
suppressed, and settlement spends the grant without publication. This is a
package test, not a process fixture or a recovery test.

Checked and optimized worker suites each passed 24 tests with vet and memory
tracking (exit 0; `.raven/agentpolicy-terra-expired-progress/none.log` and
`speed.log`; seeds 118654418089261 and 118734185676112). The unchanged
independent gate exited 1 (`gate.log` in that directory): replay controls
passed, but differential, complete allocation and worker fixtures, full
model/replay, and remaining negative controls remain incomplete. Independent
review is pending and the stage remains unaccepted.

RC3 usage and handover and RC1, RC2 and RC4 recovery remain pending consumer
tests, as do CLI, GraphQL and restart coverage. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` require teardown and
restart evidence. Source mappings, alternatives, replacements and unresolved
excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`, its provider
fixture and end-to-end consumer remain in `design-review.md`. No exclusion is
inherited. `mise run test` was not run because its PDF test opens a listener,
prohibited by the explicit no-network scope.

# Public pre-clock cancellation (Terra)

The public transition test resolves an authorized route, issues and reserves its
one-use grant, then cancels before starting the clock. It checks rejected
dispatch, no charge, publication or usage, spent authority, released borrowed
pointers and inert repeated settlement. This is package coverage; it does not
count fixture process launches or establish recovery across restart.

Checked and optimized transition suites each passed six tests with vet and
memory tracking (exit 0; `.raven/agentpolicy-terra-public-preclock/none.log` and
`speed.log`). The unchanged independent gate exited 1 (`gate.log` in that
directory): replay controls passed, while Lean/Odin differential, complete
allocation and worker fixtures, full model/replay and remaining negative controls
are incomplete. Independent review is pending; the stage is unaccepted.

RC3 usage and handover and RC1, RC2 and RC4 recovery remain pending consumer
tests, as do CLI, GraphQL and restart coverage. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` require teardown and
restart evidence. Source mappings, alternatives, replacements and unresolved
excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`, its provider
fixture and end-to-end consumer remain recorded in `design-review.md`; no
exclusion is inherited. `mise run test` was not run because its PDF test opens a
listener, prohibited by the explicit no-network scope.

# Pre-launch cancellation borrow settlement (Terra)

The package test now cancels a controlled reservation before the control clock
or driver starts. A stale settlement leaves both borrowed owners and state
unchanged; valid settlement spends the grant, releases both pointers and
produces no charge or publication. Repeated settlement remains inert. This is
package coverage, not an independent process launch count or recovery test.

Checked and optimized package suites each passed 60 tests with vet and memory
tracking, exit 0 (`.raven/agentpolicy-terra-prelaunch-borrow/none.log` and
`speed.log`). The unchanged independent gate exited 1 (`gate.log` in the same
directory): replay controls passed, but the Lean/Odin differential, complete
allocation-failure and worker fixtures, full model/replay and further negative
controls remain open. Independent review is pending; this stage is unaccepted.
The initially rejected shell command did not run any verification.

RC3 usage and handover and RC1, RC2 and RC4 recovery remain pending consumer
tests, along with CLI, GraphQL and restart checks. P6's historical close failure
at `p6-plugin-host-catalog.md:325` and correction at `:1221` still require
teardown and restart evidence. Source mappings, alternatives, replacement
choices and the unresolved excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` and its provider fixture and end-to-end consumer are documented in
`design-review.md`. No exclusion is inherited. `mise run test` was not run
because its PDF test opens a listener, forbidden by the no-network scope.

# Fresh assessment combinations (Terra)

The production `assess` test covers all 16 combinations of fresh Available or
Limit_Hit source status, measured or empty credits, and no windows, an expired
exhausted window, an expired exhausted plus live positive window, or a live
exhausted window. It checks status, remaining capacity, credit presence and
expiry. This is native package coverage, not a Lean/Odin differential.

Checked and optimized package runs each passed 56 tests with vet and memory
tracking, exit 0; complete commands, seeds and output are in
`.raven/agentpolicy-terra-fresh-table/none.log` and `speed.log`. The unchanged
independent gate exited 1 (`.raven/agentpolicy-terra-fresh-table/gate.log`):
Lean/Odin differential, complete allocation-failure and worker fixture coverage,
full model/replay and remaining negative controls are incomplete. Independent
implementation review is pending; the stage remains unaccepted. The reviewed
proof now specifies empty credits, explicit Limit_Hit and active exhaustion;
this test does not establish a differential against it. `mise run test` was not
run because its PDF test opens a listener, prohibited by the no-network scope.

RC3 usage and handover, RC1, RC2 and RC4 recovery, and CLI, GraphQL and restart
consumer tests remain pending. P6 `p6-plugin-host-catalog.md:325` and its later
correction at `:1221` still require teardown and restart evidence. Historical
source mappings, alternatives and replacement decisions are in
`design-review.md`; excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` still requires its provider fixture and end-to-end consumer. No
exclusion is inherited.

# Independent terminal-evidence replay controls

Three independently constructed replay fixtures cover refusal, truncation, and
missing terminal evidence. Each dispatches, rejects a stale settlement, then
settles the matching owner with a spent grant, unresolved outcome, no usage or
publication, and checks that a duplicate success cannot change the result.
The production replay build and each pristine and restored trace exited 0; a
mutated expected publication exited 1 at the intended step and field for each
case. These are trace mutations, not production-code mutations or exported
Quint traces. Complete log: `.raven/agentpolicy-terra-terminal-evidence/verification.log`
(wrapper exit 0).

The unchanged independent gate exited 1 (`.raven/agentpolicy-terra-terminal-evidence/gate.log`):
Lean/Odin differential, complete allocation-failure and worker fixture coverage,
full model/replay and further negative controls remain open. Independent review
remains pending. The assessment design/proof discrepancy is unresolved.
RC3 usage and handover and RC1, RC2 and RC4 recovery remain pending consumer
tests, as do CLI, GraphQL and restart checks. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` require teardown and
restart evidence. Source mappings, alternatives and replacement IDs remain in
`design-review.md`. The full `mise run test` was not run because its PDF
listener conflicts with this turn's explicit no-network restriction.

# Text allocation sweep spent-grant reuse

The Claude and Codex text-output allocation sweeps now retry each spent grant
with a fresh control. They require Duplicate, an unstarted control, no charge,
output, publication or committed usage on reuse. This is package fixture
coverage and does not independently count process launches.

Checked and optimized integration runs each passed 21 tests with memory tracking
(exit 0; `.raven/agentpolicy-terra-text-reuse/none.log` and `speed.log`). The
unchanged command gate exited 1 (`.raven/agentpolicy-terra-text-reuse/gate.log`):
its partial replay controls passed, but Lean/Odin differential, complete
allocation and fixture coverage, full model/replay and further controls remain
open. The assessment design/proof discrepancy and independent review remain
open; the stage is unaccepted. The first scratch wrapper was rejected before
execution and is not verification evidence.

RC3 handover and usage replay, RC1, RC2 and RC4 recovery, CLI, GraphQL and
restart consumer tests remain pending. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` require teardown and
restart evidence. Source mappings, alternatives, replacement IDs and unresolved
fixtures remain in `design-review.md`. The full `mise run test` was not run
because its PDF listener conflicts with the explicit no-network scope.

# Stale permission and sink replay controls

Two independently constructed traces dispatch, deliver a permission denial or
closed-sink observation with a stale ticket, then settle successfully. The
production replay preserved the running state, event count and authority, and
published only the valid owner's result. Each pristine trace and restored trace
exited 0; changing the stale observation's expected `stopped` field caused exit
1 with the exact step 2 mismatch. These are trace mutants, not production-code
mutants. The foreground control wrapper exited 0; complete commands, traces and
logs are in `.raven/agentpolicy-terra-stale-permission/`. The unchanged command
gate exited 1 (`gate.log`): differential, full allocation and fixture coverage,
model/replay and further controls remain open. Independent review remains pending.

This is package replay evidence. RC3 handover and usage replay, RC1, RC2 and
RC4 recovery, CLI, GraphQL and restart consumer tests remain pending. P6's
historical close failure at `p6-plugin-host-catalog.md:325` and correction at
`:1221` require teardown and restart evidence. Source mappings, alternatives,
replacement IDs and unresolved fixtures remain in `design-review.md`. The
full `mise run test` was not run because its PDF listener conflicts with the
explicit no-network scope.

# Failed-terminal spent-grant usage receipt

The existing offline Codex failed-terminal allocation sweep now checks that
every reuse of the spent grant returns an empty usage receipt, alongside its
existing Duplicate, no-progress, no-charge and no-publication assertions.
This is a package fixture check; it does not count process launches.

Checked and optimized integration runs each passed 21 tests with memory
tracking (exit 0): `.raven/agentpolicy-terra-failed-reuse-usage/none.log` and
`.raven/agentpolicy-terra-failed-reuse-usage/speed.log`. The independent gate
exited 1 (`.raven/agentpolicy-terra-failed-reuse-usage/gate.log`): partial
replay controls passed, but Lean/Odin differential, complete allocation and
fixture coverage, full model/replay and further controls remain incomplete.
The assessment design/proof discrepancy and independent review remain open;
the stage is unaccepted. The first scratch setup was denied before any test.

RC3 handover and usage replay, RC1, RC2 and RC4 recovery, and CLI, GraphQL
and restart consumer tests remain pending. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` require teardown
and restart evidence. Source mappings, alternatives, replacement IDs and
unresolved fixtures are retained in `design-review.md`. The full `mise run
test` was not run because its PDF listener conflicts with the no-network scope.

# Unknown terminal allocation and spent-grant reuse

The unknown-terminal allocation sweep now retries each spent grant with a fresh
control. It requires `Duplicate`, no progress callback, an unstarted control,
and no returned output, charge, publication or committed usage. This observes
the package boundary; it does not independently count process launches.

The integration suite passed 20 tests in each mode with vet and bad-memory
tracking: checked exit 0, seed 103235601938294, complete log
`.raven/agentpolicy-terra-terminal-reuse/none.log`; optimized exit 0, seed
103281582581150, complete log `.raven/agentpolicy-terra-terminal-reuse/speed.log`.
The unchanged independent gate exited 1 (`.raven/agentpolicy-terra-terminal-reuse/gate.log`):
its partial replay controls passed, but the Lean/Odin differential, complete
allocation and fixture coverage, full model/replay and further controls remain
open. Independent review is pending and the stage remains unaccepted.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart checks. The P6 historical close
failure at `p6-plugin-host-catalog.md:325` and later correction at `:1221`
still require teardown and restart evidence. Source alternatives, replacement
IDs, consumers and unresolved fixtures remain in `design-review.md`. The full
`mise run test` was not run because its PDF test opens a listener, prohibited
by the no-network instruction.

# Malformed usage allocation receipt

The existing Codex malformed-usage allocation sweep now also requires every
receipt to contain zero usage, including injected failures. The existing checks
already require spent authority, no committed usage and cleared borrowed owner
pointers. This checks an offline package fixture, not recovery or service.
Checked and optimized integration runs each passed 19 tests (exit 0;
`.raven/agentpolicy-terra-usage-sweep/retry-none.log` and `retry-speed.log`).
The initial runs exited 1 (`none.log`, `speed.log`): an overly strong assertion
incorrectly required exactly one driver attempt and invalid usage even when
allocation failed earlier; the reviewed contract preserves those independent
facts. The unchanged independent gate exited 1 (`gate.log`), with replay
controls passing but differential, complete allocation and fixture coverage,
model/replay and further controls incomplete. It ran before the assertion was
narrowed; the gate does not exercise this fixture. Independent review remains
pending and the stage is unaccepted.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart checks. The P6 historical close
failure at `p6-plugin-host-catalog.md:325` and correction at `:1221` still
require teardown and restart evidence. Source alternatives, replacement IDs,
consumers and unresolved fixtures remain in `design-review.md`. The full
`mise run test` was not run because its PDF test opens a listener, prohibited
by the no-network instruction.

# Unknown terminal receipt and reuse

The offline Codex unknown-terminal fixture now independently checks that the
receipt exposes neither borrowed authority pointer and that a second execution
with the spent grant and a fresh control returns `Duplicate` without further
progress, output, or committed usage. This is a process-fixture check of I2–I5,
not a recovery or service test. Checked and optimized integration runs each
passed 17 tests with memory tracking (exit 0; complete logs
`.raven/agentpolicy-terra-unknown-terminal/none.log` and `speed.log`). The
unchanged command gate exited 1 (`.raven/agentpolicy-terra-unknown-terminal/gate.log`):
its replay controls passed but the Lean/Odin differential, complete allocation
and fixture coverage, full model/replay and further controls remain open.
Independent review remains pending; the stage is unaccepted.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart coverage. P6's historical close
failure at `p6-plugin-host-catalog.md:325` and correction at `:1221` still
require teardown and restart evidence. Source alternatives, replacement IDs,
consumers and unresolved fixtures remain in `design-review.md`. The full
`mise run test` was not run because its PDF check opens a listener, prohibited
by the explicit no-network scope.

# Independent event accounting replay

The directed trace `replay/tests/event-limit.itf.json` dispatches, accepts one
1 MiB event, rejects a stale event unchanged, stops on an over-limit event and
settles a valid returned result without publication. The production replay
build and four pristine and restored replays exited 0. Separately changing
`events`, `bytes`, `stopped`, or `published` in the final expected state
produced exit 1 and the exact step 5 field mismatch. These are trace mutants,
not production-code mutants. Complete logs and generation commands are in
`.raven/agentpolicy-terra-event-control/`; the wrapper exited 0. Its first
scratch setup failed with permission denied before verification; the successful
run used checkout-hashed scratch under `/private/tmp/noko-agentpolicy-builds`.
The unchanged independent gate exited 1 (`gate.log`): Lean/Odin differential,
complete allocation and fixture coverage, full model/replay and further
negative controls remain open. Independent review has not accepted the stage.

This is a package replay check. RC3 handover and usage replay, RC1, RC2 and RC4
recovery, and CLI, GraphQL and restart consumer tests remain pending. The P6
close failure at `p6-plugin-host-catalog.md:325` and correction at `:1221`
still need teardown and restart evidence. Source mappings, alternatives, exact
replacement IDs and unresolved fixtures are in `design-review.md`. The full
`mise run test` was not run because its PDF test opens a listener, prohibited
by this turn's no-network constraint.

# Borrowed control receipt boundary

Independent assertions now require the worker receipt to clear both borrowed
control and grant pointers on success, pre-dispatch stops, driver failure, and
the invalid structured-result allocation sweep. These are package and offline
process fixture checks, not proof of all receipt paths or recovery behavior.

With checkout-hashed scratch, vet, one thread and allocation tracking, worker
tests passed 22 cases in checked and optimized modes and integration tests
passed 16 cases in both modes (all exit 0). Complete logs, including seeds and
exit statuses, are under `.raven/agentpolicy-terra-control-receipt/`. The first
scratch setup was denied before tests ran. The independent command gate exited
1 (`gate.log`): the Lean/Odin differential, complete allocation and fixture
coverage, full model/replay and further controls remain open. Independent review
is pending and this stage remains unaccepted.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests; CLI, GraphQL and restart checks are also pending. The P6 close
failure at `p6-plugin-host-catalog.md:325` and correction at `:1221` still
require teardown and restart evidence. Source mappings, alternatives, exact
replacement IDs and unresolved fixtures remain in `design-review.md`. The full
`mise run test` was not run because its PDF test opens a listener, prohibited
by the no-network scope.

# Duplicate settlement terminal replay

An independently constructed ITF trace mirrors `duplicate_finish_run`: dispatch,
successful settlement, duplicate settlement with invalid output, then stop and
dispatch attempts. The production replay preserved the published, spent, charged
terminal state at every step. Build, pristine replay and restored replay exited 0;
a trace mutant claiming that the final dispatch removed publication exited 1
with the intended step 5 `published` mismatch. Logs and traces are under
`.raven/agentpolicy-terra-terminal-stutter/`. This is a manually constructed
trace, not an exported Quint trace or a production-code mutation.

The independent command gate exited 1 (`gate.log`): Lean/Odin differential,
complete allocation and fixture coverage, full model/replay and further controls
remain open. Independent review remains pending; the stage is unaccepted. The
first scratch setup failed with permission denied before any verification; the
successful run used a checkout-hashed directory inside the writable build root.
RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, along with CLI, GraphQL and restart coverage. P6's historical
close failure at `p6-plugin-host-catalog.md:325` and correction at `:1221`
still require teardown and restart evidence. Source mappings, alternatives,
replacement IDs and unresolved fixtures remain in `design-review.md`. The full
`mise run test` was not run because its PDF test opens a listener, prohibited
by the no-network instruction.

# Stale invalid event replay

The partial lifecycle model now has a directed stale-owner invalid-event run:
after dispatch, the event must leave the run running and unstopped, and the
owner can still settle a valid returned result. The same inputs passed through
the production replay with an independently constructed ITF trace. This checks
the package transition and replay, not a process or recovery consumer.

Quint validation, all six Rust-backend directed runs, replay build and the
directed production replay each exited 0; complete logs and trace are in
`.raven/agentpolicy-terra-stale-event/`. The independent command gate exited 1
(`gate.log` in that directory): differential testing, complete allocation and
fixture coverage, full model/replay and further controls remain open. The
first scratch setup was rejected before verification and is not evidence.
Independent review is pending; the stage remains unaccepted.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart checks. P6's historical close
failure at `p6-plugin-host-catalog.md:325` and correction at `:1221` still
need teardown and restart evidence. Source mappings, alternatives, exact
replacement IDs, consumers and unresolved fixtures remain in `design-review.md`.
The full `mise run test` was not run because its PDF test opens a listener,
prohibited by the no-network constraint.

# Revocation during progress delivery

An independent worker callback test revokes authority inside a successful
progress sink. The worker latches `Revoked`, rejects a late event without
incrementing counts, and settles the returned attempt as charged and
unresolved with the grant spent and output withheld. This exercises the
package callback and settlement boundary, not a process or recovery test.

With checkout-hashed scratch, vet and memory tracking, 22 worker tests passed
in checked and optimized modes (exit 0; complete logs
`.raven/agentpolicy-terra-progress-revoke/none-retry.log` and `speed-retry.log`).
The first wrapper stopped before recording an exit status because `status` is
read-only in zsh; its `none.log` is not complete verification evidence. The
independent command gate exited 1 (`.raven/agentpolicy-terra-progress-revoke/gate.log`):
partial replay controls passed but the Lean/Odin differential, complete
allocation and fixture coverage, full model/replay and further controls remain
open. Independent review remains pending, so the stage is not accepted.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart checks. P6's historical close
failure at `p6-plugin-host-catalog.md:325` and correction at `:1221` still
need teardown and restart evidence. Source mappings, alternatives, exact
replacement IDs, consumers and unresolved fixtures remain in `design-review.md`.
The full `mise run test` was not run because its PDF test opens a listener,
prohibited by the no-network constraint.

# Independent workspace path substitutions

The worker host-binding test now substitutes cwd, HOME and CODEX_HOME one at a
time, with each alternative independently accepted by resolve. Each must be
rejected as stale before the clock, leaving the grant and control unchanged;
the original owner then spends the grant by cancellation. This is a package
test, not CLI, GraphQL or restart evidence.

With checkout-hashed scratch, vet and memory tracking, all 20 worker tests
passed in checked mode (exit 0, seed 98221224471121,
`.raven/agentpolicy-terra-path-bindings/none.log`) and optimized mode (exit 0,
seed 98255918931794, `.raven/agentpolicy-terra-path-bindings/speed.log`). The
independent command gate exited 1 (`.raven/agentpolicy-terra-path-bindings/gate.log`):
partial replay controls passed, but the Lean/Odin differential, complete
allocation and fixture coverage, full model/replay and further controls remain
open. The assessment/proof discrepancy and independent review remain open.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart checks. P6's historical close
failure at `p6-plugin-host-catalog.md:325` and correction at `:1221` still
require teardown and restart evidence. Source mappings, replacement IDs,
consumers and unresolved fixtures remain in `design-review.md`. The full
`mise run test` was not run because its PDF check opens a listener, prohibited
by this task's no-network constraint. The stage remains unaccepted.

# Invalid event after valid progress

The production worker's emit path now has an independent test of a valid
text event followed by an invalid Miko event kind. The first event is counted
and forwarded once; the invalid event is neither counted nor forwarded, and
settlement retains `Protocol`, spends the grant and withholds publication.
This is a package-level callback test, not a process or recovery test.

With private checkout-hashed scratch, vet and memory tracking, all 15 worker
tests passed in checked mode (exit 0, `.raven/agentpolicy-terra-invalid-after-progress/none.log`)
and optimized mode (exit 0, `.raven/agentpolicy-terra-invalid-after-progress/speed.log`).
The independent command gate exited 1 (`.raven/agentpolicy-terra-invalid-after-progress/gate.log`):
partial replay controls passed, but Lean/Odin differential, complete allocation
and fixture coverage, full model/replay and further negative controls remain
open. The reviewed assessment/model discrepancy remains unresolved; no review
gate has accepted the stage. The first scratch setup was rejected by the
sandbox before tests ran and is not verification evidence.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart checks. P6's historical close
failure at `p6-plugin-host-catalog.md:325` and later correction at `:1221`
still require teardown and restart evidence. Source mappings, alternatives,
replacement IDs and unresolved fixtures remain in `design-review.md`. The full
`mise run test` was not run because its PDF check opens a listener, prohibited
by this task's no-network constraint.

# Public invalid stop settlement

The external transition consumer supplies invalid final stop evidence together
with otherwise successful return, output and usage evidence. It requires
rejection with the grant and lifecycle unchanged, followed by a successful
valid settlement. This verifies the public package boundary, not recovery or
all invalid enum values. With vet and memory tracking the four transition
tests passed in checked mode (exit 0, seed 96150247323787,
`.raven/agentpolicy-terra-invalid-stop/none.log`) and optimized mode (exit 0,
seed 96174091526008, `.raven/agentpolicy-terra-invalid-stop/speed.log`).
The independent command gate exited 1 (`.raven/agentpolicy-terra-invalid-stop/gate.log`):
its partial replay controls passed, but Lean/Odin differential, complete
allocation and fixture coverage, full model/replay and further controls remain
missing. Independent review has not accepted the stage.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart checks. P6's historical close
failure at `p6-plugin-host-catalog.md:325` and later correction at `:1221`
still require teardown and restart evidence. Source mappings, alternatives,
replacement IDs and unresolved fixtures remain in `design-review.md`. The
full suite was not run because its PDF check opens a listener, prohibited by
the explicit no-network scope.

# Cancellation and clock priority

The worker's production sampling path now has an independent directed test for
cancellation already set before the clock callback and cancellation set by the
callback as it returns an expired timestamp. Both retain `Cancelled`, spend the
grant, and avoid charge and publication; the first must not call the clock.
This is a deterministic package check, not a concurrent race or recovery test.
With vet and memory tracking, 14 worker tests passed in checked and optimized
mode (exit 0; `.raven/agentpolicy-terra-cancel-clock/none-retry.log` and
`.raven/agentpolicy-terra-cancel-clock/speed-retry.log`). The initial test
builds failed on a syntax error (exit 1; `none.log` and `speed.log` in the same
directory), corrected before the successful runs. The independent command gate
exited 1 (`.raven/agentpolicy-terra-cancel-clock/gate.log`): partial replay
controls passed, while the differential, complete allocation and fixtures,
model/replay and further controls remain incomplete. Independent review remains
pending; the stage is not accepted.

RC3 handover and usage replay, RC1, RC2 and RC4 recovery, and CLI, GraphQL and
restart consumer tests remain pending. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` need teardown and
restart evidence. Source alternatives, exact replacement IDs, consumers and
unresolved fixtures remain in `design-review.md`. The full suite was not run:
its PDF check opens a listener, prohibited by the no-network instruction.

# Final settlement stop replay controls

The independent replay control now checks a dispatched, returned, valid result
with a timeout sampled at settlement. Separate mutations claim that the stop
was absent or that output was published. Each pristine trace and restored trace
passed, and each mutant failed with the intended field mismatch. These mutate
trace expectations, not production code, and do not establish the complete
model or worker contract. The seven partial replay controls passed; the command
gate itself exited 1 because Lean/Odin differential testing, complete allocation
and fixture coverage, full model/replay and further controls remain missing.
Complete log: `.raven/agentpolicy-terra-final-stop/gate.log`.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending in
their consumers. P6's historical close failure at `p6-plugin-host-catalog.md:325`
and correction at `:1221` still require teardown and restart evidence. CLI,
GraphQL and restart tests remain pending. Source alternatives, replacement IDs,
consumers and unresolved fixtures remain in `design-review.md`. No command or
review gate has accepted this stage. The full suite was not run because its PDF
test opens a listener, contrary to the explicit no-network scope.

# Invalid structured result receipt oracle

The Codex invalid-object allocation sweep now checks that every returned
receipt hides the grant pointer. Its uninjected baseline also requires no
primary error or stop cause and an `End_Turn` terminal, distinguishing the
reviewed `Invalid_Result` path from an unrelated failed driver. This is a
package fixture, not exhaustive allocation or recovery coverage.

With checkout-hashed private scratch, vet, one thread and bad-memory tracking,
the 16 integration tests passed in checked mode (exit 0, seed 94016872676271,
[log](../../.raven/agentpolicy-terra-invalid-receipt/none.log)) and optimized
mode (exit 0, seed 94053113011633,
[log](../../.raven/agentpolicy-terra-invalid-receipt/speed.log)). The
independent command gate exited 1 ([log](../../.raven/agentpolicy-terra-invalid-receipt/gate.log));
its replay controls passed, but Lean/Odin differential, complete allocation
and fixture coverage, full model/replay and further controls remain open.
Independent review has not accepted the stage.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending in
their consumers. The P6 historical close failure at `p6-plugin-host-catalog.md:325`
and correction at `:1221` still need teardown and restart evidence. CLI,
GraphQL and restart tests remain pending consumer work. Source alternatives,
replacement IDs, consumers and unresolved fixtures remain in `design-review.md`.
The full suite was not rerun because its PDF test opens a listener, prohibited
by this task's no-network scope.

# Independent receipt boundary regression

The public Claude and Codex success fixtures and the pre-dispatch deadline and
clock-regression tests now assert that the returned lifecycle snapshot has no
grant pointer. These checks cover successful publication and timeout paths in
addition to the existing revocation and driver-failure checks; they do not prove
the complete receipt or recovery contract.

With checkout-hashed private scratch, vet and memory tracking, the worker
suite passed 11 tests in checked and optimized modes (exit 0,
[checked](../../.raven/agentpolicy-terra-receipt/worker-none.log),
[optimized](../../.raven/agentpolicy-terra-receipt/worker-speed.log)); the
offline process integration suite passed 15 tests in each mode (exit 0,
[checked](../../.raven/agentpolicy-terra-receipt/worker-integration-none.log),
[optimized](../../.raven/agentpolicy-terra-receipt/worker-integration-speed.log)).
The independent command gate exited 1 ([log](../../.raven/agentpolicy-terra-receipt/gate.log)):
replay controls passed, but Lean/Odin differential, complete allocation
coverage, fixtures, model/replay and additional negative controls remain open.
Independent review has not accepted the stage. The first wrapper failed to
create scratch under the non-writable build root; its logs are retained under
`.raven/agentpolicy-terra-receipt-invalid-scratch` and are not passing evidence.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending in
their consumers. The P6 historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still require teardown
and restart evidence. CLI, GraphQL and restart tests are pending consumer work.
Source alternatives, exact replacement IDs and unresolved fixture assignments
are recorded in `design-review.md`. The full suite was not rerun because its
PDF test opens a listener, contrary to the explicit no-network scope.

# Invalid structured result allocation failures

The worker result validator now has a directed allocation-failure sweep for
`{"approved":false,"extra":true}`. With no injected failure the object is
invalid without an out-of-memory classification; at each allocation made by
the parser, an injected failure is classified as out of memory and cannot
produce an approved result. This exercises the production validator directly,
not every allocation in the process fixture or every invalid protocol frame.

With checkout-hashed private scratch, vet and memory tracking, all 11 worker
tests passed in checked mode (exit 0, seed 93054253937934,
[log](../../.raven/agentpolicy-terra-invalid-alloc/none.log)) and optimized
mode (exit 0, seed 93096899710095,
[log](../../.raven/agentpolicy-terra-invalid-alloc/speed.log)). The independent
gate exited 1 ([log](../../.raven/agentpolicy-terra-invalid-alloc/gate.log));
its replay controls passed but Lean/Odin differential, complete allocation
coverage, worker fixtures, full model/replay and further negative controls
remain incomplete. Independent review has not accepted the stage.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending;
CLI, GraphQL and restart tests are consumer work. P6's historical
`p6-plugin-host-catalog.md:325` close failure and `:1221` correction still
require teardown and restart evidence. The source alternatives and exact
replacement IDs and unresolved fixtures remain in `design-review.md`.
`mise run test` was not run because its PDF test opens a listener, prohibited
by this task's no-network constraint.

# Independent allocation receipt checks

The Claude text, Codex text and Codex approved-object allocation sweeps now
require every injected failure to produce a non-OK verdict and an unresolved
charged lifecycle, in addition to withholding output and usage. These are
package process tests; they do not establish exhaustive allocation coverage.
With checkout-hashed scratch, `mise exec -- odin test
odin/agentpolicy/worker/integration -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`
passed 14 tests in checked mode (exit 0, seed 92658592593374,
[log](../../.raven/agentpolicy-terra-approved/none.log)) and optimized mode
(exit 0, seed 92688690535824,
[log](../../.raven/agentpolicy-terra-approved/speed.log)). The independent
`mise exec -- python3 -B odin/agentpolicy/check.py` exited 1
([log](../../.raven/agentpolicy-terra-approved/gate.log)): replay controls
passed, but Lean/Odin differential, complete allocation failures, worker
fixtures, full model/replay and further negative controls remain incomplete.
Neither command nor review gate has accepted the stage.

RC3 handover and usage replay, RC1, RC2 and RC4 recovery, and CLI, GraphQL and
restart consumer coverage remain pending. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and later reconciliation at `:1221` still need
teardown and restart evidence. The source alternatives and exact replacement
IDs and consumers remain in `design-review.md`. The full suite was not rerun:
its PDF test opens a listener, contrary to the explicit no-network scope.

# Independent allocation sweep baseline

The Codex allocation sweep now requires the first failure-free run to publish
`Hello` and commit usage, and requires the ninth injected failure to retain a
`None` primary error and produce `Out_Of_Memory`. This checks the reported
recovered-allocation regression and its success baseline through the public
worker; it does not establish exhaustive coverage across drivers or paths.
With vet, one thread and bad-memory tracking, all 12 integration tests passed
in checked mode (exit 0, [log](../../.raven/agentpolicy-terra-sweep/none.log))
and optimized mode (exit 0, [log](../../.raven/agentpolicy-terra-sweep/speed.log)).
The independent gate exited 1 ([log](../../.raven/agentpolicy-terra-sweep/gate.log));
its replay controls passed, but differential testing, full allocation coverage,
worker fixtures, model/replay and further controls remain incomplete. Neither
the command nor review gate has accepted the stage.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending in
their consumers. P6's historical close failure at `p6-plugin-host-catalog.md:325`
and correction at `:1221` require teardown and restart evidence. This package
test does not establish CLI, GraphQL or restart coverage. Source alternatives,
replacement IDs, consumers and unresolved fixtures remain in `design-review.md`.
The full suite was not rerun because its PDF test binds a socket, prohibited by
the explicit no-network instruction; the earlier full-suite failure remains open.

# First-allocation failure evidence

The Codex process test now independently checks that the first allocator
failure retains the Miko `OutOfMemory` primary error, has no stop cause, and
leaves the charged dispatch unresolved. Miko reports zero attempts at this
early failure; the policy charge and driver attempt count are distinct. The
grant is spent and neither output nor usage is published. This exercises one
allocation point, not exhaustive allocation-failure coverage.

With checkout-hashed scratch, vet, one thread and bad-memory checking, all 11
integration tests passed in checked mode (exit 0, seed 91653186043698;
[log](../../.raven/agentpolicy-terra-alloc/none-retry.log)) and optimized mode
(exit 0, seed 91688880570866;
[log](../../.raven/agentpolicy-terra-alloc/speed-retry.log)). The earlier
checks assumed one driver attempt and failed in both modes (exit 1;
[checked](../../.raven/agentpolicy-terra-alloc/none.log),
[optimized](../../.raven/agentpolicy-terra-alloc/speed.log)); the expectation
was corrected to the observed early-failure contract. The independent gate
exited 1 ([log](../../.raven/agentpolicy-terra-alloc/gate.log)); replay
controls passed, but differential cases, complete allocation failures, worker
fixtures, model and replay, and further controls remain open. No command or
review gate has accepted the stage.

RC3 usage replay and handover and RC1, RC2 and RC4 recovery remain pending.
The P6 historical close failure at `p6-plugin-host-catalog.md:325` and
correction at `:1221` require teardown and restart evidence. This is a package
test; CLI, GraphQL and restart consumer tests remain open. Source alternatives,
replacement IDs and unresolved fixtures are recorded in `design-review.md`.
The full `mise run test` was not rerun because its PDF test opens a listener,
prohibited by the explicit no-network scope.

# Independent oversized-result classification

The offline Codex oversized-result fixture now requires `Invalid_Result`, no
stop or primary driver error, and an `End_Turn` terminal classification. It
also checks that the charged outcome remains unresolved and usage is not
committed. This distinguishes result validation from an unrelated driver or
timeout failure; it is a package process test, not an end-to-end recovery test.

With checkout-hashed scratch, vet and allocation tracking, all 10 integration
tests passed in checked mode (exit 0, seed 91082136260635;
[log](../../.raven/agentpolicy-terra-result/none.log)) and optimized mode
(exit 0, seed 91148533705948;
[log](../../.raven/agentpolicy-terra-result/speed.log)). The independent gate
exited 1 ([log](../../.raven/agentpolicy-terra-result/gate.log)): replay
controls passed, but Lean/Odin differential, complete allocation-failure
coverage, worker fixtures, full model/replay and additional controls remain
open. Independent review has not accepted the stage.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending,
as do CLI, GraphQL and restart consumer tests. P6's historical close failure
at `p6-plugin-host-catalog.md:325` and correction at `:1221` require teardown
and restart evidence. Source alternatives, exact replacement IDs, consumers
and unresolved fixtures are retained in `design-review.md`. The full
`mise run test` was not rerun because its PDF test binds a socket, prohibited
by this turn's no-network instruction.

# Independent failed-terminal classification

The offline Codex failed-terminal test requires `Driver_Failed`, no latched
stop cause, and an unresolved charged outcome after observed progress. This
distinguishes the expected driver failure from a timeout or another non-success
verdict. The existing assertions also require a spent grant and no published
output or committed usage. It is a package process fixture, not a recovery or
service test.

With checkout-hashed scratch, vet and allocation tracking, all 10 integration
tests passed in checked mode (exit 0, seed 90691760965144,
[log](../../.raven/agentpolicy-terra-terminal/none.log)) and optimized mode
(exit 0, seed 90729239121808,
[log](../../.raven/agentpolicy-terra-terminal/speed.log)). The independent
gate exited 1 ([log](../../.raven/agentpolicy-terra-terminal/gate.log)); its
partial replay controls passed but differential testing, complete allocation
failure coverage, worker fixtures, model/replay and further negative controls
remain incomplete. Independent review has not accepted the stage.

RC3 handover and usage replay, RC1, RC2 and RC4 recovery, and CLI, GraphQL and
restart consumer tests remain pending. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` require teardown and
restart evidence. Source and exact replacement IDs, consumers and unresolved
fixtures remain in `design-review.md`. The full `mise run test` was not run:
its PDF check binds a socket, prohibited by the no-network instruction.

# Independent post-dispatch deadline verification

The Codex timeout fixture now counts production progress callbacks and requires at
least one before return. The fixture emits its progress only after accepting the
turn request, so this distinguishes a timeout during the synthetic turn from a
timeout before that progress was observed. The test also checks Timeout, a spent
grant, one charged attempt, no output and no committed usage. It does not prove
independent cancellation, child-process survival checks, or recovery.

With checkout-hashed private scratch, vet, one test thread and bad-memory
checking, all nine integration tests passed in debug (exit 0, seed 90281413140914;
[log](../../.raven/agentpolicy-terra-timeout/none.log)) and optimized mode
(exit 0, seed 90329948000880; [log](../../.raven/agentpolicy-terra-timeout/speed.log)).
The independent `check.py` gate exited 1 ([log](../../.raven/agentpolicy-terra-timeout/gate.log));
its replay controls passed, but Lean/Odin differential cases, complete allocation
failure coverage, worker fixtures, complete model/replay and further negative
controls remain open. No review gate has accepted the stage.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending in
their consumers. P6's historical `p6-plugin-host-catalog.md:325` close failure
and correction at `:1221` still need teardown and restart evidence. This is a
package fixture, not CLI, GraphQL or restart verification. Source and replacement
ID assignments remain in `design-review.md`. `mise run test` was not rerun: its
PDF test opens a listener, conflicting with the explicit no-network constraint.

# Post-dispatch cancellation fixture

`codex_cancel_during_progress_stops_publication` uses the public worker and
synthetic Codex process. Its progress callback requests cancellation and
returns success; the worker must retain `Cancelled`, spend the grant, charge
one attempt, and publish neither text nor usage. This confirms cancellation
observed during a dispatched turn, not an independent concurrent cancellation,
process-loss recovery, or a timeout.

With checkout-hashed scratch, vet, one test thread and bad-memory checking,
all six integration tests passed in debug (exit 0, seed 89575100176483;
[complete log](../../.raven/agentpolicy-terra-cancel/none.log)) and optimized
mode (exit 0, seed 89599428784389;
[complete log](../../.raven/agentpolicy-terra-cancel/speed.log)). The independent
`check.py` gate exited 1 ([complete log](../../.raven/agentpolicy-terra-cancel/gate.log));
its five replay controls passed, but it reports missing Lean/Odin differential,
complete allocation-failure coverage, worker fixtures, full model/replay and
additional negative controls. Stage acceptance remains false.

RC3 redacted handover and usage replay, and RC1, RC2 and RC4 downstream cases
remain open. P6's historical `p6-plugin-host-catalog.md:325` close failure and
`:1221` correction still require teardown and restart evidence. This package
fixture does not establish CLI, GraphQL or restart behavior. The exact replacement
IDs, consumer assignments and unresolved outcomes remain in `design-review.md`.
The full suite was not run because its PDF test opens a listener, prohibited by
this task's no-network constraint; the earlier full-suite failure remains recorded.

# Codex result boundary verification

`codex_result_at_limit_is_published` runs the offline Codex process fixture
with a five-byte result and a five-byte result limit. It verifies successful
settlement, a spent grant, one charged attempt, valid output and publication of
`Hello`. Together with `codex_oversized_result_is_not_published` at four bytes,
this exercises both sides of the boundary through the production worker.

The integration package passed four tests with vet, one thread and bad-memory
checking in debug (exit 0; [complete log](../../.raven/agentpolicy-terra-boundary/none-final.log))
and optimized mode (exit 0; [complete log](../../.raven/agentpolicy-terra-boundary/speed-final.log)).
An earlier wrapper aborted after the test run because zsh reserves `status`;
its incomplete wrapper log is not used as passing evidence.

Stage acceptance remains open. The prior independent command gate exited 1
([log](../../.raven/agentpolicy-negative-fixture-gate.log)): Lean/Odin
differential checks, complete allocation-failure coverage, worker failure
fixtures, full model/replay and additional negative controls remain incomplete.
RC3 redacted handover and usage replay remain pending; RC1, RC2 and RC4
are downstream consumer cases. The P6 dispatch historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still require real
teardown and restart evidence. This package test does not establish CLI,
GraphQL or restart behavior. Replacement IDs and consumer fixtures remain
recorded in `design-review.md`. The full suite was not run because its PDF
check opens a listener and this task prohibits network use.

# Grant-copy substitution verification

The external `public_grant_transitions_bind_and_settle` test now attempts
control initialization and settlement with a byte-identical copy of the
owning grant. Both calls reject the copy without changing it, the original
grant, the lifecycle or control; the original grant subsequently settles.
This verifies an in-process package boundary, not persistence or a worker.

With checkout-hashed scratch under `/private/tmp/noko-builds`, `mise exec --
odin test odin/agentpolicy/transitiontest -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`
passed four tests in debug (exit 0, seed 88265164330599;
[log](../../.raven/agentpolicy-terra-copy/none-final.log)) and optimized
mode (exit 0, seed 88297963467441;
[log](../../.raven/agentpolicy-terra-copy/speed-final.log)). An earlier
debug compilation failed on test variable shadowing (exit 1;
[log](../../.raven/agentpolicy-terra-copy/none.log)); it was corrected.
The first scratch setup failed before testing because the volume build root
was not writable; the retry used the checkout-hashed temporary root.

Stage acceptance remains open. The prior independent gate reports missing
Lean/Odin differential cases, complete allocation failures, worker fixtures,
full model/replay and negative controls. RC3 handover and usage replay,
RC1, RC2 and RC4, and CLI, GraphQL and restart consumers remain pending.
P6's historical `p6-plugin-host-catalog.md:325` close failure and correction
at `:1221` require actual teardown and restart evidence. The exact replacement
IDs and unresolved fixtures are retained in `design-review.md`. The full
suite was not rerun because its PDF test binds a socket, prohibited here.

# Independent worker progress limit verification

`worker_progress_limits_stop_before_forwarding` exercises the production
callback with a reserved grant and dispatched lifecycle. It accepts progress
up to the exact event and byte limits, then checks that the first excess event
is not forwarded or counted. Both cases settle the charged run without
publication and retain an unresolved outcome. This is an in-process callback
check, not a process fixture or recovery test.

With checkout-hashed isolated scratch, vet, one thread and bad-memory
checking, eight worker tests passed in debug (exit 0;
[complete log](../../.raven/agentpolicy-terra-limits/none-retry.log)) and
optimized mode (exit 0;
[complete log](../../.raven/agentpolicy-terra-limits/speed-retry.log)). The
first debug attempt used an invalid fixture whose result limit exceeded its
stream limit and exited 1 ([log](../../.raven/agentpolicy-terra-limits/none.log));
the fixture was corrected before both passing runs.

The lifecycle model and production replay cover only a subset of the contract.
`check.py`, Lean/Odin differential vectors, complete worker allocation-failure
and pristine-mutant-restored controls, and successful Claude and Codex process
fixtures remain open. The command and independent review gates have not accepted
the stage. The prior full suite failed at a Unix socket bind; it was not rerun
because this turn prohibits network use. RC3 handover, RC1, RC2, RC4, and P6
CLI, GraphQL and restart consumers remain pending. The historical P6 close
failure at `p6-plugin-host-catalog.md:325` and correction at `:1221`, together
with exact replacement IDs and fixture assignments, are recorded in
`design-review.md`.

# Independent worker callback verification

`worker_progress_stops_and_does_not_forward_denial` calls the production
worker's progress callback after a real grant reservation and dispatch. It
checks metadata and byte accounting, cancellation after progress, sink refusal,
and permission denial without forwarding the denied event. Each stopped run
settles without publication and retains an unresolved charged outcome. This is
an in-process callback test, not a driver or fixture execution.

With checkout-hashed scratch under `/private/tmp/noko-builds`, one thread,
`-vet` and bad-memory checking, `mise exec -- odin test
odin/agentpolicy/worker -o:none` passed 7 tests (exit 0, seed 86423497510808;
[complete log](../../.raven/agentpolicy-terra-callback/debug.log)); the same
command with `-o:speed` passed 7 tests (exit 0, seed 86484697707871;
[complete log](../../.raven/agentpolicy-terra-callback/speed.log)). Both also
used `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and
`-define:ODIN_TEST_THREADS=1`. The full suite was not rerun: the preceding
complete run exited 1 on the PDF CLI Unix socket permission failure
([log](../../.raven/agentpolicy-worker-mise-test-final.log)), and the present
task prohibits network use. It does not establish a passing suite.

The existing model is partial. Production replay, `check.py`, Lean/Odin
differential vectors, full allocation-failure and semantic mutant controls,
successful Claude and Codex process fixtures, and the independent command and
review gates remain open. RC3's redacted handover and provider overflow consumer
tests remain pending. RC1, RC2 and RC4 belong to downstream consumers. P6
dispatch's historical `p6-plugin-host-catalog.md:325` close failure and its
`:1221` correction require real teardown and restart coverage; this package
test does not establish CLI, GraphQL, or restart behavior. The precise source
and replacement-ID mapping remains in `design-review.md`.

# Independent verification of handoff 256

## External binding substitution, handoff 276

`public_grant_rejects_valid_binding_substitutions` constructs independently
admissible alternatives for owner, prompt, policy revision, launcher revision,
workspace revision, and event limit. Each alternate reservation is rejected
without changing the grant or lifecycle; the original reservation then succeeds.
With checkout-hashed scratch, vet and bad-memory checking, both external tests
passed in debug (exit 0; [log](../../.raven/agentpolicy-terra-276/none.log))
and optimized mode (exit 0; [log](../../.raven/agentpolicy-terra-276/speed.log)).
This checks the exposed transitions, not an actual worker. The production Miko
worker, admission markers, control and receipt integration are missing. The
Quint model, production replay, differential and allocation-failure tests,
negative controls and consumer integration remain outstanding. R4 is incomplete.
The full suite was not run because it opens a listener, prohibited by this task.

With checkout-hashed isolated scratch, vet, bad-memory checking and one test
thread, all 42 existing helper tests passed in debug (exit 0, seed
76823302643781; [complete log](../../.raven/agentpolicy-terra-256/none.log))
and optimized mode (exit 0, seed 76875908663930;
[complete log](../../.raven/agentpolicy-terra-256/speed.log)). The Quint check
exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-256/model.log)). These tests
exercise primitives, not a production consumer. The worker, public replay
transitions, model, replay, differential checks, allocation-failure checks,
semantic negative controls and integration verification remain outstanding.
The listener-dependent full suite was not run under the no-network instruction.

# Independent verification of handoff 232

The existing 41 helper tests passed with vet, bad-memory checking and one test
thread in both debug (exit 0; [complete log](../../.raven/agentpolicy-terra-232/none-retry.log))
and optimized mode (exit 0; [complete log](../../.raven/agentpolicy-terra-232/speed-retry.log)).
The Quint check exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-232/model-retry.log)). The worker,
production replay, differential and allocation-failure checks, negative controls,
and integration verification remain outstanding. These helper tests do not
establish the production contract. The full suite was not run because its listener
conflicts with the explicit no-network restriction.

# Verification status

Independent verification of handoff 268 used checkout-hashed isolated scratch,
vet, bad-memory checking and one test thread. The existing 43 helper tests
passed in debug (exit 0, seed 78285327136419;
[log](../../.raven/agentpolicy-terra-268/none.log)) and optimized mode (exit 0,
seed 78329390591464; [log](../../.raven/agentpolicy-terra-268/speed.log)).
The Quint check failed because `model.qnt` is absent (exit 1;
[log](../../.raven/agentpolicy-terra-268/model.log)). The production worker,
public transitions, model, replay, differential and allocation-failure tests,
negative controls and consumer integration remain outstanding. These helper
tests do not establish R4 acceptance. The proof was not rechecked, and the
full suite was not run because its listener conflicts with the no-network
constraint.

Independent verification of handoff 248 used checkout-hashed isolated scratch,
the pinned toolchain, vet, one test thread and bad-memory checking. The 42
existing helper tests passed in debug (exit 0, seed 75913529127103;
[complete log](../../.raven/agentpolicy-terra-248/none.log)) and optimized mode
(exit 0, seed 75963258903699;
[complete log](../../.raven/agentpolicy-terra-248/speed.log)). The Quint check
failed because `model.qnt` is absent (exit 1;
[complete log](../../.raven/agentpolicy-terra-248/model.log)). The production
worker, public replay transitions, model, replay, differential tests,
allocation-failure controls, negative controls and integration verification
remain outstanding. These helper tests do not establish R4 acceptance. The
proof was not rechecked and the full suite was not run because it opens a
listener, conflicting with the explicit no-network restriction.

Independent verification of handoff 236 used checkout-hashed isolated scratch,
vet, one test thread and bad-memory checking. The 41 existing helper tests
passed in debug (seed 74583916341759, exit 0; [complete log](../../.raven/agentpolicy-terra-236/none.log))
and optimized mode (seed 74625424865664, exit 0; [complete log](../../.raven/agentpolicy-terra-236/speed.log)).
The Quint check failed because `model.qnt` is absent (exit 1;
[complete log](../../.raven/agentpolicy-terra-236/model.log)). The production
worker, public transitions, model, replay, differential and allocation-failure
checks, negative controls and integration tests remain outstanding. These
helper tests do not establish R4 acceptance. The full suite was not run because
its listener conflicts with the explicit no-network constraint.

Independent handoff 224 adds `lifecycle_preserves_driver_uncertainty`, checking
that the private lifecycle retains the driver's uncertainty after a successful
charged settlement and does not mark an uncharged stopped run unresolved.
With checkout-hashed scratch, vet, one thread and bad-memory checking, 41
tests passed in debug (exit 0, seed 73294841970754;
[log](../../.raven/agentpolicy-terra-224/none.log)) and optimized mode (exit 0,
seed 73343619453675; [log](../../.raven/agentpolicy-terra-224/speed.log)).
These helper tests do not verify a production consumer. The worker, public
transitions, model, replay, differential, allocation-failure, negative-control
and integration checks remain outstanding. The full suite was not run because
its listener conflicts with the task's no-network restriction.

Independent handoff 216 adds `lifecycle_rejects_each_ticket_component_without_mutation`.
It checks each of the six attempt fields and the serial against dispatch,
observation, stop and finish, and verifies that the valid owner can still
observe afterward. These are private lifecycle primitives, not a production
worker or authority boundary. With checkout-hashed isolated scratch, vet,
one test thread and bad-memory checking, all 39 tests passed in debug (exit 0,
seed 72532563455544; [complete log](../../.raven/agentpolicy-terra-216/none.log))
and optimized mode (exit 0, seed 72573089473021;
[complete log](../../.raven/agentpolicy-terra-216/speed.log)). The last model
check failed because `model.qnt` is absent. The worker, public transitions,
model, replay, differential and allocation-failure checks, negative controls
and integration verification remain outstanding. The full suite was not run
because its listener conflicts with the no-network constraint.

Independent handoff 204 adds `grant_rechecks_consent_before_reservation`:
a withdrawn-consent route cannot reserve the grant or mutate the lifecycle,
and the original binding can still reserve it. With checkout-hashed isolated
scratch, vet, one thread and bad-memory checking, all 37 helper tests passed
in debug (exit 0, seed 71209925909445;
[log](../../.raven/agentpolicy-terra-204/none.log)) and optimized mode
(exit 0, seed 71245010801955;
[log](../../.raven/agentpolicy-terra-204/speed.log)). The Quint check failed
because `model.qnt` is absent (exit 1;
[log](../../.raven/agentpolicy-terra-204/model.log)). The worker, public
transitions, replay, differential tests, allocation-failure tests, semantic
negative controls and integration checks remain outstanding. The full suite
was not run because its listener conflicts with the no-network constraint.
The helper test does not establish production revocation behavior.

Independent current failure-path coverage checks that a latched cancellation
survives a later timeout sample while primary and close errors and unresolved
dispatch are retained, with no output or usage publication. With checkout-hashed
scratch, `mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` passed
35 tests in both modes: debug exit 0, seed 69161981205588
([log](../../.raven/agentpolicy-terra-current-independent/none.log)); optimized
exit 0, seed 69205660332171
([log](../../.raven/agentpolicy-terra-current-independent/speed.log)).
`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the
model is absent ([log](../../.raven/agentpolicy-terra-current-independent/model.log)).
This tests a private primitive; the production worker, model, replay and
integration, differential, allocation-failure and negative controls remain
outstanding. The full suite was not rerun: it includes a listener prohibited
by the no-network constraint.

Independent handoff 168 coverage exercises a prelaunch cancellation: the held
grant is spent, the lifecycle settles as stopped without charge or publication,
and a repeated finish leaves both objects unchanged. With checkout-hashed
private scratch, `mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` passed
33 tests in each foreground run. Debug exited 0, seed 66791703671257
([log](../../.raven/agentpolicy-terra-168/none.log)); optimized exited 0, seed
66812918559667 ([log](../../.raven/agentpolicy-terra-168/speed.log)). The
foreground `.raven/raven quint check odin/agentpolicy/model.qnt` exited 1
because the model is absent ([log](../../.raven/agentpolicy-terra-168/model.log)).
These tests cover private primitives, not a production worker. The model,
replay, differential, allocation-failure, negative-control and integration
checks remain outstanding. The full suite was not run because its listener
conflicts with the no-network instruction.

Independent verification of handoff 160 used checkout-hashed scratch, vet,
bad-memory checking and one test thread. All 29 existing helper tests passed
in debug (exit 0, seed 65991929378223;
[complete log](../../.raven/agentpolicy-terra-160/none.log)) and optimized mode
(exit 0, seed 66024347269938;
[complete log](../../.raven/agentpolicy-terra-160/speed.log)). The Quint check
failed with exit 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-160/model.log)). Grant binding,
the production worker, replay, differential and allocation-failure checks,
negative controls and integration coverage remain outstanding. The helper
tests do not establish the production contract. The full suite was not run:
its listener conflicts with the no-network constraint.

Independent verification of handoff 156 ran the 29 existing helper tests with
vet, bad-memory checking and one test thread. Debug passed with exit 0 and seed
65706399802523 ([complete log](../../.raven/agentpolicy-terra-156/none.log));
optimized passed with exit 0 and seed 65734132198172
([complete log](../../.raven/agentpolicy-terra-156/speed.log)). The Quint check
exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-156/model.log)). Grant binding,
the production worker, replay, differential and allocation-failure tests,
negative controls and integration coverage remain outstanding. These helper
tests do not establish the production contract. The repository-wide suite was
not run because its listener conflicts with the no-network constraint.

Independent verification of handoff 148 used checkout-hashed private scratch,
vet, bad-memory checking and one test thread. The 28 existing helper tests
passed in debug (seed 65000098666955, exit 0;
[complete log](../../.raven/agentpolicy-terra-148/none.log)) and optimized mode
(seed 65027674110908, exit 0;
[complete log](../../.raven/agentpolicy-terra-148/speed.log)). The foreground
Quint check exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-148/model.log)). The grant
boundary, worker, model and production replay remain missing, so these helper
tests do not verify the requested production contract. Differential,
allocation-failure, semantic negative-control and integration checks remain
outstanding. The full suite was not run because it opens a listener, contrary
to the no-network constraint.

Independent verification of handoff 140 ran all 28 existing helper tests with
vet, bad-memory checking and one thread in both modes. Debug exited 0 with seed
64400841112262 ([complete log](../../.raven/agentpolicy-terra-140/none.log));
optimized exited 0 with seed 64429657381942
([complete log](../../.raven/agentpolicy-terra-140/speed.log)). The foreground
Quint check exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-140/model.log)). The existing
tests do not establish the grant, worker, dispatch or settlement contract.
Production replay, differential tests, allocation-failure and semantic negative
controls, and integration checks remain outstanding. The listener-dependent
full suite was not run under the no-network constraint.

Independent handoff 128 verification added `admission_bounds_equal_authority_strings`:
an oversized prompt mismatched against policy is denied, while equal oversized
prompt lengths return `Invalid_Input`. With checkout-hashed scratch, vet,
bad-memory checking and one thread, both foreground runs passed 25 tests:
debug seed 63498975021978, exit 0 ([log](../../.raven/agentpolicy-terra-128/none.log));
optimized seed 63524987291961, exit 0 ([log](../../.raven/agentpolicy-terra-128/speed.log)).
The Quint check exited 1 because `model.qnt` is absent
([log](../../.raven/agentpolicy-terra-128/model.log)). These helper tests do
not establish the missing grants, worker, model, replay, differential,
allocation-failure, negative-control or integration contract. The full suite
was not run because its listener conflicts with the no-network instruction.

Independent verification of handoff 116 ran the existing 22 helper tests in
both debug and optimized modes with `-vet` and bad-memory checking. Both
exited 0: [debug log](../../.raven/agentpolicy-terra-116/none.log) and
[optimized log](../../.raven/agentpolicy-terra-116/speed.log). The Quint
check exited 1 because `model.qnt` is missing
([log](../../.raven/agentpolicy-terra-116/model.log)). These checks do not
establish the absent admission, grant, worker, model or production replay
contract. Differential, allocation-failure and negative-control verification
remain outstanding. The full suite was not run because its listener conflicts
with the no-network instruction.

Fresh independent foreground verification with checkout-hashed scratch, `-vet`,
one thread and bad-memory checking passed all 20 existing helper tests in debug
(exit 0, seed 59916077026266, [complete log](../../.raven/agentpolicy-terra-current-evidence/none.log))
and optimized mode (exit 0, seed 59928089211589,
[complete log](../../.raven/agentpolicy-terra-current-evidence/speed.log)). The
Quint check failed with exit 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-current-evidence/model.log)).
Admission, grants, the Miko worker, production replay, differential cases,
allocation-failure controls and negative controls remain unverified. The full
suite was not run because its listener conflicts with the no-network constraint.
These helper results do not establish R4 acceptance.

Independent foreground recheck with checkout-hashed isolated scratch, `-vet`,
one test thread and bad-memory checking: 20 existing helper tests passed in
debug (seed 59720299518011, exit 0, [complete log](../../.raven/agentpolicy-terra-final-recheck/none.log))
and optimized mode (seed 59730569165416, exit 0,
[complete log](../../.raven/agentpolicy-terra-final-recheck/speed.log)). The
Quint check exited 1 because `model.qnt` is missing
([complete log](../../.raven/agentpolicy-terra-final-recheck/model.log)).
Admission, grant binding and the Miko worker are absent; therefore these tests
do not establish production behavior, and production replay, differential,
allocation-failure and negative-control checks remain outstanding. The full
suite was not run because its listener conflicts with the network prohibition.

Independent foreground recheck: the existing 20 helper tests passed in debug
and optimized modes with `-vet`, one test thread and bad-memory checking.
Debug used seed 59536637676836 and exited 0 ([complete log](../../.raven/agentpolicy-terra-verification/none.log));
optimized used seed 59545261623179 and exited 0 ([complete log](../../.raven/agentpolicy-terra-verification/speed.log)).
The Quint check exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-verification/model.log)).
The logs include the commands and final statuses. These results do not verify
the missing admission, grant, worker, model, replay or integration contract.
The listener-dependent full suite was not run under the network prohibition.

Independent failure-classification coverage now checks every Miko error kind,
terminal stop classes, missing and excessive attempt counts, and precedence over
cleanup and invalid output. Foreground runs with checkout-hashed scratch, `-vet`,
one thread and bad-memory checking passed 20 tests in each mode: debug exit 0
([complete log](../../.raven/agentpolicy-terra-matrix/none.log)) and optimized
exit 0 ([complete log](../../.raven/agentpolicy-terra-matrix/speed.log)). The
Quint check exited 1 because the model is missing
([complete log](../../.raven/agentpolicy-terra-matrix/model.log)). These results
exercise an internal helper, not admission or a Miko consumer. Production
replay, differential cases, allocation-failure and negative controls, and the
full listener-dependent suite remain unverified under the no-network constraint.

Independent foreground recheck of the current source: all 19 existing tests
passed with `-vet`, bad-memory checking and one thread in debug (seed
58726552561311, exit 0, [log](../../.raven/agentpolicy-terra-current-run/none.log))
and optimized mode (seed 58737627912919, exit 0,
[log](../../.raven/agentpolicy-terra-current-run/speed.log)). The Quint check
exited 1 because `model.qnt` is absent
([log](../../.raven/agentpolicy-terra-current-run/model.log)). These are helper
tests, not verification of admission, grants, the worker or production replay.
The full suite was not run because its listener conflicts with the no-network
constraint. Differential, allocation-failure and negative-control checks remain
outstanding.

Independent lifecycle boundary coverage checks maximal byte accounting without
overflow, permission and protocol precedence over limits, and sink closure after
an accepted event. Foreground native tests with `-vet` and bad-memory checking
completed 19 tests in each mode: debug seed 58274343548460, exit 0
([complete log](../../.raven/agentpolicy-terra-boundary/none.log)); optimized
seed 58286224725011, exit 0
([complete log](../../.raven/agentpolicy-terra-boundary/speed.log)). Exact
commands and final statuses are in the logs. These tests cover the internal
primitive only and do not resolve the missing production and model obligations.

The workflow verification was rerun with session `noko-agentpolicy-session-1`
and checkout-hashed private scratch. The design recheck and axiom audit passed;
the 18 existing native tests passed in debug (seed 58187138402050) and optimized
(seed 58202127059011) modes. The Quint check exited 1 because `model.qnt` is
missing, so subsequent checks did not run. The wrapper exited 0 while reporting
`{"passed": false}`; this is a failed verification. Complete command output and
individual exit statuses are in `.raven/noko-agentpolicy-check.log`; the wrapper
result and exit status are in `.raven/agentpolicy-current-verify.log`.

R4 verification is incomplete and the package is not ready for handoff. The
implemented operations are `capabilities` and `normalize_usage`; there is no
admission, grant, run lifecycle, accounting or worker operation to exercise.
Consequently the required model, production replay, Lean/Odin differential
checks, allocation-failure checks and semantic negative controls do not exist.
No claim is made that the Lean proof establishes the behavior of the catalog.

The catalog test checks all 14 canonical IDs against independent transport,
source, operation and output expectations, including exact operation and output
sets, and rejects several noncanonical IDs. It does not verify execution.

Both checks used the pinned toolchain, an isolated checkout-hashed temporary
directory, and `-vet`. Each command ran in the foreground from the root:

| Command | Exit | Complete log |
| --- | --- | --- |
| `mise exec -- odin test odin/agentpolicy -vet -out:.raven/agentpolicy-test/catalog-debug` | 0 | `.raven/agentpolicy-test/catalog-debug.log` |
| `mise exec -- odin test odin/agentpolicy -vet -o:speed -out:.raven/agentpolicy-test/catalog-optimized` | 0 | `.raven/agentpolicy-test/catalog-optimized.log` |

`mise run test` was not run: its flowapi verification requires a listener,
which conflicts with the no-network constraint for this turn. No Raven model,
replay or full integration result is claimed.

The accounting and catalog tests passed together with `mise exec -- odin test
odin/agentpolicy -vet -out:.raven/agentpolicy-usage-test` (exit 0, complete log
`.raven/agentpolicy-usage-test.log`). This does not exercise settlement or
subscription assessment.

The expanded usage tests independently check every copied field, clearing of
unreported fields, measured zero, and rejection of positive infinity, negative
infinity and NaN when reported (and clearing them when absent). The following
foreground runs used checkout-hashed private scratch and bad-memory checking:

| Command | Seed | Exit | Complete log |
| --- | --- | --- | --- |
| `mise exec -- odin test odin/agentpolicy -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-test/usage-none` | 56035314269418 | 0 | `.raven/agentpolicy-test/usage-none.log` |
| `mise exec -- odin test odin/agentpolicy -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-test/usage-speed` | 56055465674433 | 0 | `.raven/agentpolicy-test/usage-speed.log` |

These four native tests do not satisfy the R4 model, replay, differential,
allocation-failure, negative-control or worker integration requirements.

The subscription assessment and existing tests passed in a foreground debug run: `mise exec -- odin test odin/agentpolicy -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-assessment/test`, exit 0, seed 56272967787979, complete log `.raven/agentpolicy-assessment/test.log`. This covers selected freshness, window, invalid-input and absence cases only; it is not complete R4 verification.

Independent assessment boundary tests cover overlapping windows, an elapsed reset,
hit precedence, credits without a percentage, TTL equality and explicit statuses.
With checkout-hashed isolated scratch and bad-memory checking, the foreground command
`mise exec -- odin test odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-independent/MODE` completed as follows:

| MODE | Seed | Exit | Complete log |
| --- | --- | --- | --- |
| none | 56379020184619 | 0 | `.raven/agentpolicy-independent/none.log` |
| speed | 56385526335069 | 0 | `.raven/agentpolicy-independent/speed.log` |

Each run executed seven tests. Admission, grants, run transitions, accounting
settlement and the worker are absent, so production replay, allocation failure,
differential and integration checks cannot yet be implemented against them.
The previously recorded Raven check fails because `model.qnt` is absent. The full
suite was not run because its flowapi gate opens a listener and this turn forbids
network access. These focused passes do not establish R4 readiness.

The independent assessment tests now also cover eight versus nine windows,
the utilization ceiling, mismatched vendor and source, zero TTL, presence of
credit fields, invalid amounts and timestamps at the u64 maximum. Foreground
`mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentpolicy-terra/MODE` ran with private checkout-hashed scratch:

| MODE | Seed | Tests | Exit | Complete log |
| --- | --- | --- | --- | --- |
| none | 56584741211979 | 9 | 0 | `.raven/agentpolicy-terra/none.log` |
| speed | 56598939943781 | 9 | 0 | `.raven/agentpolicy-terra/speed.log` |

These results cover only existing pure operations. The absent production
operations still block meaningful model replay, differential testing,
allocation-failure controls and worker integration. The required full suite
remains unrun because network access is prohibited.

The assessment tests additionally check that invalid windows and reported
credits are rejected before an explicit unauthorized status, that an absent
credit value is ignored, and that a reset at the current time expires a
window. With private checkout-hashed scratch, the foreground command
`mise exec -- odin test odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-terra-current/MODE` produced:

| MODE | Seed | Tests | Exit | Complete log |
| --- | --- | --- | --- | --- |
| none | 56786602572080 | 10 | 0 | `.raven/agentpolicy-terra-current/none.log` |
| speed | 56795117598395 | 10 | 0 | `.raven/agentpolicy-terra-current/speed.log` |

These results do not cover the missing lifecycle, worker, model, replay or
integration contract. An initial test wrapper stopped after its first test
because `status` is read-only in zsh; its temporary directory was not cleaned.

The latest independent foreground recheck used checkout-hashed private scratch,
`-vet`, and bad-memory checking. Each native run completed ten tests:

| Mode | Seed | Exit | Complete log |
| --- | --- | --- | --- |
| none | 56967190755738 | 0 | `.raven/agentpolicy-terra-recheck/none.log` |
| speed | 56977420757099 | 0 | `.raven/agentpolicy-terra-recheck/speed.log` |

`python3 -B scripts/migration/verify.py agentpolicy` exited 0 but printed
`{"passed": false}`; its complete output is
`.raven/agentpolicy-terra-recheck/verify.log`. The underlying design recheck
exited 2 with `Invalid workflow session`, recorded in
`.raven/noko-agentpolicy-check.log`. The wrapper result is a failure despite its
zero process exit. No model, production replay, allocation-failure controls,
worker integration or full-suite pass is established by these runs.

The deadline arithmetic tests cover equality at expiry, clock regression, zero
budget, nil state and timestamps at the u64 maximum. The foreground command
`mise exec -- odin test odin/agentpolicy -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-clock/test` exited 0 with 12 tests, seed 57103857470101; complete log: `.raven/agentpolicy-clock/test.log`. This does not exercise a worker or establish the R4 contract.

Independent deadline sequence coverage checks repeated samples, decrement by
elapsed time, sticky expiry, and regression after an intermediate sample with
no further state mutation. With checkout-hashed scratch under
`ODIN_BUILD_ROOT=/private/tmp/noko-agentpolicy-builds`, the foreground command
`mise exec -- odin test odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-terra-clock/MODE` produced:

| Mode | Seed | Tests | Exit | Complete log |
| --- | --- | --- | --- | --- |
| none | 57190219018765 | 13 | 0 | `.raven/agentpolicy-terra-clock/none.log` |
| speed | 57210293290925 | 13 | 0 | `.raven/agentpolicy-terra-clock/speed.log` |

These tests exercise only the standalone deadline helper and existing pure
operations. The missing production lifecycle, worker, model and replay prevent
verification of the requested R4 contract. The full suite remains unrun under
the no-network constraint.

Latest independent foreground recheck, using checkout-hashed scratch and bad-memory
checking, ran the existing 13 tests in both modes. `-o:none` exited 0 with seed
57405445446070 ([complete log](../../.raven/agentpolicy-terra-latest/none.log));
`-o:speed` exited 0 with seed 57417094118252
([complete log](../../.raven/agentpolicy-terra-latest/speed.log)). The exact
commands and final statuses are in those logs. `.raven/raven quint check
odin/agentpolicy/model.qnt` exited 1 because the model is missing
([complete log](../../.raven/agentpolicy-terra-latest/model.log)). These results
cover only the existing helpers, not the missing production policy and worker.
The required full suite was not run because its listener conflicts with the
explicit no-network restriction. Replay, differential, allocation-failure,
negative-control, and integration requirements remain unsatisfied.

The internal lifecycle tests exercise ownership rejection, one dispatch,
checked event limits, stop precedence, return-before-settlement, independent
primary and cleanup errors, success evidence and terminal stuttering. With
checkout-hashed isolated scratch, the foreground command `mise exec -- odin
test odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-lifecycle/MODE` produced:

| MODE | Seed | Tests | Exit | Complete log |
| --- | --- | --- | --- | --- |
| none | 57662842568773 | 16 | 0 | `.raven/agentpolicy-lifecycle/none.log` |
| speed | 57676564829752 | 16 | 0 | `.raven/agentpolicy-lifecycle/speed.log` |

This is not model replay or production verification. Admission, grants,
worker, model and integration remain absent. The required full suite remains
unrun because its listener conflicts with the explicit no-network instruction.

Independent ownership recheck adds field-by-field wrong-ticket rejection and
terminal stuttering for each stop cause against the existing internal lifecycle.
With checkout-hashed scratch, the foreground `mise exec -- odin test
odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-terra-ownership/MODE`
completed 18 tests in each mode: `none` seed 57774876232078, exit 0
([log](../../.raven/agentpolicy-terra-ownership/none.log)); `speed` seed
57787991753528, exit 0
([log](../../.raven/agentpolicy-terra-ownership/speed.log)). The foreground
`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the
model is absent ([log](../../.raven/agentpolicy-terra-ownership/model.log)).
These tests do not establish the missing admission, worker, replay or integration
contract. The network prohibition prevents the listener-dependent full suite.

The latest independent foreground run executed the existing 18 native tests in
both modes with `-vet` and bad-memory checking. Debug exited 0 with seed
57995542644515 ([complete log](../../.raven/agentpolicy-terra-independent/none.log));
optimized exited 0 with seed 58004984819121
([complete log](../../.raven/agentpolicy-terra-independent/speed.log)). The
commands and final statuses are recorded in the logs. The Quint check exited 1
because `model.qnt` is absent ([complete log](../../.raven/agentpolicy-terra-independent/model.log)).
These results cover existing helpers only. Admission, grant binding, the Miko
worker, production replay, differential and allocation-failure checks, and
semantic negative controls remain outstanding. The listener-dependent full suite
was not run under the explicit no-network restriction.

Latest independent recheck: the existing 19 native tests passed with `-vet`,
bad-memory checking and one test thread in both modes. Debug exited 0 with seed
58510740819042 ([complete log](../../.raven/agentpolicy-terra-final/none.log));
optimized exited 0 with seed 58525230428839
([complete log](../../.raven/agentpolicy-terra-final/speed.log)). The commands
and final statuses are in the logs. The Quint check exited 1 because
`model.qnt` is absent ([complete log](../../.raven/agentpolicy-terra-final/model.log)).
These tests cover only the existing helpers. Admission, grants, the Miko worker,
production replay, differential and allocation-failure checks, and semantic
negative controls remain missing. The listener-dependent full suite was not
run under the no-network restriction. This is not an R4 acceptance pass.

Fresh independent foreground verification ran the 20 existing helper tests with
`-vet`, bad-memory checking and one thread in both modes. Debug exited 0 with
seed 59251020764328 ([complete log](../../.raven/agentpolicy-terra-fresh/none.log));
optimized exited 0 with seed 59264763343723
([complete log](../../.raven/agentpolicy-terra-fresh/speed.log)). The Quint check
exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-fresh/model.log)). These results
cannot verify admission, grant binding, a worker, replay, differential cases,
allocation failures or negative controls, which remain unimplemented. The full
suite was not run because its listener conflicts with the no-network constraint.
# Independent recheck: incomplete production contract

With `ODIN_BUILD_ROOT=/private/tmp/noko-agentpolicy-builds` and a private
checkout-hashed run directory, `mise exec -- odin test odin/agentpolicy -vet
-o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentpolicy-terra-recheck/MODE` ran in the foreground:

| Mode | Tests | Seed | Exit | Complete log |
| --- | ---: | ---: | ---: | --- |
| none | 20 | 60156238110561 | 0 | `.raven/agentpolicy-terra-recheck/none.log` |
| speed | 20 | 60174980501642 | 0 | `.raven/agentpolicy-terra-recheck/speed.log` |

`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the
model is absent; complete log `.raven/agentpolicy-terra-recheck/model.log`.
These tests cover existing helpers only. Admission, grants, the worker and
production replay are absent, so the required production-path, differential,
allocation-failure and semantic negative-control checks cannot yet pass.
The listener-dependent full suite was not run under the no-network constraint.


Independent identity rejection check: added a native test for each zero ticket
identity field and inert invalid pre-dispatch operations. With checkout-hashed
scratch, `mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentpolicy-terra-identity/MODE` completed in the foreground:

| Mode | Tests | Seed | Exit | Complete log |
| --- | ---: | ---: | ---: | --- |
| none | 21 | 60493991404167 | 0 | `.raven/agentpolicy-terra-identity/none.log` |
| speed | 21 | 60513809931339 | 0 | `.raven/agentpolicy-terra-identity/speed.log` |

`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the
model is absent (`.raven/agentpolicy-terra-identity/model.log`). These tests
exercise the private lifecycle helper, not the missing admission, grant, worker,
or replay. Differential, allocation-failure and semantic negative controls
remain outstanding. The full suite was not run because its listener conflicts
with the explicit no-network instruction. R4 acceptance remains failed.
# Independent foreground recheck

The 21 existing helper tests passed with `-vet`, bad-memory checking and one
thread in both modes. `mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentpolicy-terra-final-check/MODE` exited 0 for `none` (seed
60744201462283; [log](../../.raven/agentpolicy-terra-final-check/none.log))
and `speed` (seed 60761886147916;
[log](../../.raven/agentpolicy-terra-final-check/speed.log)). Checkout-hashed
private scratch was used and cleaned. `.raven/raven quint check
odin/agentpolicy/model.qnt` exited 1 because the model is absent
([log](../../.raven/agentpolicy-terra-final-check/model.log)).

These results cover helpers only. Admission, grant binding, the Miko worker,
model and replay remain absent; production-path, differential, allocation-failure
and negative-control verification is therefore incomplete. The repository-wide
suite was not run because it opens a listener and this turn prohibits network.


# Publication evidence recheck

The independent native test `lifecycle_publication_requires_all_evidence`
checks the reviewed publication conjunction by removing each required fact in
turn, and checks that absent usage is not committed on an otherwise successful
settlement. This exercises the private lifecycle helper only.

Foreground `mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentpolicy-terra-publication/MODE` ran with checkout-hashed
scratch. Debug completed 22 tests, seed 61011454037801, exit 0
([complete log](../../.raven/agentpolicy-terra-publication/none.log)); optimized
completed 22 tests, seed 61027253843947, exit 0
([complete log](../../.raven/agentpolicy-terra-publication/speed.log)).
Admission, grants, the worker, model, replay and their required differential,
allocation-failure and negative-control checks remain missing. The full suite
was not run because its listener conflicts with the no-network instruction.

# Independent verification of current helpers

Foreground `mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentpolicy-terra-independent/MODE` completed with checkout-hashed
scratch. Both modes passed 22 tests: debug exited 0 (seed 61298412631340;
[log](../../.raven/agentpolicy-terra-independent/none.log)) and optimized
exited 0 (seed 61313352308755;
[log](../../.raven/agentpolicy-terra-independent/speed.log)).
`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the
model is missing ([log](../../.raven/agentpolicy-terra-independent/model.log)).
These are helper tests, not verification of the absent admission, grants,
worker or replay. Differential tests, allocation-failure tests and semantic
negative controls remain outstanding. The full suite was not run because it
opens a listener, prohibited by the no-network instruction.

# Independent latest foreground check

With checkout-hashed private scratch, `mise exec -- odin test odin/agentpolicy
-vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-terra-latest/MODE` completed
22 tests in each mode. Debug exited 0 with seed 61509019117962
([complete log](../../.raven/agentpolicy-terra-latest/none.log)); optimized
exited 0 with seed 61526776022101
([complete log](../../.raven/agentpolicy-terra-latest/speed.log)).
`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the
model is absent ([complete log](../../.raven/agentpolicy-terra-latest/model.log)).
These helper checks do not exercise the missing production admission, grant,
worker, or replay. The required differential, allocation-failure and semantic
negative-control checks remain outstanding. The full suite was not run because
its listener conflicts with the no-network instruction.

# Foreground independent verification

With checkout-hashed private scratch and bad-memory checking, the existing
22 helper tests passed in debug mode (exit 0, seed 61761866976710;
[complete log](../../.raven/agentpolicy-terra-session/none.log)) and optimized
mode (exit 0, seed 61781062246216;
[complete log](../../.raven/agentpolicy-terra-session/speed.log)). The Quint
check exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-session/model.log)).
Admission, grant issuance, the production worker, model and replay are absent;
these helper tests do not establish the production contract. Differential,
allocation-failure, negative-control and integration checks remain outstanding.
The listener-dependent full suite was not run under the no-network instruction.

# Independent current verification

With checkout-hashed private scratch and bad-memory checking, the existing 22
helper tests passed in debug mode (exit 0, seed 61963307651122;
[complete log](../../.raven/agentpolicy-terra-current-run/none.log)) and
optimized mode (exit 0, seed 61984039881499;
[complete log](../../.raven/agentpolicy-terra-current-run/speed.log)). The Quint
check exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-current-run/model.log)).
These checks do not establish the missing admission, grant binding, worker,
model or production replay. Differential, allocation-failure, semantic
negative-control and integration verification remain outstanding. The full
suite was not run because its listener conflicts with the no-network constraint.

# Independent handoff 108 verification

With checkout-hashed scratch, `mise exec -- odin test odin/agentpolicy -vet
-o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-terra-108/MODE` passed
22 existing helper tests in each mode: debug exit 0, seed 62189610676155
([log](../../.raven/agentpolicy-terra-108/none.log)); optimized exit 0,
seed 62203728169748 ([log](../../.raven/agentpolicy-terra-108/speed.log)).
`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the
model is absent ([log](../../.raven/agentpolicy-terra-108/model.log)).
Admission, grant issuance, worker and replay are absent, so these tests do
not verify the production contract. Differential, allocation-failure,
semantic negative-control and integration checks remain outstanding. The full
suite was not run because its listener conflicts with the no-network constraint.

# Independent verification of handoff 112

With checkout-hashed private scratch, the existing 22 helper tests passed with
`-vet`, bad-memory checking and one thread in both modes: debug exit 0, seed
62390896685147 ([complete log](../../.raven/agentpolicy-terra-112/none.log));
optimized exit 0, seed 62409425362545
([complete log](../../.raven/agentpolicy-terra-112/speed.log)). The Quint
check exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-112/model.log)). These checks
cannot establish the missing admission, grant, worker and production replay
contract. Differential, allocation-failure, negative-control and integration
verification remain outstanding. The repository-wide suite was not run because
its listener conflicts with the explicit no-network instruction.

# Independent verification of handoff 120

Using checkout-hashed scratch under `/private/tmp/agentpolicy-builds`, the focused
`mise exec -- odin test odin/agentpolicy -vet` checks with bad-memory checking
and one thread passed all 22 existing helper tests in both modes: `-o:none`
exit 0, seed 62894020162226 ([complete log](../../.raven/agentpolicy-terra-120/none.log));
`-o:speed` exit 0, seed 62907369409432
([complete log](../../.raven/agentpolicy-terra-120/speed.log)). The command
`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the
model is absent ([complete log](../../.raven/agentpolicy-terra-120/model.log)).
These tests do not establish the missing admission, grants, worker, replay,
differential, allocation-failure or integration behavior. The full suite was
not run because the no-network instruction excludes its loopback listener.

# Partial admission check

Foreground `mise exec -- odin test odin/agentpolicy -vet -o:none
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentpolicy-admission/test` completed 23 tests, exit 0, seed
63140876433767. Complete log: `.raven/agentpolicy-admission/test-final.log`.
The new test checks an accepted Codex route, consent and workspace mask
denial, nested home rejection, blocked transport, and noncanonical vendor.
This is not verification of the complete admission contract or R4. Grant,
worker, model, replay, integration and the required broader checks remain
absent. The full suite is not run because it opens a network listener, which
is prohibited for this turn.

# Independent admission authority check

`admission_rejects_each_independent_authority` checks that removing the turn
operation or text output from any one of policy, launcher, and workspace
causes denial, even when the other authorities permit it. The accepted baseline
is also checked. With checkout-hashed isolated scratch, the focused Odin tests
ran in the foreground with vet, bad-memory checking, and one test thread.
Debug passed 24 tests, seed 63218106324784, exit 0
([complete log](../../.raven/agentpolicy-terra-admission/none.log)); optimized
passed 24 tests, seed 63232980766242, exit 0
([complete log](../../.raven/agentpolicy-terra-admission/speed.log)).
These results cover only existing admission and helper code. Grant issuance,
worker, model, replay, differential checks, allocation failure checks, negative
controls, and integration are still absent. The full suite was not run because
its listener conflicts with the no-network instruction.

# Independent admission boundary checks

`admission_rejects_invalid_workspace_and_limits` exercises workspace path
containment and malformed components, and zero or excessive limits, through
`resolve`. With checkout-hashed scratch, the foreground command
`mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentpolicy-terra-132/MODE` passed 26 tests in both modes:
`none` exit 0, seed 63802433035125 ([log](../../.raven/agentpolicy-terra-132/none.log));
`speed` exit 0, seed 63824620357519 ([log](../../.raven/agentpolicy-terra-132/speed.log)).
The foreground `.raven/raven quint check odin/agentpolicy/model.qnt` exited 1
because the file is absent ([log](../../.raven/agentpolicy-terra-132/model.log)).
These checks do not establish the missing grant, worker, model, replay,
differential, allocation-failure, negative-control, or integration contract.
The full suite was not run because its listener conflicts with the no-network
instruction. R4 acceptance remains failed.

# Admission request validation

The request validation test checks missing required fields and unknown enum
ordinals before authority checks, and distinguishes a known unsupported tool.
With checkout-hashed private scratch, `mise exec -- odin test odin/agentpolicy
-vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-admission-current/test`
completed 27 tests, seed 64074543305527, exit 0. Complete log:
`.raven/agentpolicy-admission-current/test-final.log`. This does not verify the
missing grant, worker, model, replay, or integration contract. The full suite
was not run because its listener conflicts with the explicit no-network limit.

# Independent verification of handoff 136

`admission_request_tags_and_operation_pairings` checks unknown operation,
output and decision tags, incompatible turn and fetch choices, both supported
names for the unimplemented decision operation, and unexpected fetch data.
With checkout-hashed private scratch, vet, bad-memory checking and one test
thread, the foreground native runs each passed 28 tests: debug exit 0, seed
64154684113215 ([complete log](../../.raven/agentpolicy-terra-136/none.log));
optimized exit 0, seed 64174786001349
([complete log](../../.raven/agentpolicy-terra-136/speed.log)). The foreground
Quint check exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-136/model.log)). These tests
cover admission and other existing helpers only. Grant issuance, the worker,
model, production replay, differential cases, allocation-failure controls,
negative controls and integration verification remain outstanding. The full
suite was not run because its listener conflicts with the no-network constraint.

# Independent verification of handoff 144

Using checkout-hashed private scratch, `mise exec -- odin test odin/agentpolicy
-vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-terra-144/MODE` completed
28 existing helper tests in both modes. Debug exited 0, seed 64715331985839
([complete log](../../.raven/agentpolicy-terra-144/none.log)); optimized exited
0, seed 64740208237810 ([complete log](../../.raven/agentpolicy-terra-144/speed.log)).
The foreground `.raven/raven quint check odin/agentpolicy/model.qnt` exited 1:
the model is absent ([complete log](../../.raven/agentpolicy-terra-144/model.log)).
These checks do not verify the absent production grant, worker, model, replay,
differential, allocation-failure, negative-control or integration contract. The
full suite was not run because it opens a listener, prohibited by this turn's
no-network instruction. R4 acceptance remains failed.

# Independent binding verification

`admission_rejects_changed_binding` checks the accepted baseline and rejects
changes to each attempt identity field, prompt, pinned revisions and paths.
With checkout-hashed private scratch, foreground `mise exec -- odin test
odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-terra-binding/MODE`
passed 29 tests in both modes: debug exit 0, seed 65390424582921
([log](../../.raven/agentpolicy-terra-binding/none.log)); optimized exit 0,
seed 65413911344792 ([log](../../.raven/agentpolicy-terra-binding/speed.log)).
`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the
model is absent ([log](../../.raven/agentpolicy-terra-binding/model.log)).
These checks do not establish the missing grant, worker, model, replay,
differential, allocation-failure, negative-control or integration contract.
The full suite was not run because it opens a listener, prohibited by this turn.

# Internal grant primitive

With checkout-hashed private scratch (`ODIN_BUILD_ROOT=/private/tmp/noko-builds`),
`mise exec -- odin test odin/agentpolicy -vet -o:none
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentpolicy-grant/test` completed in the foreground: 30 tests
passed, seed 66267797526619, exit 0. Complete log:
`.raven/agentpolicy-grant/test.log`. The new test covers forged routes, wrong
serials, reservation and spending once; it does not establish atomic lifecycle
settlement or production execution. The model and worker remain missing. The
repository-wide suite was not run because its flowapi tests open a network
listener, contrary to the explicit no-network constraint.
# Independent grant binding check

The internal grant test now resolves two independently valid routes differing in
prompt, then verifies that the second cannot reserve the first route's grant.
It also checks zero serial rejection and that rejected reservations and spends
preserve the owner's state. This exercises the private primitive only; no worker
or atomic grant/lifecycle integration exists yet.

With checkout-hashed private scratch, foreground `mise exec -- odin test
odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-terra-grant/MODE` passed
31 tests in both modes: `none` exit 0, seed 66379247689123
([log](../../.raven/agentpolicy-terra-grant/none.log)); `speed` exit 0,
seed 66398298347093 ([log](../../.raven/agentpolicy-terra-grant/speed.log)).
The required production worker, Quint model, replay, differential checks and
integration checks remain absent. The network-prohibited full suite was not run.

# Grant/lifecycle integration check

Foreground `mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`
with checkout-hashed private scratch passed 32 tests in both modes: `none`,
seed 66652770197536, exit 0 ([log](../../.raven/agentpolicy-integrated/test.log));
`speed`, seed 66709556347908, exit 0
([log](../../.raven/agentpolicy-integrated/speed.log)). The new test covers
reservation, wrong-owner and premature settlement rejection, successful
settlement and terminal stuttering. It does not verify a production worker.
The model, replay and worker remain absent; R4 acceptance is incomplete.


# Independent ticket identity verification

`lifecycle_rejects_each_ticket_field_without_mutation` changes each of the six
attempt fields and the grant serial independently. It checks that a wrong ticket
cannot dispatch, stop, observe, or settle and leaves the lifecycle unchanged.
Foreground `mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` with
checkout-hashed scratch passed 34 tests in both modes: debug exit 0, seed
67171336281360 ([complete log](../../.raven/agentpolicy-terra-172/none.log));
optimized exit 0, seed 67203399172546
([complete log](../../.raven/agentpolicy-terra-172/speed.log)). These private
helper tests do not establish the production contract. The worker, public
transitions, model, replay and requested differential, allocation-failure,
negative-control and integration verification remain outstanding. The full
suite was not run because its listener conflicts with the no-network constraint.

# Independent verification of handoff 176

Using checkout-hashed private scratch, foreground `mise exec -- odin test
odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1` passed 34 helper tests in both modes: debug exit 0,
seed 67520869173809 ([complete log](../../.raven/agentpolicy-terra-176/none.log));
optimized exit 0, seed 67543460540813
([complete log](../../.raven/agentpolicy-terra-176/speed.log)). The foreground
`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the model
is absent ([complete log](../../.raven/agentpolicy-terra-176/model.log)). The
production worker, public transitions, model, replay, differential checks,
allocation failure controls, semantic negative controls and integration tests
remain outstanding. The full suite was not run because its listener conflicts
with the explicit no-network instruction. R4 acceptance remains failed.

# Independent verification of handoff 180

With checkout-hashed private scratch, foreground `mise exec -- odin test
odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1` passed 34 existing helper tests in each mode:
debug exit 0, seed 67888687438864 ([log](../../.raven/agentpolicy-terra-180/none.log));
optimized exit 0, seed 67925063860190 ([log](../../.raven/agentpolicy-terra-180/speed.log)).
`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the model
is absent ([log](../../.raven/agentpolicy-terra-180/model.log)). The worker,
public replay transitions, replay consumer, differential tests, allocation
failure tests and negative controls are absent. The existing private helper
tests cannot establish the production contract. The full suite was not run
because it opens a listener, conflicting with the no-network instruction.
R4 acceptance remains failed.

# Independent verification of handoff 188

With checkout-hashed private scratch, foreground `mise exec -- odin test
odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1` passed 35 existing helper tests in each mode:
debug exit 0, seed 69546318570230 ([complete log](../../.raven/agentpolicy-terra-188/none.log));
optimized exit 0, seed 69587074520700 ([complete log](../../.raven/agentpolicy-terra-188/speed.log)).
The foreground Quint check exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-188/model.log)). These tests do
not establish the missing production worker, public replay, model, differential,
allocation-failure, negative-control, or integration contract. The full suite
was not run because its listener conflicts with the no-network constraint.
R4 acceptance remains failed.

# Independent verification of handoff 192

`grant_begin_rejects_busy_lifecycle_without_mutation` checks that a busy
lifecycle cannot consume a fresh grant, that both objects are unchanged, and
that a subsequent valid reservation succeeds. With checkout-hashed private
scratch, vet, one test thread and bad-memory checking, all 36 package tests
passed in debug (exit 0, seed 69949782267830;
[log](../../.raven/agentpolicy-terra-192/none.log)) and optimized mode (exit 0,
seed 69991244474467; [log](../../.raven/agentpolicy-terra-192/speed.log)).
The Quint check exited 1 because `model.qnt` is absent
([log](../../.raven/agentpolicy-terra-192/model.log)). The production worker,
public transitions, model, replay, differential, allocation-failure,
negative-control and integration checks remain outstanding. The full suite
was not run because its listener conflicts with the no-network restriction.

# Authority mask validation

Admission now rejects invalid bits in policy, launcher and workspace operation
and output masks. The focused test exercises invalid operation and output bits.
Foreground `mise exec -- odin test odin/agentpolicy -vet -o:none
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` passed
36 tests, seed 70330824198066, exit 0
([complete log](../../.raven/agentpolicy-current/recheck.log)). The worker,
public transitions, model, replay and production acceptance remain incomplete.
# Independent verification, 2026-12-17

The current implementation is incomplete: the production worker, public
transitions, model and replay are absent, so these helper tests do not verify
the R4 consumer contract. The proof was not rechecked in this run.

From the repository root, `mise exec -- odin test odin/agentpolicy -vet
-o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1` passed 36 tests (seed 70425849634792, exit 0;
[complete log](../../.raven/agentpolicy-terra-verify/none.log)). The same
command with `-o:speed` passed 36 tests (seed 70464974164028, exit 0;
[complete log](../../.raven/agentpolicy-terra-verify/speed.log)). Both used
an output binary in checkout-hashed scratch and the pinned mise toolchain.

`.raven/raven quint check odin/agentpolicy/model.qnt` failed because the
model is absent (exit 1; [complete log](../../.raven/agentpolicy-terra-verify/model.log)).
Replay, differential cases, allocation failures, negative controls and
consumer integration remain unverified. The full suite was not run because
its listener conflicts with the explicit no-network constraint.

# Independent verification of handoff 200

From the repository root, with checkout-hashed isolated scratch, `mise exec --
odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`
passed the 36 existing helper tests in debug (seed 70860281282017, exit 0;
[complete log](../../.raven/agentpolicy-terra-200/none.log)) and optimized
mode (seed 70903109016248, exit 0;
[complete log](../../.raven/agentpolicy-terra-200/speed.log)). The foreground
`.raven/raven quint check odin/agentpolicy/model.qnt` exited 1 because the
model is absent ([complete log](../../.raven/agentpolicy-terra-200/model.log)).

The production worker and public transitions, model, replay, differential
checks, allocation failure and negative controls remain absent. These helper
tests do not establish the production contract. The proof was not rechecked.
The full suite was not run because it opens a listener and the task prohibits
network use. R4 acceptance remains failed.

# Deadline small-domain verification

`deadline_small_domain_exhaustive` checks all pairs of observations over a
small range of start times and budgets, including expiry, repeated samples,
and regression, against the reviewed elapsed-time invariant. With isolated
checkout-hashed scratch, the focused test command with vet and bad-memory
checking passed 38 tests in debug (exit 0, seed 71640445293191;
[log](../../.raven/agentpolicy-terra-208/none.log)) and optimized mode
(exit 0, seed 71683638303063;
[log](../../.raven/agentpolicy-terra-208/speed.log)). The Quint check exited 1
because `model.qnt` is absent ([log](../../.raven/agentpolicy-terra-208/model.log)).
The production worker, model, replay, differential, allocation-failure,
negative-control and integration checks remain outstanding. The full suite
was not run because it opens a listener and this task prohibits network use.
# Independent verification of handoff 212

With checkout-hashed isolated scratch, the existing 38 helper tests passed in
debug (exit 0, seed 72061486159561; [complete log](../../.raven/agentpolicy-terra-212/none.log))
and optimized mode (exit 0, seed 72109064737242; [complete log](../../.raven/agentpolicy-terra-212/speed.log)),
using vet, one test thread and bad-memory checking. The Quint check failed
because `model.qnt` is absent (exit 1; [complete log](../../.raven/agentpolicy-terra-212/model.log)).
The worker, public transitions and production replay are absent, so the tests
do not verify the production consumer. Differential, allocation-failure,
negative-control and integration verification remain outstanding. The full
suite was not run because its listener conflicts with the no-network constraint.


# Independent verification of handoff 220

`lifecycle_done_rejects_all_late_actions` checks that both successful and
stopped settlements reject late begin, dispatch, observation, stop and finish
without changing state. With checkout-hashed scratch, vet, one test thread and
bad-memory checking, 40 helper tests passed in debug (exit 0, seed
72896991834289; [log](../../.raven/agentpolicy-terra-220/none.log)) and
optimized mode (exit 0, seed 72939912276462;
[log](../../.raven/agentpolicy-terra-220/speed.log)). The Quint check failed
because `model.qnt` is absent (exit 1;
[log](../../.raven/agentpolicy-terra-220/model.log)). The production worker,
public transitions, model, replay, differential, allocation-failure,
negative-control and integration checks remain outstanding. The proof was not
rechecked; the full suite was not run because it opens a listener, prohibited
by the task's no-network restriction. These helper tests do not establish R4
acceptance.
# Independent verification of handoff 228

With checkout-hashed isolated scratch, `mise exec -- odin test
odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1` passed 41 existing helper tests in debug (exit 0,
seed 73630363222964; [complete log](../../.raven/agentpolicy-terra-228/none.log))
and optimized mode (exit 0, seed 73675647011132;
[complete log](../../.raven/agentpolicy-terra-228/speed.log)). Foreground
`.raven/raven quint check odin/agentpolicy/model.qnt` failed with exit 1 because
the model is absent ([complete log](../../.raven/agentpolicy-terra-228/model.log)).
These tests do not establish the missing worker, public transitions, model,
replay or integration contract. Differential tests, allocation-failure tests
and negative controls are also outstanding. The proof was not rechecked and
the full suite was not run because it opens a listener, which the no-network
constraint prohibits. R4 acceptance remains failed.


# Independent verification of handoff 240

With checkout-hashed isolated scratch, the existing 41 helper tests passed with
vet and bad-memory checking in debug (exit 0, seed 75011087707460;
[complete log](../../.raven/agentpolicy-terra-240/none.log)) and optimized mode
(exit 0, seed 75062147678060;
[complete log](../../.raven/agentpolicy-terra-240/speed.log)). The Quint check
failed with exit 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-240/model.log)). The production
worker, public replay transitions, model, replay, differential tests,
allocation-failure tests, negative controls and integration checks remain
outstanding. These helper tests do not establish R4 acceptance. The proof was
not rechecked and the full suite was not run because it opens a listener,
which conflicts with the task's no-network restriction.

# Independent verification of handoff 244

`grant_transitions_reject_missing_state_without_mutation` exercises nil grant
and lifecycle arguments and checks that the other object remains unchanged.
With checkout-hashed scratch under `/private/tmp/noko-odin-builds`, the pinned
`mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`
passed 42 tests in debug (exit 0, seed 75436547016029;
[complete log](../../.raven/agentpolicy-terra-244/none.log)) and optimized
mode (exit 0, seed 75486973926054;
[complete log](../../.raven/agentpolicy-terra-244/speed.log)). The Quint check
failed because `model.qnt` is absent (exit 1;
[complete log](../../.raven/agentpolicy-terra-244/model.log)). The worker,
public replay transitions, model, replay, differential, allocation-failure,
negative-control and integration verification remain outstanding. The proof
was not rechecked. The full suite was not run because it opens a listener,
which conflicts with the explicit no-network instruction. These helper tests
do not establish R4 acceptance.

### Terra verification, current handoff

Foreground `mise exec -- odin test odin/agentpolicy -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`
with checkout-hashed private scratch passed 42 existing helper tests in both
modes: debug exit 0, seed 76302742119322 ([log](../../.raven/agentpolicy-terra-252/none.log));
optimized exit 0, seed 76357498424669 ([log](../../.raven/agentpolicy-terra-252/speed.log)).
The foreground `.raven/raven quint check odin/agentpolicy/model.qnt` exited 1
because the model is absent ([log](../../.raven/agentpolicy-terra-252/model.log)).
These checks do not verify the missing worker, public transitions, replay or
integration contract. The proof was not rechecked. The repository-wide suite
was not run because its listener conflicts with the no-network instruction.
# Independent verification of handoff 260

`lifecycle_stream_small_domain` enumerates two-event sequences across small
event and byte limits, checking accepted counters and the stopped state after
a limit is exceeded. This exercises a private primitive, not the missing
production worker or replay API.

With checkout-hashed private scratch, the pinned `mise exec -- odin test
odin/agentpolicy -vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1` passed 43 tests in both modes: debug exit 0,
seed 77288881805152 ([log](../../.raven/agentpolicy-terra-260/none.log));
optimized exit 0, seed 77340101737337
([log](../../.raven/agentpolicy-terra-260/speed.log)). The prior model check
failed because `model.qnt` is absent
([log](../../.raven/agentpolicy-current-diagnostic/model.log), exit 1).
The worker, public transitions, model, replay, differential, allocation-failure,
negative-control and integration verification remain outstanding. The proof
was not rechecked; the full suite was not run because it opens a listener,
which conflicts with the no-network constraint. R4 acceptance remains failed.

# Independent verification of handoff 264

The existing 43 helper tests passed with vet, bad-memory checking and one test
thread in debug (exit 0, seed 77756265874849;
[complete log](../../.raven/agentpolicy-terra-264/none.log)) and optimized mode
(exit 0, seed 77815196797052;
[complete log](../../.raven/agentpolicy-terra-264/speed.log)). The Quint check
exited 1 because `model.qnt` is absent
([complete log](../../.raven/agentpolicy-terra-264/model.log)). These tests do
not establish the production contract: the worker, public replay transitions,
model, replay, differential checks, allocation-failure checks, negative controls
and integration verification remain outstanding. The full suite was not run
because its listener conflicts with the explicit no-network constraint.


# Independent verification of handoff 272

With checkout-hashed private scratch, the existing 43 helper tests passed with
vet, bad-memory checking and one test thread in debug (exit 0, seed
78698522708703; [log](../../.raven/agentpolicy-terra-272/none.log)) and
optimized mode (exit 0, seed 78748919271822;
[log](../../.raven/agentpolicy-terra-272/speed.log)). The Quint check failed
because `model.qnt` is absent (exit 1;
[log](../../.raven/agentpolicy-terra-272/model.log)). The production worker,
public replay transitions, model, replay, differential, allocation-failure,
negative-control and integration verification remain outstanding. These helper
tests do not establish R4 acceptance. The proof was not rechecked and the full
suite was not run because its listener conflicts with the no-network constraint.


# Public transition increment

An external package exercises issue, stale reservation, dispatch, wrong-owner
settlement and successful coupled settlement. With checkout-hashed isolated
scratch, `mise exec -- odin test odin/agentpolicy/transitiontest -vet -o:none
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` exited 0
(seed 79112047754117; complete log
[here](../../.raven/agentpolicy-public-transitions/test.log)). The same flags
on `odin/agentpolicy` passed 43 tests, exit 0, seed 79163296786239 (complete
[log](../../.raven/agentpolicy-public-transitions/package-test.log)). These
tests do not establish the missing worker, model or replay contract. The
repository-wide suite was not run because its listener conflicts with the
explicit no-network restriction.

## Control sampling increment

The package test with vet and bad-memory checking passed 45 tests (exit 0,
seed 79720870628427); complete log: `.raven/agentpolicy-control/test.log`.
The tests cover flag precedence, sticky stop, ticket substitution and clock
regression. This does not exercise concurrent stores, Miko, the missing worker
or model. `mise run test` was not run: its full-suite network listener conflicts
with the explicit no-network instruction. The earlier independent model check
still fails because `odin/agentpolicy/model.qnt` is absent.

## Independent public binding substitutions

The external transition test now independently resolves alternate routes for
each attempt identifier, prompt, model, policy revision, launcher identity
and revision, workspace identity and revision, executable, home paths, and
selected limits. Each alternate must be rejected without changing either
object, and the original route must still reserve the grant.

With checkout-hashed scratch, the pinned `mise exec -- odin test
odin/agentpolicy/transitiontest -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`
passed both tests in debug (exit 0, seed 79827807705722;
[log](../../.raven/agentpolicy-terra-binding/none.log)) and optimized mode
(exit 0, seed 79866105336621;
[log](../../.raven/agentpolicy-terra-binding/speed.log)). This covers the
public pure transitions, not the absent worker. Model, replay, differential,
allocation-failure, negative-control and consumer integration checks remain
open. The full suite was not run because its listener conflicts with the
explicit no-network constraint.

## Independent settlement ticket substitutions

The external transition test changes each of the six attempt fields and the
serial before settlement, checks both objects remain unchanged, then checks
premature and duplicate settlement. The pinned `mise exec -- odin test
odin/agentpolicy/transitiontest -vet -o:MODE
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`
passed both tests in debug (exit 0, seed 80539660199517;
[log](../../.raven/agentpolicy-terra-284/none.log)) and optimized mode
(exit 0, seed 80581734106300;
[log](../../.raven/agentpolicy-terra-284/speed.log)). The model check exited 1
because `model.qnt` is missing ([log](../../.raven/agentpolicy-terra-284/model.log)).
The production worker, model, replay, differential and integration checks
remain outstanding. The full suite was not run because it opens a listener,
which conflicts with the no-network constraint.

### Independent control-bound reservation substitution check

The external transition test now sends each independently valid substituted
route through `controlled_begin`, checks that grant, lifecycle and control
remain unchanged on `Stale`, and then reserves with the original binding. It
also covers both byte limits and the workspace paths in addition to the
previous identity, revision, model, prompt, event and deadline substitutions.
The two external tests passed with vet and bad-memory checking in debug
(exit 0; [log](../../.raven/agentpolicy-independent-290/transition.log)) and
optimized mode (exit 0; [log](../../.raven/agentpolicy-independent-290/transition-speed.log)).
These do not exercise a worker or establish the complete contract. The next
production dependency is the Miko worker; the model, production replay,
differential checks and integration fixtures remain open. The repository-wide
suite was not run because its listener conflicts with the no-network instruction.

### Independent pre-dispatch revocation check

`public_revocation_before_dispatch_never_publishes` exercises the public
transitions from an external package: simultaneous revocation, cancellation,
and expiry select revocation; a stopped held run rejects dispatch; settlement
spends the grant without charging or publishing output or usage; and duplicate
settlement preserves state. The three external tests passed with vet and
bad-memory checking in debug (exit 0, seed 81698810311943;
[log](../../.raven/agentpolicy-terra-292/none.log)) and optimized mode (exit 0,
seed 81741641126323; [log](../../.raven/agentpolicy-terra-292/speed.log)).
These checks do not exercise a Miko worker. The worker, model, production
replay, differential and integration verification remain open. The previous
model check failed because `model.qnt` is absent. The full suite was not run:
its listener conflicts with the explicit no-network constraint.

### Terra deadline binding regression

The external transition consumer checks that a mismatched held grant cannot
start control or change the owner state, then samples the actual held grant's
three-millisecond deadline and settles the resulting pre-dispatch timeout
without charge or publication. The focused debug consumer run passed four
tests, exit 0: `.raven/agentpolicy-terra-deadline/test.log`. This does not
exercise the missing production worker, model, replay, or integration gates.
The next dependency remains the production worker and complete public decision
path described in the implementation order.

### Terra result allocation and partial model retry

`worker/result_test.odin` counts the approved-object parser's allocations and
fails each one independently. It checks out-of-memory classification and no
published boolean, with the test runner's allocation tracking. Three worker
unit tests passed in both checked and optimized modes, exit 0; complete logs:
`.raven/agentpolicy-terra-result/none.log` and `speed.log`. This tests the
validator directly, not a Miko invocation or worker ownership transfer.

`model.qnt` is a partial independent held/run/stop/settlement model; it has
`init`, `step`, `safe`, and named runs. It does not yet model admission,
reservation, full ticket identity, progress, accounting, or worker decisions.
`.raven/raven quint check odin/agentpolicy/model.qnt` exited 0, complete log
`.raven/agentpolicy-terra-result/model-check.log`. `.raven/raven quint test
odin/agentpolicy/model.qnt` exited 1 after the simulator reported no violation:
production replay is absent and the generated initial state could not be
compared. Complete log: `.raven/agentpolicy-terra-result/model-test.log`, trace
`.raven/traces.3621084426/0.itf.json`. This is not a passing model/replay gate.

The next production dependency is `worker.execute` (closed Miko selection,
reservation, cancellation, return, settlement and output ownership). Expand
the model and implement replay against the real decisions, Lean/Odin vectors,
worker allocation failures and pristine-mutant-restored controls before the
command gate. The full suite was not rerun in this retry because the earlier
completed run in `.raven/agentpolicy-terra-retry/mise-test.log` attempted a
socket listener, conflicting with the explicit no-network scope. CLI,
GraphQL, process restart, RC3 handover and P6 service acceptance remain open.
The detailed source mapping, all nine provider replacement IDs, intended
consumers and fixture requirements are in `design-review.md` ledger sections;
no historical exclusion has been accepted as evidence of completion.

### Independent replay negative control (retry 316)

`check.py` now builds the production replay and runs an independently authored
initial/dispatch trace, a copy with only the expected `charged` observation
changed, and the pristine trace again. The first and restored runs exited 0;
the mutant exited 1 at step 1 with `field charged: expected false actual true`.
Complete per-run logs and traces are in
`.raven/agentpolicy-check/control.w31uedf7/`. The foreground command
`ODIN_BUILD_ROOT=/private/tmp/noko-builds mise exec -- python -B
odin/agentpolicy/check.py` exited 1, intentionally: the command gate is incomplete.
Complete command log: `.raven/agentpolicy-terra-316/check-final.log`.
The control checks one replay observation; it does not establish full replay
coverage. Lean/Odin differential cases, complete allocator failure coverage,
process fixtures, further semantic controls, and the full model remain open.
The proof and reviewed design were not changed. The full suite was not run
because its PDF test opens a listener and this turn prohibits network access.

RC3's handover and provider overflow, RC1/RC2/RC4 downstream recovery and
P6 CLI, GraphQL and restart consumers remain pending; the P6 historical
close failure at `p6-plugin-host-catalog.md:325` and its correction at
`:1221` require teardown and restart evidence. Source mappings, alternatives,
and the exact replacement IDs and unresolved fixtures are in the
`design-review.md` evidence ledger. This package-only control does not
accept any exclusion or establish the command or independent review gate.

### Independent replay observation controls

`check.py` now runs a separate pristine, single-observation mutant, and restored
production replay for each of phase, charge, publication, spending, and stop.
Each mutant must exit 1 with the predicted step, action, field, and expected
and actual values; each pristine and restored trace must exit 0. The five
controls passed. Foreground `ODIN_BUILD_ROOT=/private/tmp/noko-builds mise exec
-- python -B odin/agentpolicy/check.py` exited 1 because the remaining gate is
explicitly incomplete. Complete command log:
`.raven/agentpolicy-terra-controls-final.log`; individual traces and logs:
`.raven/agentpolicy-check/control.gia7kzrt/`. An earlier wrapper exited 1
because zsh reserves `status`; its check output is
`.raven/agentpolicy-terra-controls.log` and is not the final command evidence.

These controls exercise the partial lifecycle replay only. Lean/Odin differential
vectors, full allocation failures, Claude and Codex process fixtures, complete
model and replay, additional semantic controls, and independent command and
review gates remain open. RC3 handover and provider overflow, RC1, RC2 and RC4,
P6 CLI, GraphQL and restart consumers remain pending. The historical P6 close
failure at `p6-plugin-host-catalog.md:325` and correction at `:1221`, and the
replacement IDs, consumers, fixtures and unresolved outcomes are recorded in
`design-review.md`. No exclusion is accepted by this package check. The full
suite was not rerun because its PDF test opens a listener, contrary to this
turn's no-network restriction.

### Offline Claude worker fixture

External consumer `worker/integration/fixture_test.odin` exercised the real
Miko Claude process with the existing `model` fixture and verified a spent grant,
one charged attempt, valid usage and published `Hello`. The fixture checks argv,
environment and stdin. Debug with vet and allocator tracking exited 0 (one test,
seed 88562973627753), complete log `.raven/agentpolicy-fixture-retry.log`;
optimized exited 0 (one test, seed 88633378483462), complete log
`.raven/agentpolicy-fixture-optimized.log`. The command gate exited 1,
`.raven/agentpolicy-fixture-gate.log`; these checks do not close its listed
model, differential, allocation and fixture gaps or the independent review.

# Independent offline Codex worker fixture

`worker/integration/fixture_test.odin` now exercises the public worker with a
synthetic Codex app-server process in `worker/integration/fixture/codex.py`.
The fixture checks the app-server arguments, scoped home directories, model,
read-only sandbox, denied approvals, disabled web search and MCP configuration,
and the prompt, then returns `Hello` and synthetic token usage. The test checks
one attempt, successful settlement, grant spending, charging, publication and
valid usage. The fixture uses the macOS system Python launcher; it permits the
specific variables that launcher adds, so its environment assertion does not
independently prove the exact environment passed to the launcher. It does not
exercise a live provider or credentials.

With checkout-hashed scratch and memory tracking, the checked and optimized
integration runs each passed two tests, exit 0: complete logs
`.raven/agentpolicy-terra-codex-debug-retry.log` and
`.raven/agentpolicy-terra-codex-speed.log`. The first checked run exited 1
because the fixture rejected variables injected by the macOS Python launcher;
its complete log is `.raven/agentpolicy-terra-codex-debug.log`. The independent
`check.py` exited 1 after five partial replay controls passed; complete log
`.raven/agentpolicy-terra-codex-gate.log`. Lean/Odin differential, complete
allocation-failure coverage, negative process fixtures, full model/replay and
remaining negative controls are still open. Only command and independent
review gates can accept this stage, and acceptance remains false.

This is a package fixture, not CLI, GraphQL or restart coverage. RC3 handover
and usage replay and RC1, RC2 and RC4 recovery consumers remain pending. P6
historical `p6-plugin-host-catalog.md:325` close failure and its `:1221`
correction still require teardown and restart evidence. The exact replacement
IDs, source alternatives, consumers and unresolved fixture assignments remain
in `design-review.md`; none is inherited or accepted by this test. The full
`mise run test` was not rerun because its PDF check opens a listener, prohibited
by this turn's no-network constraint; the previous complete failure is recorded
in `implementation.md`.

## Codex result bound retry

The external worker fixture now exercises a Codex response exceeding the four-byte result bound. The actual Miko process returns `Hello`; the test checks one charged attempt, a spent grant, invalid output and no publication. The checked integration run passed three tests, exit 0, seed 89121763981675, complete log `.raven/agentpolicy-negative-fixture-retry.log`. The initial run used the wrong limit field order and failed admission, exit 1, `.raven/agentpolicy-negative-fixture.log`. The independent command gate remains false: exit 1, `.raven/agentpolicy-negative-fixture-gate.log`; it identifies the Lean/Odin differential, complete allocation-failure coverage, remaining worker fixtures, full model/replay and negative controls as incomplete. No independent review has accepted this increment.

Next: negative transport and post-dispatch cancellation/timeout fixtures, full allocation and differential checks, then complete model/replay and independent command and review gates. This package fixture does not establish CLI, GraphQL or restart coverage. RC3 handover and usage replay, RC1, RC2 and RC4 recovery remain pending. P6 historical `p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown and restart consumer evidence. Source mappings, alternatives, replacement IDs, consumers and unresolved fixtures remain in `design-review.md`; no exclusion is inherited. `mise run test` was not rerun because its PDF test opens a listener, contrary to the no-network instruction. Acceptance remains false.

## Codex closed progress sink retry

The public worker consumer now runs the synthetic Codex process with a progress callback that rejects an event. It asserts the latched Sink_Closed cause, spent grant, charged dispatch, empty output and no committed usage after the driver returns. The debug integration test with vet and bad-memory tracking passed all five tests (exit 0; complete log `.raven/agentpolicy-sink-fixture.log`, seed 89468349853849). This is package fixture evidence only.

The independent command gate exited 1 (complete log `.raven/agentpolicy-sink-gate.log`); acceptance remains false. Remaining work includes Lean/Odin differential, complete allocation-failure coverage, post-dispatch cancellation and timeout and other negative worker fixtures, complete model/replay and negative controls, and independent review. RC3 handover and usage replay and RC1, RC2 and RC4 recovery consumers remain pending. P6 historical `p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown and restart evidence; CLI, GraphQL and restart consumers remain pending. Source paths, alternatives, exact replacement IDs, consumers and unresolved fixture outcomes remain in `design-review.md`; no exclusion is inherited. `mise run test` was not rerun because its PDF listener conflicts with the no-network constraint. Only command and review gates can accept this stage.

## Concurrent stop precedence fixture (stage remains unaccepted)

The offline Codex worker fixture now sets cancellation and revocation in the
same progress callback, after dispatch. The public worker reports `Revoked`,
spends the grant, charges the attempt, and publishes neither output nor usage.
This checks sampled precedence in one synchronous callback; it does not prove
thread races or recovery. With checkout-hashed private scratch, `mise exec --
odin test odin/agentpolicy/worker/integration -vet -o:none` and `-o:speed`,
both with bad-memory tracking and one test thread, each passed eight tests
(exit 0). Complete logs: `.raven/agentpolicy-precedence-none.log` (seed
89926274953236) and `.raven/agentpolicy-precedence-speed.log` (seed
89955210934566).

`mise exec -- python -B odin/agentpolicy/check.py` exited 1; complete log
`.raven/agentpolicy-precedence-gate.log`. Its five replay controls passed,
but Lean/Odin differential testing, allocation-failure coverage, worker
fixtures, full model/replay and further negative controls remain incomplete.
Independent review has not accepted the stage. `mise run test` was not run:
its PDF check binds a socket, prohibited by this turn's no-network constraint;
the prior complete failure is recorded above.

This is package evidence only. RC3 handover and usage replay and RC1, RC2 and
RC4 consumer recovery remain pending, as do CLI, GraphQL and restart tests.
P6 historical `p6-plugin-host-catalog.md:325` and its later correction at
`:1221` still require teardown and restart evidence. Source mappings,
alternatives and the exact replacement IDs, consumers and unresolved fixtures
remain in `design-review.md`; no exclusion is inherited.
# Reentrant duplicate denial

The worker clock-reentry test checks that a nested duplicate leaves the grant
state and serial and the control ticket, started flag and cancellation flags
unchanged, and returns no receipt ticket, authority pointer, text or valid
output/usage. The outer revocation still stops before dispatch. This is a
package test, not a recovery or service test.

With checkout-hashed private scratch, vet and memory tracking, all 12 worker
tests passed in checked mode (exit 0, [log](../../.raven/agentpolicy-terra-reentry/none.log))
and optimized mode (exit 0, [log](../../.raven/agentpolicy-terra-reentry/speed.log)).
The independent gate exited 1 ([log](../../.raven/agentpolicy-terra-reentry/gate.log));
its replay controls passed, but differential testing, allocation and fixture
coverage, full model/replay and further controls remain incomplete. Independent
review has not accepted the stage.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer work. The P6 historical close failure at `p6-plugin-host-catalog.md:325`
and correction at `:1221` still require teardown and restart evidence. CLI,
GraphQL and restart tests remain pending. Source alternatives, replacement IDs,
consumers and unresolved fixtures are recorded in `design-review.md`. The full
suite was not rerun because its PDF test opens a listener, prohibited by the
task's no-network scope.


## Empty credits with a live window

An independent package test checks that an empty credits object cannot suppress
an active window's 7500 basis points remaining, and that an absent balance's
negative storage is neither validated as a measurement nor copied into output.
It also checks fresh Limit_Hit precedence over an expired window and that
Unauthorized publishes no measurements. This tests the reviewed assessment
contract, not provider acquisition or a consumer.

The checked and optimized package runs each passed 49 tests with memory
tracking (exit 0; complete logs `.raven/agentpolicy-terra-assessment/none.log`
and `.raven/agentpolicy-terra-assessment/speed.log`). The independent command
gate exited 1 (complete log `.raven/agentpolicy-terra-assessment/gate.log`):
its five partial replay controls passed, but the Lean/Odin differential,
complete allocation and worker fixture coverage, full model and replay, and
further negative controls remain open. Independent review is pending.

RC3 handover and usage replay, RC1/RC2/RC4 recovery, and CLI, GraphQL and
restart consumer tests remain pending. The P6 historical close failure at
`p6-plugin-host-catalog.md:325` and later correction at `:1221` still require
teardown and restart evidence. Source paths, alternatives, exact replacement
IDs, consumer fixtures and unresolved outcomes remain in `design-review.md`;
no exclusion is inherited. The full `mise run test` was not rerun because its
PDF check opens a listener, prohibited by the explicit no-network scope.
# Pre-existing cancellation before initial clock (Terra)

The public worker's injected-clock path is exercised with cancellation alone
already set. It must spend the grant, return a Cancelled terminal receipt, skip
the clock, and leave charge, publication and output empty. The nonexistent
fixture executable makes an unintended dispatch distinguishable from this
pre-dispatch result. This is a package test, not a process or recovery test.

From the repository root, `mise exec -- odin test odin/agentpolicy/worker
-vet -o:MODE -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1 -out:.raven/agentpolicy-terra-cancel/worker-MODE`
passed 17 tests in each mode. Checked mode exit 0, seed 97484947970696,
complete log `.raven/agentpolicy-terra-cancel/none.log`; optimized mode exit 0,
seed 97514324615044, complete log `.raven/agentpolicy-terra-cancel/speed.log`.
Scratch used the checkout-hashed root under `/private/tmp/noko-builds`.
`mise exec -- python3 -B odin/agentpolicy/check.py` exited 1; its replay
controls passed but the independent gate remains incomplete. Complete log:
`.raven/agentpolicy-terra-cancel/gate.log`. No proof or gate was changed.

RC3 handover and usage replay, RC1/RC2/RC4, CLI, GraphQL and restart consumer
coverage remain pending. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still require
teardown and restart evidence. Source mappings, alternatives and exact
replacement IDs and unresolved fixtures remain in `design-review.md`; no
exclusion is inherited. `mise run test` was not rerun because its PDF test
binds a listener, outside this turn's no-network scope. Only the independent
command and review gates can accept the stage.

# Worker limit substitution at reservation

The worker test independently substitutes each of deadline, result bytes,
stream bytes and event count with a valid narrower limit after grant issue.
Each substitution is stale, leaves the entire grant and control unchanged,
and performs no clock callback or publication. The original limit then
successfully consumes the grant on pre-existing cancellation. This is a
package boundary test, not process or recovery evidence.

With checkout-hashed scratch, vet and memory tracking, the worker suite passed
19 tests in checked mode (exit 0, `.raven/agentpolicy-terra-limit-binding/none.log`)
and optimized mode (exit 0, `.raven/agentpolicy-terra-limit-binding/speed.log`).
The independent command gate exited 1 (`.raven/agentpolicy-terra-limit-binding/gate.log`):
partial replay controls passed; Lean/Odin differential, complete allocation
and fixture coverage, full model/replay and further controls remain open.
Independent review remains pending. Only command and review gates can accept.

RC3 handover and usage replay, RC1, RC2 and RC4 recovery, and CLI, GraphQL
and restart tests remain pending consumer work. P6's historical close failure
at `p6-plugin-host-catalog.md:325` and correction at `:1221` still require
teardown and restart evidence. Source mappings, alternatives, exact replacement
IDs, consumers and unresolved fixtures remain in `design-review.md`. The full
`mise run test` was not run because its PDF check opens a listener, prohibited
by this turn's no-network instruction.


# Malformed usage receipt isolation (Terra)

The offline Codex malformed-usage fixture now additionally asserts the entire
returned usage value is zero, alongside rejection, spent grant, charged attempt,
no committed usage and no output. This tests the production worker receipt; it
does not establish recovery or service behavior. Checked and optimized integration
runs each passed 18 tests with allocation tracking: exit 0, complete logs
`.raven/agentpolicy-terra-usage/none.log` and `.raven/agentpolicy-terra-usage/speed.log`.
The independent `check.py` exited 1, complete log
`.raven/agentpolicy-terra-usage/gate.log`; replay controls passed, but the
Lean/Odin differential, complete allocation and fixture coverage, model/replay
and other controls remain incomplete. Independent review remains pending.

RC3 usage replay and handover, RC1, RC2 and RC4 recovery and CLI, GraphQL and
restart consumer tests remain open. The historical P6 close failure at
`p6-plugin-host-catalog.md:325` and later correction at `:1221` require teardown
and restart evidence. Source mappings, alternatives, replacement IDs and
unresolved consumer fixtures are retained in `design-review.md`. The full
`mise run test` was not run because the PDF check opens a listener, prohibited
by this turn's no-network instruction. Only command and review gates can accept.

## Malformed usage allocation sweep

See `implementation.md` for scope and pending gates. Checked integration: exit 0, `.raven/agentpolicy-invalid-usage-sweep.log` (19 tests, seed 102372623750321). Independent gate: exit 1, `.raven/agentpolicy-invalid-usage-sweep-gate.log`.
# Independent failed-terminal sweep verification

The existing Codex failed-terminal allocation sweep checks spent-grant reuse
with a fresh control at every allocation index, along with unresolved charged
state, withheld output and usage, and cleared borrowed authority pointers.
This checks the package fixture boundary; it does not independently count process
launches or establish recovery behavior. No production or test code changed.

The checked and optimized integration runs each passed 21 tests with vet and
memory tracking (exit 0, seeds 103839528531501 and 103906748410402; complete
logs `.raven/agentpolicy-terra-failed-terminal-review/none.log` and
`.raven/agentpolicy-terra-failed-terminal-review/speed.log`). The unchanged
command gate exited 1 (`.raven/agentpolicy-terra-failed-terminal-review/gate.log`):
its partial replay controls passed, but Lean/Odin differential testing, complete
allocation and fixture coverage, full model/replay and further negative controls
remain incomplete. Independent review has not accepted the stage.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart coverage. The P6 historical
close failure at `p6-plugin-host-catalog.md:325` and later correction at `:1221`
still require teardown and restart evidence. Source alternatives, replacement
IDs, consumers and unresolved fixtures are recorded in `design-review.md`.
The full `mise run test` was not run because its PDF test opens a listener,
prohibited by the no-network instruction.

# Independent current policy verification

The existing production policy suite passed 51 tests in each of checked and
optimized modes with vet and bad-memory tracking. Both exited 0; complete logs
are `.raven/agentpolicy-terra-current/none.log` and
`.raven/agentpolicy-terra-current/speed.log`. The independent `check.py` exited
1 (`.raven/agentpolicy-terra-current/gate.log`): its pristine, mutant and
restored replay controls passed, but it explicitly reports the Lean/Odin
differential, complete allocation and worker fixture coverage, full model and
replay, and remaining negative controls as unfinished. Independent review is
pending. No production behavior or gate changed in this verification.

These are package checks. RC3 handover and usage replay, RC1, RC2 and RC4
recovery, CLI, GraphQL and restart consumer tests remain pending. The historical
P6 close failure at `p6-plugin-host-catalog.md:325` and correction at `:1221`
still require teardown and restart evidence. Source paths, alternatives, exact
replacement IDs and unresolved consumers are retained in `design-review.md`.
The full `mise run test` was not rerun because its PDF check binds a listener,
outside the explicitly prohibited network scope. Only the command and review
gates can accept this stage.

## Settlement replay observation controls (Terra)

`tests/settlement_controls.py` independently constructs traces for invalid
usage and cleanup failure after dispatch and tests each of publication, usage,
unresolved status and grant spending. For all eight observations the pristine
trace passed, a mutated expected observation failed at the intended action and
field, and the pristine trace passed again. This mutates trace observations,
not production code; it is not a production-mutant control or acceptance gate.
The foreground command exited 0; complete log and individual traces and logs:
`.raven/agentpolicy-terra-settlement-controls/check.log`. The unchanged
`check.py` exited 1, `.raven/agentpolicy-terra-settlement-controls/gate.log`:
Lean/Odin differential, complete allocation and fixture coverage, full model
and replay, and remaining negative controls are incomplete. Independent review
remains pending. `mise run test` was not run: the PDF test binds a listener,
contrary to this turn's explicit no-network constraint.

These are package transition checks. RC3 handover and usage recovery, RC1,
RC2 and RC4 recovery, and CLI, GraphQL and restart consumer tests remain
pending. P6 historical close failure at `p6-plugin-host-catalog.md:325` and
correction at `:1221` still require teardown and restart evidence. Source paths,
alternatives, exact replacement IDs, consumers and unresolved fixtures remain
in `design-review.md`; no exclusion is inherited. Only the independent command
and review gates can accept the stage.

## Tool-use settlement observation controls (acceptance remains false)

The independent settlement replay controls now include `finish_tool`: pristine
and restored expectations pass, while changing each of `published`, `usage`,
`unresolved`, and `spent` fails at the corresponding production replay field.
These are mutated trace observations, not production-code mutants. The control
run exited 0 (`.raven/agentpolicy-terra-tool-controls/check.log`); the unchanged
command gate exited 1 (`.raven/agentpolicy-terra-tool-controls/gate.log`),
reporting incomplete Lean/Odin differential, allocation failures, worker
fixtures, full model/replay, and negative controls. Independent review remains
pending. Only the command and review gates can accept this stage.

The reviewed `design.md` terminal-evidence contract rejects tool use. Source
alternatives, replacement decisions and exact excluded IDs remain in
`design-review.md`, including `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)`; its provider fixture and consumer remain unresolved. No exclusion is
inherited. This package replay does not establish RC1–RC4 recovery, including
RC3 usage and handover, or CLI, GraphQL and restart behavior. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart evidence. The full `mise run test` was not run because its PDF test
opens a listener, outside the explicit no-network scope.

## Escaped duplicate allocation failures (Terra; acceptance remains false)

The production worker is exercised with the offline Codex duplicate-key fixture
under a successive allocation-failure sweep. Every injected failure leaves a
charged, spent grant unresolved and withholds output and committed usage; reuse
of that grant is rejected. The uninjected endpoint rejects the escaped duplicate
as Invalid_Result. Checked and optimized integration runs each passed 23 tests,
exit 0, with memory tracking: `.raven/agentpolicy-terra-duplicate-sweep/test-none.log`
and `.raven/agentpolicy-terra-duplicate-sweep/test-speed.log`. The unchanged
independent command gate exited 1 (`.raven/agentpolicy-terra-duplicate-sweep/gate.log`):
Lean/Odin differential, complete allocation and worker fixture coverage, full
model/replay and remaining negative controls are incomplete. Independent review
remains pending; only the command and review gates can accept the stage.

This is a package fixture, not RC1–RC4 recovery or CLI, GraphQL and restart
consumer evidence; RC3 usage and handover remain pending. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart tests. Source alternatives and replacement decisions are in
`design-review.md`, including excluded ID `vemna-feature:agent-gateway.md:15.
Tests (`Tests`)`: its provider fixture and end-to-end consumer remain unresolved.
No exclusion is inherited. The full `mise run test` was not run because its PDF
test binds a listener, outside the explicitly requested no-network scope.

## Independent absent-reset verification (Terra)

The reviewed assessment contract retains input window order and does not infer a reset from duration. The existing regression checks that a nonzero unused reset is cleared and does not expire the window, while an explicitly present expired reset is preserved and marked expired. Checked and optimized package runs each passed 54 tests with memory tracking (exit 0; complete logs `.raven/agentpolicy-terra-reset-review/none.log` and `.raven/agentpolicy-terra-reset-review/speed.log`). No production or test code changed in this verification.

The first gate attempt exited 1 before verification because the default checkout-hashed scratch root was not writable (`.raven/agentpolicy-terra-reset-review/gate.log`). With `ODIN_BUILD_ROOT` set to a permitted scratch root, the retry exited 1 (`.raven/agentpolicy-terra-reset-review/gate-retry.log`): replay observation controls passed, but the Lean/Odin differential, complete allocation and worker fixture coverage, full model/replay and further negative controls remain incomplete. The assessment/proof discrepancy recorded in `implementation.md` still needs design and proof review. Only the command and review gates can accept this stage.

The historical optional reset is documented in Noko's `design-docs/specs/design-muse-acp-and-unified-usage.md:141` and `impl-plans/active/muse-04-unified-usage.md:64` under the mapped durable evidence. The current contract chooses no inferred reset or implicit source fallback. Source alternatives and excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`, its provider fixture and end-to-end consumer remain recorded in `design-review.md` and unresolved. RC3 usage and handover, RC1, RC2 and RC4 recovery, and CLI, GraphQL and restart consumer tests remain pending. P6 historical `p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown and restart evidence. The full `mise run test` was not run because its PDF test binds a listener, outside the explicit no-network scope.

## Claude oversized result allocation sweep (Terra; stage remains open)

The production worker's offline Claude fixture is exercised through successive
allocation failures with a four-byte result cap on the five-byte response. Each
injected failure spends and charges the grant, leaves the outcome unresolved,
withholds result and committed usage, and rejects grant reuse. The uninjected
outcome is Invalid_Result with the same publication guarantees. Checked and
optimized integration runs passed 25 tests each (exit 0); complete logs are
`.raven/agentpolicy-terra-claude-limit-sweep/none.log` and `speed.log`. The
first checked run completed but its wrapper failed to record status; the rerun
is the recorded evidence. The unchanged command gate exited 1 in
`.raven/agentpolicy-terra-claude-limit-sweep/gate.log`: Lean/Odin differential,
complete allocation and worker fixtures, model/replay and negative controls
remain incomplete. Independent review is pending; only command and review
gates can accept this stage. The assessment/proof discrepancy remains open.

This package fixture does not establish RC1–RC4 recovery, including RC3 usage
and handover, or CLI, GraphQL and restart coverage. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart evidence. The historical Noko vendor inventory and typed-provider
plan, and Riela open-model routing design and AgentGateway adapter, are mapped
in `design-review.md`; the replacement is a closed Miko switch rejecting
unsupported routes. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` still requires its provider fixture and end-to-end consumer; no
exclusion is inherited. The full `mise run test` was not run because its PDF
test binds a listener, outside the explicitly prohibited network scope.

## Window-order regression (Terra; stage open)

The production assessment is tested for all six orders of one expired
exhausted window and two live windows. It preserves the observation order and
returns the minimum live capacity. Checked and optimized tests each passed 58
tests (exit 0): `.raven/agentpolicy-terra-window-order/none.log` and
`.raven/agentpolicy-terra-window-order/speed.log`. The unchanged independent
command gate exited 1 (`.raven/agentpolicy-terra-window-order/gate.log`): the
Lean/Odin differential, complete allocation and worker fixtures, full model
and replay, and further negative controls remain incomplete. Independent
review is pending; only the command and review gates can accept the stage.

This is package evidence. RC1–RC4 consumer recovery, including RC3 usage and
handover, and CLI, GraphQL and restart coverage remain pending. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart evidence. Source alternatives and replacement decisions remain in
`design-review.md`; excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` still requires its provider fixture and end-to-end consumer. No
exclusion is inherited. The full `mise run test` was not run because its PDF
check opens a listener, contrary to the no-network scope.

## Replay observation controls (Terra; stage open)

The independent replay control now tests event count, byte count, committed
usage and unresolved outcome with separate pristine, single-field mutant and
restored traces. Each pristine and restored trace exited 0; each mutant exited
1 with the expected step, field and values. The complete gate log, including
individual trace and log paths, is `.raven/agentpolicy-terra-observation-controls-final.log`
(exit 1). The gate correctly remains failing: Lean/Odin differential, complete
allocation-failure and worker fixture coverage, full model/replay and other
negative controls remain open. The initial wrapper did not record an exit due
to zsh's read-only `status`; it is not verification evidence. No proof or
production decision changed. Independent implementation review remains pending.

This is package replay evidence, not RC1–RC4 recovery, RC3 usage and handover,
or CLI, GraphQL and restart evidence. The P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart coverage. The mapped Noko vendor and typed-provider sources and
Riela routing and gateway alternatives are recorded in `design-review.md`;
the replacement uses the closed Miko switch and rejects unsupported transports.
Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still needs
its provider fixture and end-to-end consumer; no exclusion is inherited.
`mise run test` was not run because its PDF test opens a listener, contrary to
the explicit no-network constraint.

# Forged issue authority (Terra)

The external transition test changes the executable in a resolved route and
checks that public `grant_issue` rejects it without changing the grant. It also
checks zero serial, successful retry with the original route, and duplicate
issue preserving the issued grant. This is package-level authority coverage;
it does not count process launches. Checked and optimized transition suites
passed five tests each with memory tracking (exit 0); complete logs are
`.raven/agentpolicy-terra-forged-issue/none.log` and `speed.log`. The unchanged
independent gate exited 1 (`.raven/agentpolicy-terra-forged-issue/gate.log`):
replay controls passed, but Lean/Odin differential, complete allocation failure
and worker fixtures, full model/replay and further negative controls remain
open. Independent review is pending; the stage is unaccepted. The first shell
wrapper was rejected before execution and is not verification evidence.

RC3 usage and handover and RC1, RC2 and RC4 recovery remain pending consumer
checks, as do CLI, GraphQL and restart coverage. P6's historical close failure
at `p6-plugin-host-catalog.md:325` and correction at `:1221` still require
teardown and restart evidence. Source mappings, alternatives and replacement
choices are in `design-review.md`; excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` remains open for the worker provider fixture and end-to-end consumer.
No exclusion is inherited. `mise run test` was not run because its listener
conflicts with the explicit no-network scope.
# Sink rejection callback count (Terra)

The simultaneous sink rejection and revocation test now counts callback
invocations directly. After the first rejection it sends a later event and
requires exactly one callback, alongside the existing stopped-cause, event,
byte and settlement checks. This is worker package coverage, not a process
fixture or recovery test.

Checked and optimized worker suites each passed 25 tests, exit 0, in
`.raven/agentpolicy-terra-sink-count/none.log` and `speed.log`. The unchanged
independent gate exited 1 (`gate.log` in the same directory): replay controls
passed, while Lean/Odin differential, complete allocation failures and worker
fixtures, full model/replay and remaining negative controls are incomplete.
Independent review is pending; the stage is unaccepted. The initial scratch
wrapper was rejected before execution.

RC1–RC4 recovery, including RC3 usage and handover, and CLI, GraphQL and
restart consumer tests remain pending. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` require teardown and
restart evidence. Source paths, alternatives and replacement decisions remain
in `design-review.md`; excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` still needs its provider fixture and end-to-end consumer. No
exclusion is inherited. `mise run test` was not run because its PDF test opens
a listener, prohibited by the no-network scope.

# Reused stale control admission (Terra)

The worker regression presents a started control with a stale serial and an
invalid request. It expects Duplicate, unchanged grant and control, no clock
sample, charge, publication or driver attempt; a fresh control then cancels
and settles the original grant. This checks the package boundary, not process
launch counting or recovery. Checked and optimized worker suites each passed
27 tests with memory tracking (exit 0; complete logs
`.raven/agentpolicy-terra-reused-stale/none.log` and `speed.log`). The unchanged
independent gate exited 1 (`.raven/agentpolicy-terra-reused-stale/gate.log`):
replay controls passed, but the Lean/Odin differential, complete allocation
failures, worker fixtures, full model/replay and remaining negative controls
remain incomplete. Independent review is pending; the stage is unaccepted.

RC1–RC4 recovery, including RC3 usage and handover, and CLI, GraphQL and restart
consumer tests remain pending. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` require teardown and
restart evidence. Source mappings, alternatives and replacement decisions are
in `design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` still requires its provider fixture and end-to-end consumer; no
exclusion is inherited. The full `mise run test` was not run because its PDF
test opens a listener, prohibited by the no-network scope.

# Usage presence combinations (Terra)

The reviewed accounting invariant in `design.md` requires present usage
values to survive normalization and absent storage to be zeroed. The production
`normalize_usage` regression exercises all 256 presence masks, including a
present measured-zero output. This is a package test, not a worker fixture or
the Lean/Odin differential.

Checked and optimized package runs each passed 63 tests (exit 0); complete logs
are `.raven/agentpolicy-terra-usage-masks/none.log` and `speed.log`. The
unchanged independent gate exited 1 in `gate.log` in the same directory: replay
controls passed, but the differential, complete allocation failures, worker
fixtures, full model/replay and further negative controls remain incomplete.
Independent review is pending and the stage remains unaccepted.

RC1–RC4 recovery, including RC3 usage and handover, and CLI, GraphQL and
restart consumer tests remain pending. Historical P6 close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still require teardown
and restart evidence. Source paths, alternatives and replacement decisions are
recorded in `design-review.md`; excluded ID `vemna-feature:agent-gateway.md:15.
Tests (`Tests`)` remains open for its worker provider fixture and end-to-end
consumer. No exclusion is inherited. `mise run test` was not run because its
PDF test opens a listener, conflicting with the explicit no-network constraint.

# Claude allocation sweep spent-grant boundary (Terra)

The offline Claude text allocation sweep now checks that settlement clears both
borrowed owner pointers at every injected failure and on success. It retries the
spent grant with a fresh control and a counting progress sink, requiring Duplicate,
zero progress and no publication or usage. This is a package fixture test; it
does not independently count child launches or establish recovery.

Checked and optimized integration runs each passed 28 tests with vet and memory
tracking, exit 0 (seeds 122171295625113 and 122270365118596; complete logs
`.raven/agentpolicy-terra-claude-boundary/none.log` and `speed.log`). The
unchanged command gate exited 1 (`.raven/agentpolicy-terra-claude-boundary/gate.log`):
replay controls passed, but Lean/Odin differential, complete allocation-failure
and worker fixture coverage, full model/replay and remaining negative controls
remain incomplete. Independent review remains pending; the stage is unaccepted.
The first scratch wrapper was rejected before executing any verification.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery, plus CLI, GraphQL
and restart coverage, remain pending consumer tests. P6's historical close failure
at `p6-plugin-host-catalog.md:325` and later correction at `:1221` still require
teardown and restart evidence. Source mappings, alternatives and replacement
decisions are in `design-review.md`; excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still requires its provider
fixture and end-to-end consumer. No exclusion is inherited. `mise run test` was
not run because its PDF test opens a listener, prohibited by the no-network scope.

# Exhaustive model-name bytes (Terra)

The reviewed `design.md` grammar permits ASCII alphanumeric bytes initially,
and additionally `. _ : -` afterward, with a maximum of 128 bytes. The
production validator now has a test covering every byte at both positions and
the 128/129-byte boundary. Checked and optimized package runs each passed 65
tests with memory tracking, exit 0: `.raven/agentpolicy-terra-model-bytes/none-retry.log`
and `speed-retry.log`. The first wrapper could not create its scratch directory;
its logs are not verification evidence. The unchanged independent gate exited 1
(`.raven/agentpolicy-terra-model-bytes/gate-retry.log`): replay observation
controls passed, but Lean/Odin differential, complete allocation and worker
fixture coverage, full model/replay and negative controls remain incomplete.
Independent review is pending and the stage is unaccepted.

The source mappings and alternatives are in `design-review.md`: Noko's
`impl-plans/active/p6-acp-agents-typed-providers.md` and Riela's
`design-docs/specs/design-open-model-provider-routing.md` and
`impl-plans/completed/open-model-provider-routing.md` are historical evidence;
the reviewed replacement uses explicit routes and rejects unsupported transports.
Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still needs
its worker provider fixture and end-to-end consumer. RC1–RC4 recovery, including
RC3 usage and handover, and CLI, GraphQL and restart coverage remain pending.
P6's historical `p6-plugin-host-catalog.md:325` close failure and correction at
`:1221` still require teardown and restart tests. The full `mise run test` was
not run because its PDF test opens a listener, outside the no-network scope.

# Pre-existing revocation alone (Terra)

The worker test now exercises revocation both alone and together with cancellation.
For each, the injected clock receives no call, the grant is spent, the receipt
is Done with Revoked, owner references are cleared, and no output is published
or charged. The seam does not instrument the production monotonic clock.
Checked and optimized worker runs each passed 27 tests, exit 0. The unchanged
independent gate exited 1 after its replay controls passed; differential,
complete allocation and fixture coverage, full model/replay and further negative
controls remain open. Complete foreground output and exit statuses are in
`.raven/agentpolicy-terra-revocation-alone-retry.log`. The initial test syntax
failed to compile, exit 1, in `.raven/agentpolicy-terra-revocation-alone.log`.

This is package evidence only. RC1–RC4 recovery, including RC3 handover and usage,
and CLI, GraphQL and restart consumer tests remain pending. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` require teardown and
restart evidence. The reviewed source mappings and alternatives are in
`design-review.md`; excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` still requires its provider fixture and end-to-end consumer. No
exclusion is inherited. Independent review is pending and the stage remains
unaccepted. `mise run test` was not run because its PDF test binds a listener,
outside the explicit no-network scope.

# Permission after a full progress budget (Terra)

The lifecycle model has a named run that fills the byte budget, receives a
permission event, attempts another event, and finishes. It requires exactly
one event, a stopped and spent grant, an unresolved outcome, and no publication
or committed usage. A directed ITF trace of that sequence passed against the
production lifecycle replay. The model does not represent stop reasons, so it
does not establish permission-denial precedence; the worker package regression
in `worker/execute_test.odin` covers that decision.

Quint type checking and all 19 named runs passed (exit 0). The seeded Raven
run checked and replayed 1,000 traces (seed 12345, exit 0). The directed
replay passed (exit 0). Complete logs and the directed trace are under
`.raven/agentpolicy-terra-permission-model/` (`check.log`, `runs.log`,
`replay-final.log`, `directed.log`, and `permission-after-full-budget.itf.json`).
The first two seeded attempts exited 1 because the runner was unspecified and
then set to a binary rather than a package directory; their logs are retained.
The unchanged independent gate exited 1 (`gate.log`): its replay controls
passed, but differential testing, complete allocation and fixture coverage,
full model/replay, and further negative controls remain incomplete. The stage
is unaccepted and independent review is pending.

This is package-level evidence only. RC1–RC4 recovery, including RC3 handover
and usage, and CLI, GraphQL and restart tests remain pending. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still need teardown and
restart evidence. Historical Noko vendor and typed-provider sources and Riela
open-model routing alternatives are mapped in `design-review.md`; the chosen
replacement is a closed Miko route switch. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still requires its worker
provider fixture and end-to-end consumer. No exclusion is inherited. The full
`mise run test` was not run because its PDF test binds a listener, outside the
explicit no-network scope.

# Failed resize allocation probe (Terra)

The worker allocation probe test now injects an out-of-memory error on resize
of a live allocation, verifies the failure remains latched, and frees the
original allocation. This exercises the production probe, not the complete
worker publication path or every allocation failure.

Checked and optimized worker suites each passed 30 tests with memory tracking
(exit 0; `.raven/agentpolicy-terra-resize-probe/none.log` and `speed.log`).
The independent gate exited 1 (`.raven/agentpolicy-terra-resize-probe/gate.log`):
replay controls passed but the Lean/Odin differential, complete allocation
and worker fixtures, full model/replay and further negative controls remain
incomplete. Independent review is pending and the stage is unaccepted.

RC1–RC4 recovery, including RC3 usage and handover, and CLI, GraphQL and
restart consumer checks remain pending. The historical P6 close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still require
teardown and restart evidence. Source mappings, alternatives and replacement
decisions are in `design-review.md`; excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still needs its provider
fixture and end-to-end consumer. No exclusion is inherited. `mise run test`
was not run because its PDF test opens a listener, outside the no-network scope.


# Codex positive structured result (Terra)

The offline Codex fixture now returns a valid `{"approved":true}` for a
separate workspace. The external worker integration test verifies the actual
Miko turn publishes a present true value after End_Turn, spends the grant,
charges once, and retains valid usage. It complements the existing false and
malformed-result cases; it does not establish independent launch counting or
complete provider coverage. The reviewed invariant is publication only after
terminal evidence and settlement. No production behavior was changed.

Debug and optimized integration suites each passed 30 tests, exit 0; complete
foreground logs are `.raven/agentpolicy-terra-approved-true/none.log` and
`speed.log`. The first scratch setup failed with permission denied before any
verification; the successful runs used a checkout-hashed directory under
`/private/tmp/noko-builds`. The unchanged independent gate exited 1, complete
log `.raven/agentpolicy-terra-approved-true/gate.log`: replay controls passed,
but Lean/Odin differential, complete allocation-failure coverage, worker
fixtures, full model/replay and remaining negative controls remain incomplete.
Independent review is pending and acceptance remains false. `mise run test`
was not run because its PDF test binds a listener, outside the explicit
no-network scope.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart coverage. Historical P6 close
failure `p6-plugin-host-catalog.md:325` and correction `:1221` require teardown
and restart evidence. Noko `impl-plans/active/p6-acp-agents-typed-providers.md`
and Riela `design-docs/specs/design-open-model-provider-routing.md` and
`impl-plans/completed/open-model-provider-routing.md` are mapped in the reviewed
design; the replacement uses explicit Miko routes and rejects unsupported
transports. Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`
has this Codex worker fixture as partial evidence; its full provider fixture
and end-to-end consumer outcome remain unresolved. No exclusion is inherited.
# Approved true spent-grant reuse (Terra)

The offline Codex `approved: true` integration fixture now also checks that a
successful receipt releases both borrowed owners and commits usage, and that
reusing the spent grant with a fresh control produces Duplicate, no progress,
charge, boolean, publication or usage. This is a package fixture check, not an
independent process launch count or recovery test.

Checked and optimized integration suites passed 30 tests each with vet and
memory tracking, exit 0 (seeds 127093342407851 and 127183232122908). Complete
logs: `.raven/agentpolicy-terra-true-reuse/none.log` and `speed.log`. The
unchanged independent gate exited 1 (`.raven/agentpolicy-terra-true-reuse/gate.log`):
replay controls passed, but Lean/Odin differential, complete allocation and
fixture coverage, full model/replay and further negative controls remain open.
Independent implementation review is pending; stage acceptance remains false.

RC3 usage and handover and RC1, RC2 and RC4 recovery, CLI, GraphQL and restart
coverage remain pending consumer tests. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still require teardown
and restart evidence. Source mappings, alternatives and replacement choices
remain in `design-review.md`; excluded ID `vemna-feature:agent-gateway.md:15.
Tests (`Tests`)` still requires its provider fixture and end-to-end consumer.
No exclusion is inherited. `mise run test` was not run because its PDF test
opens a listener, prohibited by the no-network scope.

# Approved boolean allocation failures (Terra)

The worker result test now counts and individually fails every allocation for
both valid `approved` boolean values. Each injected failure must report out of
memory without publishing a decision. This exercises the parser boundary, not
the complete worker publication path. Checked and optimized worker suites each
passed 33 tests with memory tracking, exit 0; complete logs are
`.raven/agentpolicy-terra-true-alloc/none-retry.log` and `speed-retry.log`.
The initial runs failed to compile (exit 1; `none.log` and `speed.log`).
The unchanged independent gate exited 1 after its replay controls passed
(`.raven/agentpolicy-terra-true-alloc/gate.log`); differential, full allocation
and fixture coverage, model/replay and further negative controls remain open.
Independent review is pending and the stage remains unaccepted.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery, plus CLI, GraphQL
and restart consumer tests, remain pending. P6 historical
`p6-plugin-host-catalog.md:325` and its correction at `:1221` require teardown
and restart evidence. The reviewed source mapping and alternatives are in
`design-review.md`; the explicit Miko route replaces implicit provider routing.
Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still requires
complete provider fixtures and an end-to-end consumer outcome; no exclusion is
inherited. `mise run test` was not run because its PDF test binds a listener,
outside the no-network scope.

# Result preflight allocation boundary

`worker/result_test.odin` checks rejection of invalid or oversized Approved
output before any parser allocation, using a failing allocator. Checked and
optimized worker suites each passed 32 tests (exit 0), with logs in
`.raven/agentpolicy-terra-preflight/{none,speed}.log`. The unchanged independent
gate exited 1 (`.raven/agentpolicy-terra-preflight/gate.log`); acceptance and
the broader obligations in `implementation.md` remain open.


# Independent authority substitution matrix (Terra)

The external consumer test `transitiontest/transition_test.odin` now checks
39 independently valid routes. The new cases vary each policy, launcher and
workspace operation mask, output mask, and each of their four limit ceilings.
The issued grant must reject each substitute unchanged through both public
reservation paths, then accept its original route. Debug and optimized runs
each passed six tests (exit 0); complete logs are
`.raven/agentpolicy-terra-authority-matrix/none.log` and `speed.log`. This is
a package transition test; it does not count driver launches.

The unchanged command gate exited 1 after replay controls passed; its complete
log is `.raven/agentpolicy-terra-authority-matrix/gate.log`. Lean/Odin
differential, complete allocation-failure and worker fixture coverage, full
model/replay, and remaining negative controls are open. Independent review is
pending and stage acceptance remains false. `mise run test` was not run because
its PDF test binds a listener, outside the user's no-network scope.

RC1–RC4 recovery, including RC3 usage and handover, and CLI, GraphQL and
restart tests remain pending consumer checks. P6 historical
`p6-plugin-host-catalog.md:325` and its correction at `:1221` still require
teardown and restart evidence. The reviewed source mapping includes Noko
`crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and Riela
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift`; the selected replacement
is the closed Miko route switch, with unsupported transports rejected. The
excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)` remains open
for the worker provider fixture and end-to-end consumer; no exclusion is
inherited. Further source paths and alternatives are in `design-review.md`.
# Independent worker verification retry

The current worker suite passed 36 tests in each mode with vet and memory
tracking: checked exit 0, seed 134546954306251, and optimized exit 0, seed
134596082992419. Complete command output is in
`.raven/agentpolicy-terra-independent-current/{none,speed}.log`. This includes
the 65,537-byte prompt rejection regression; it is package evidence, not a
count of fixture process launches.

The unchanged independent gate exited 1, with its partial replay controls
passing; complete output is `.raven/agentpolicy-terra-independent-current/gate.log`.
Lean/Odin differential cases, complete allocation-failure and worker fixture
coverage, full model/replay and remaining negative controls remain open, as
does independent implementation review. The stage is unaccepted. RC3's
handover and provider launch counts, RC1, RC2 and RC4 recovery, and CLI,
GraphQL and restart tests remain consumer obligations. P6's historical close
failure at `p6-plugin-host-catalog.md:325` and correction at `:1221` still
require teardown and restart evidence. Source mappings, alternatives and the
unresolved excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`,
its provider fixture and end-to-end consumer remain in `design-review.md`.
The full `mise run test` was not run because its PDF test opens a listener,
outside the specified no-network scope. The first shell wrapper was rejected
before execution; it is not verification evidence.

# Borrowed prompt poisoning (Terra)

The Claude worker fixture overwrites the original mutable prompt after return,
then checks that the published output survives; it also checks idempotent
release. This is a package fixture, not CLI, GraphQL or restart evidence.
Checked and optimized runs each passed 33 tests with allocation tracking,
exit 0 (`.raven/agentpolicy-terra-poison-none.log`, seed 135093858614102;
`.raven/agentpolicy-terra-poison-speed.log`, seed 135158912387283). The
independent gate exited 1 (`.raven/agentpolicy-terra-poison-gate.log`), leaving
the differential, full allocation and fixtures, model/replay and negative
controls open. RC1–RC4 and P6 teardown and restart coverage remain pending;
source mappings and the unresolved provider replacement are in the stage
report. `mise run test` was not run because its PDF listener conflicts with
the no-network scope. The stage is unaccepted and independent review pending.


# Valid escaped decision allocation failures (Terra)

The worker result test first parses a valid escaped `approved` key and then
injects failure at every allocation observed in that parse. Each failure must
report out of memory without publishing a partial decision. This is a parser
package test, not a complete worker allocation sweep.

Checked and optimized worker tests each passed 38 tests with memory tracking
(exit 0; `.raven/agentpolicy-terra-escaped-valid-oom/none.log` and `speed.log`).
The unchanged independent gate's replay controls passed, but it exited 1
(`.raven/agentpolicy-terra-escaped-valid-oom/gate.log`): Lean/Odin differential,
complete allocation and worker fixtures, full model/replay and further negative
controls remain incomplete. Independent review remains pending and the stage
is unaccepted. The first scratch wrapper was rejected before execution.

RC1–RC4 recovery, including RC3 usage and handover, and CLI, GraphQL and
restart consumer tests remain pending. P6 historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` require teardown and
restart evidence. Source mappings, alternatives and replacement decisions are
in `design-review.md`; excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` still requires its provider fixture and end-to-end consumer. No
exclusion is inherited. `mise run test` was not run because its listener tests
conflict with the explicit no-network scope.
# Independent gate rerun

The current independent command gate was rerun in the foreground and exited 1
(`.raven/agentpolicy-terra-independent-rerun.log`). Its partial replay controls
passed; they mutate trace expectations and do not establish production-mutant
coverage. The gate still reports missing Lean/Odin differential cases, complete
allocation-failure and worker fixtures, full model/replay, and negative controls.
The stage remains unaccepted and independent review remains pending.

This rerun is package evidence only. RC3 usage and handover, RC1, RC2 and RC4
recovery, and CLI, GraphQL and restart consumer checks remain open. The P6 close
failure at `p6-plugin-host-catalog.md:325` and correction at `:1221` require
teardown and restart evidence. The source mappings, alternatives and unresolved
excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`, including its
provider fixture and end-to-end consumer, remain in `design-review.md`. No
exclusion is inherited. The full `mise run test` was not run because its PDF
test opens a listener, outside the requested no-network scope.

# Reviewed progress event kinds (Terra)

The worker package test sends each of the five forwarded Miko kinds through
the actual progress callback and checks kind, ticket, ordinal, byte accounting
and running state. It then sends PermissionDenied and checks that it is not
forwarded, latches the stop, spends the grant and prevents publication.
This is a package test, not a process fixture or recovery test.

`mise exec -- odin test odin/agentpolicy/worker -vet -o:{none,speed}
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` passed
40 tests in each mode, exit 0. Complete logs and seeds are in
`.raven/agentpolicy-terra-event-kinds/retry-none.log` and `retry-speed.log`.
The initial checked run passed, but its wrapper failed to record the status;
it is not used as verification evidence. `mise exec -- python -B
odin/agentpolicy/check.py` exited 1 (`.raven/agentpolicy-terra-event-kinds/gate.log`):
replay controls passed, while the Lean/Odin differential, complete allocation
and worker fixtures, full model/replay and further negative controls remain
open. Independent review is pending; the stage is unaccepted.

RC3 handover and usage recovery and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart coverage. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` require teardown and
restart evidence. Source mappings, alternatives and replacement decisions are
in `design-review.md`; excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` remains open for its provider fixture and end-to-end consumer. No
exclusion is inherited. `mise run test` was not run because its PDF listener
conflicts with the no-network constraint.


# Independent embedded-invalid verification (Terra; acceptance false)

Re-ran the worker package in checked and optimized modes with vet and memory
tracking. Each passed 43 tests, exit 0. The unchanged independent check passed
its existing Lean/Odin assessment and settlement comparisons and partial replay
controls, then exited 1 for the explicitly incomplete policy differentials,
allocation-failure coverage, worker fixtures, full model/replay and negative
controls. Complete foreground commands, output and exit statuses are in
`.raven/agentpolicy-terra-independent-embedded.log`; detailed controls are in
`.raven/agentpolicy-check/control.qeyp_rxs/`. These checks do not complete the
contract or substitute for independent review. Only the command and review gates
can accept the stage.

This is package coverage. RC3 assembled handover and usage recovery, RC1, RC2
and RC4 recovery, and CLI, GraphQL and restart consumer tests remain open.
The historical close failure at `impl-plans/active/p6-plugin-host-catalog.md:325`
remained unclassified; the later gate reconciliation at `:1221` did not resolve
underlying parity gaps. The reviewed source mapping and alternatives are in
`design-review.md`: Noko's Rust vendor catalog and Riela's AgentGateway adapter
support explicit Miko routing and rejection of unsupported transports. Excluded
ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)` remains assigned to the
provider consumer; its complete provider fixture and end-to-end outcome are
unresolved. No exclusion is inherited. The full `mise run test` was not run
because its PDF listener conflicts with the explicit no-network scope.
# Clock differential sampled timestamp (Terra)

The clock differential now compares the successful sample timestamp returned by
the reviewed Lean function with the production deadline's stored `last_ms`, in
addition to validity and remaining time. Checked and optimized runs each matched
1,372 individual cases, exit 0: `.raven/agentpolicy-terra-clock-sampled-final.log`.
Invalid samples have no timestamp in the Lean result and are not compared for
stored state; sequential sticky behavior remains outside this differential.
The existing native `deadline_monotonic_sequences` and
`deadline_small_domain_exhaustive` tests exercise sticky expiry and regression.

The unchanged independent gate exited 1 after its existing comparisons and
replay controls passed: `.raven/agentpolicy-terra-clock-sampled-gate-retry.log`.
Remaining policy differentials, complete allocation and worker fixtures, full
model/replay and negative controls are open; independent review is pending.
The first gate attempt failed to create scratch in the default build root
(`.raven/agentpolicy-terra-clock-sampled-gate.log`, exit 1); the retry used
the checkout-hashed root under `/private/tmp/noko-agentpolicy-builds`.
Stage acceptance remains false.

RC3 and RC5 recovery, RC1, RC2 and RC4, and CLI, GraphQL and restart consumer
tests remain pending. P6 `p6-plugin-host-catalog.md:325`, corrected at `:1221`,
still needs teardown and restart evidence. Source mappings, alternatives and
excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`, its provider
fixture and consumer remain in `design-review.md`; no exclusion is inherited.
The full `mise run test` was not run because its PDF listener conflicts with
the explicit no-network restriction.

# Three consecutive clock samples (Terra)

The clock sequence differential composes the reviewed Lean `sampleClockU64`
decision three times and compares actual production deadline decisions in checked
and optimized builds. All 16,807 sequences matched, including a second-sample
failure followed by a timestamp that would otherwise be valid. Complete output
and exit 0: `.raven/agentpolicy-terra-three-clock.log`. This is finite package
evidence; it does not establish the remaining policy differentials.

The unchanged independent check passed its existing replay controls but exited 1:
`.raven/agentpolicy-terra-three-clock-gate.log`. Allocation-failure and worker
fixtures, further policy differentials, model/replay and negative controls remain
incomplete. Independent review and stage acceptance remain open.


Event-count boundary differential: `tests/event_bounds/compare.py` compares
49 `checkedAddU32` one-event decisions with production `lifecycle_observe`
using available byte capacity. Checked and optimized runs passed, exit 0;
complete foreground log `.raven/agentpolicy-event-bounds.log`. This does not
cover combined stop precedence or the full lifecycle.
# Stopping and physical return (Terra)

The lifecycle test checks all seven first stop causes, all competing second
causes, a rejected finish before return, and settlement after return without
publication. Checked and optimized allocator-tracked package runs each passed
67 tests, exit 0 (`.raven/agentpolicy-terra-stopping-return/none.log` and
`speed.log`). The unchanged independent gate exited 1 (`gate.log` in the same
directory), so the stage remains unaccepted. The source mappings, exact
excluded ID, pending fixture and RC/P6 consumer obligations are recorded in
`implementation.md`; this package test does not establish CLI, GraphQL or
restart coverage. The full suite was not run because its PDF listener conflicts
with the explicit no-network constraint.

# Completed command gate (Terra)

The full `odin/agentpolicy/check.py` gate exited 0 in the foreground
(`.raven/agentpolicy-terra-session/gate3.log`, `GATE-EXIT 0`; per-stage logs
`.raven/agentpolicy-check/control.suf1o3oj/`). It covers, in both Odin modes
where applicable: Lean proof audit (1743 declarations, 737 theorems);
differentials matching 1080 assessments + 160 settlements, 1372 clock
decisions, 16807 clock sequences, 343 stream bounds and 49 event bounds;
dependency boundaries for the three packages; native suites (67 package,
45 worker, 33 integration, 7 transition tests) with vet and bad-memory
tracking; Quint check, 19 directed runs and seeded 1000-trace production
replay (seed 12345, leaks=0); eleven trace pristine/mutant/restored controls;
and two scratch-copy production mutants (`charged`, `published`) failing at
their predicted fields and passing when restored. The gate rebuilds the
Claude fixture from `vendor/miko/claude/tests/fixture/main.odin`. This is
package evidence only: RC1-RC7 host/consumer tests, CLI, GraphQL and restart
coverage, and P6 teardown evidence remain pending, and independent review
has not accepted the stage. `mise run test` was not run (PDF listener,
no-network scope).

# Independent test re-run (Terra test stage)

Re-ran the complete `odin/agentpolicy/check.py` gate in the foreground from
the Noko root with checkout-hashed scratch (`ODIN_BUILD_ROOT` pointed at
`.raven/build-root-check` because the sandbox denies the default external
build root; the first attempt failed at `mktemp` before any test ran and is
not evidence). Final exit 0, `GATE-EXIT 0`, complete log
`.raven/agentpolicy-terra-test-session/gate.log`, per-stage logs under
`.raven/agentpolicy-check/control.xbwiq6sc/`. The run covers the Lean proof
audit, all five differentials (1080+160, 1372, 16807, 343, 49), dependency
boundaries, native suites in both modes (67+45+33+7), Quint directed (19)
plus seeded 1000-trace production replay, 11 trace pristine/mutant/restored
controls, and 2 scratch-copy production mutants failing at their predicted
fields and passing when restored; it also rebuilds the Claude fixture from
vendor source. No production or test files were changed in this test stage.
This confirms the implement stage's gate3 result independently. Stage
acceptance remains false pending independent review: RC1-RC7 host/consumer
tests (including RC3 handover/usage recovery), CLI, GraphQL and restart
coverage, and P6 teardown evidence (`p6-plugin-host-catalog.md:325`, corrected
`:1221`) remain pending outside this package. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` (replacements gate
`provider`) has package fixture evidence only; its end-to-end provider
consumer outcome remains unresolved and no exclusion is inherited.
`mise run test` was not run (PDF listener, no-network scope).

