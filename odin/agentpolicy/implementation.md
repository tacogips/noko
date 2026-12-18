## Independent test stage re-run (acceptance remains false)

Terra independently audited the F1–F5 fixes against production and test
code (`check.py` exact `--require`/`--forbid` closures and paired
pristine/mutant/restored production mutants, full-schema `model.qnt`/
`replay/main.odin` with no legacy fallbacks, launch-marker denial and
scenario fixtures, `Missing_Authority` for `Grant_State.Invalid` with
integer `now_ms`, exhaustive 14-vendor admission and 6-provider
assessment coverage) and re-ran the full gate in the foreground:
`ODIN_BUILD_ROOT=$PWD/.raven/build-root python3 -B odin/agentpolicy/check.py`
exited 0 with `PASS: agentpolicy command gate` and zero `FAIL:` lines
(complete log `.raven/agentpolicy-test-stage-check.log`; per-stage logs
under `.raven/agentpolicy-check/control.96o4_ria/`). All stages passed:
five Lean/Odin differentials, proof audit, dependency closures, native
suites in both modes (package 71, worker 50, integration 49,
transitiontest 7), Quint check/28 directed/1000 seeded replay, 18 trace
controls, 6 checked-in regression traces, 3 malformed-trace controls,
settlement controls, and 3 scratch production mutants with verified
restore. No production or test code changed this turn; no new gap was
found by the audit. `mise run test` was not run (listener tests conflict
with the no-network scope).

Source mappings, alternatives and the 14-vendor inventory remain in
`design-review.md` (Noko Rust under
`.raven/durable/evidence.6pu_ekhj/noko/`, Riela under
`.raven/durable/evidence.6pu_ekhj/riela/`). No historical exclusion is
inherited: the 24 IDs in `design.md` (including
`vemna-feature:agent-gateway.md:15. Tests (\`Tests\`)`) remain unresolved
pending their owning consumer gates. Package evidence contributes to
RC3/RC5 only; RC1, RC2, RC4, RC6, RC7 consumer tests, CLI/GraphQL/restart
coverage and the P6 durable gates (`p6-plugin-host-catalog.md:325`,
correction `:1221`) remain pending downstream. Only the command and
review gates can accept the stage; independent re-review is pending.

## Independent test stage: blocked-write race and malformed-trace controls (acceptance remains false)

Terra independently re-ran the F1–F5 command gate in the foreground. The
first run exited 1 (`.raven/agentpolicy-test-check.log`): every stage
passed except integration `-o:speed`, where
`codex_blocked_write_withdrawal_never_publishes` failed with
`launch_count(s.cwd) - before` expected 1, got 0
(`.raven/agentpolicy-check/control.zk3z0jt6/integration-speed.log`).
Root cause was test synchronization, not production behavior: the
withdraw thread fired after a fixed 300 ms sleep, so on a loaded machine
the withdrawal could land before the fixture process was created. The
fixture now appends a `blocked-ready` marker immediately before its
pre-`turn/start` stall, and the withdraw thread polls for that marker
(bounded) before revoking/cancelling. `launch_count` was generalized to
`marker_count` in `fixture_test.odin`; no production code changed.

The single test then passed 6/6 runs (3× `-o:none`, 3× `-o:speed`, logs
under `.raven/agentpolicy-test-probes/blocked-*.log`). `check.py` also
gained malformed-trace controls: traces with `verdict` removed, an extra
field, or an unknown operation must exit 1 with `kind DECODE` and the
specific `Missing_Field`/`Unexpected_Field`/`unknown operation` detail,
so a partial-schema fallback cannot silently return. The full gate then
exited 0 (`PASS: agentpolicy command gate`, `.raven/agentpolicy-test-check2.log`,
per-stage logs under `.raven/agentpolicy-check/control.ehibyl9c/`):
differentials, Lean proof audit, dependency closures, native suites
(package 71, worker 50, integration 49, transitiontest 7, both modes),
Quint check/directed/1000-trace seeded replay, trace and production
mutants, checked-in regressions, settlement controls, and the three new
malformed controls. The first attempt with the default build root failed
before any test ran (sandbox `PermissionError` on the scratch directory);
the passing runs used `ODIN_BUILD_ROOT=$PWD/.raven/odin-builds`.

Source mappings, alternatives and the 14-vendor inventory remain in
`design-review.md` (Noko Rust under
`.raven/durable/evidence.6pu_ekhj/noko/`, Riela under
`.raven/durable/evidence.6pu_ekhj/riela/`). No historical exclusion is
inherited: the 24 IDs in `design.md` (including
`vemna-feature:agent-gateway.md:15. Tests (\`Tests\`)`) remain unresolved
pending their owning consumer gates. Package evidence contributes to
RC3/RC5 only; RC1, RC2, RC4, RC6, RC7 consumer tests, CLI/GraphQL/restart
coverage and the P6 durable gates (`p6-plugin-host-catalog.md:325`,
correction `:1221`) remain pending downstream. `mise run test` was not
run: its listener tests conflict with this stage's no-network scope.
Only the command and review gates can accept the stage; independent
re-review is pending.

## Review findings F1–F5 remediation (acceptance remains false)

This increment addresses all five findings in `review.md` for independent
re-review. Only the command and review gates can accept the stage; the
coordinator owns integrated full-suite verification. Complete gate output
and exit status: `.raven/agentpolicy-f1f5-check.log` (per-stage logs under
`.raven/agentpolicy-check/control.*/`, exit recorded in the log tail).

* F1 (`check.py`): dependency checks now pass explicit `--require` for the
  exact expected closure of each entry (`odin/agentpolicy` →
  `{odin/agentpolicy, vendor/miko/agent}`; `replay` adds itself and
  `vendor/raven/quint-odin`; `worker` adds `vendor/miko/{claude,codex,process,wire}`),
  `--forbid` for `odin/cmd`, `odin/flowrun`, `odin/adapter`,
  `vendor/odin-http-client` and `vendor/odin-graphql`, and assert the exact
  stdout closure set. Production mutants now pair each mutant with its own
  trace (pristine scratch build → mutant fails at the exact
  step/action/field/expected/actual → restore build exit verified → restored
  passes the same trace), including a new `prod-oom` verdict mutant. All
  checked-in `replay/tests/*.itf.json` traces and
  `tests/settlement_controls.py` are executed by the gate.
* F2 (model/replay): `model.qnt` and `replay/main.odin` now start
  Fresh/Idle, model `begin` (`controlled_begin`), two owners (1/2) and two
  serials (42/43), tiny caps (`max_events=2`, `max_bytes=3`, byte deltas
  0/1/2, reachable event-count overflow), and compare `accepted`,
  `grant_state`, `phase`, `cause`, `verdict`, `charged`, `published`,
  `usage`, `unresolved`, `cleanup_failed`, `events`, `bytes` on every step.
  Settlement rows `result_out_of_memory`, primary error and
  `Contract_Violation` (attempts 0/2) are modeled and distinguished.
  Independent history witnesses (`dispatches<=1`, `finishes<=1`,
  `stutter_ok` terminal immutability) are in `safe` and compared by replay.
  `LEGACY_FIELDS`/`EVENT_FIELDS` fallbacks are removed; 28 directed runs
  pass and 1000 seeded traces replay against production transitions.
* F3 (fixtures): the Codex fixture and a new Claude wrapper fixture
  (`worker/integration/fixture/wrapper`, strips `--model` outside the
  `model` scenario and execs the pinned vendor fixture) append independent
  launch markers; denied calls assert zero launches and admitted turns
  exactly one. Codex scenarios added: prompt escaping, fragmented lines,
  interleaved thinking/text/snapshot with callback-order assertions,
  foreign IDs, early usage, missing vs measured-zero usage, ACK+EOF, tool
  request, abnormal exit, late duplicate success. Claude scenarios run
  through `worker.execute`: chunky, crlf, error_result, bad_json,
  partial_exit, exit7, kill_self, deny_tool, control_request, usage_zero,
  empty, blank_fallback, dup_result. `ignore_term` and `group_holder`
  assert bounded teardown, unchanged `/dev/fd` baseline, reaped process
  (pid and pgid ESRCH) and no late callbacks. Worker unit tests add
  post-return revocation before commit, startup-withdrawal, progress-sink
  reentry and synthetic-sentinel non-disclosure. Event/stream caps are
  exercised at cap and cap+1 through the real drivers. Blocked-write
  withdrawal is covered end to end: the `codex-blocked-write` fixture
  stalls before reading `turn/start` while the driver writes a
  maximum-size (64 KiB) prompt into the pipe, and a timer thread revokes
  (then, in a second iteration, cancels) the control mid-write; both
  iterations settle spent and charged with the withdrawal cause, publish
  nothing, and return far before the driver backstop.
* F4 (worker): unissued `Grant{}` (`Grant_State.Invalid`) now maps to
  `Missing_Authority` in `worker/execute.odin`, with nil-grant, nil-control
  and zero-grant tests. `now_ms` uses integer `duration_nanoseconds`;
  negative deltas map to `max(u64)` (expiry) instead of float clamping.
* F5 (coverage): `admission_test.odin` adds the exhaustive 14-vendor ×
  operation/output matrix and single-field flips of every authority flag,
  revision, ID and ceiling, Turn feature/tool rejection, and Claude
  `codex_home` rejection. `assessment_test.odin` exercises all six eligible
  usage providers across their source families, unsupported pairs, invalid
  enum ordinals, unknown `Credit_Field` bits, `duration_s == 0` and
  `Billing_Cycle` windows.

Source/ledger mapping is unchanged from `design-review.md` and
`review.md`: Noko Rust `core/vendor.rs` and `utilities/usage/mod.rs` under
`.raven/durable/evidence.6pu_ekhj/noko/`, Riela `AgentGatewayNodeAdapter`
under `.raven/durable/evidence.6pu_ekhj/riela/`; alternatives (parallel
Miko copy, adapter reuse, transport guessing, legacy-trace tolerance) were
rejected in the design. No historical exclusion is inherited: the 24 IDs
in `design.md:523-548` (including
`vemna-feature:agent-gateway.md:15. Tests (\`Tests\`)`, provider gate)
remain open/unresolved pending their owning consumer gates. Package tests
contribute to RC3 (launch accounting, sentinel non-disclosure) and RC5
(post-return expiry/withdrawal, integer clock); RC1, RC2, RC4, RC6 and RC7
consumer tests, CLI/GraphQL/restart coverage and the P6 durable gates
remain pending downstream. `mise run test` was not run: its listener
tests conflict with this stage's no-network scope, as in prior increments.

## Invalid event at exhausted progress budget (Terra; acceptance false)

The worker regression fills both progress limits, then supplies an unknown
Miko event. The reviewed event ordering requires Protocol before Limit; the
test also checks that the event is not forwarded, counters are unchanged,
and settlement spends the grant without publication. The checked worker
package passed 41 tests (exit 0). The unchanged independent gate passed its
replay controls but exited 1: Lean/Odin differential, complete allocation
failure coverage, worker fixtures, full model/replay and remaining negative
controls are incomplete. Complete foreground output and exit statuses are in
`.raven/agentpolicy-terra-invalid-budget.log`. Independent review is pending;
only the command and review gates can accept the stage.

The source mappings, 14-vendor inventory, alternatives and explicit Miko
replacement are in `design-review.md`, including Noko's Rust vendor catalog
and Riela's routing design, implementation plan and AgentGateway adapter under
the corresponding `.raven/durable/evidence.6pu_ekhj/` roots. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` belongs to the provider
consumer; its complete provider fixture and end-to-end outcome remain open.
No exclusion is inherited. This package test does not establish RC1–RC4,
including RC3 handover and usage recovery. CLI, GraphQL and restart consumer
tests remain pending. P6 historical `impl-plans/active/p6-plugin-host-catalog.md:325`
and correction `:1221` require teardown and restart evidence. `mise run test`
was not run because its PDF listener conflicts with the explicit no-network
scope. The next implementation step remains the missing independent
Lean/Odin differential and complete worker and allocation coverage identified
by the gate; this regression does not close those obligations.

## Claude revocation during progress (Terra; acceptance false)

The Claude Miko fixture now revokes its control from a progress callback. It
checks the latched Revoked cause, charged and spent grant, no publication or
usage commitment, released owner pointers, and rejection of a second execution
using the spent grant. Checked and optimized integration runs each passed 32
tests with allocation tracking, exit 0; the complete foreground log is
`.raven/agentpolicy-terra-claude-revoke.log`. The unchanged command gate passed
its replay controls but exited 1 in `.raven/agentpolicy-terra-claude-revoke-gate.log`:
Lean/Odin differential, complete allocation-failure coverage, worker fixtures,
full model/replay and remaining negative controls are incomplete. Independent
review is pending; only the command and review gates can accept this stage.

The source mappings, 14-vendor inventory, alternatives and replacement decisions
are in `design-review.md`: Noko `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`
and Riela `Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under the
respective `.raven/durable/evidence.6pu_ekhj/` roots support explicit Miko
routing and rejection of unsupported transports. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` belongs to the provider
consumer; this Claude fixture is partial, and its full fixture and end-to-end
outcome remain unresolved. No exclusion is inherited. This package check does
not establish RC1–RC4, including RC3 handover and usage recovery. CLI, GraphQL
and restart consumer tests remain pending. P6 historical
`impl-plans/active/p6-plugin-host-catalog.md:325` and correction `:1221` require
teardown and restart evidence. `mise run test` was not run because its PDF test
binds a listener, outside the explicit no-network scope.

## Permission denial at the progress limit (Terra; acceptance false)

The worker regression exercises a permission-denied event immediately after
one event fills both progress limits. The denial wins over Limit, reaches no
sink, leaves the previous counters unchanged, and settles the spent grant
without publication. This checks the reviewed event ordering in `design.md`;
it adds no production behavior. The checked worker suite passed 28 tests,
exit 0, in `.raven/agentpolicy-terra-permission-priority.log`. The independent
command gate's replay controls passed, but it exited 1 in
`.raven/agentpolicy-terra-permission-gate.log`: the Lean/Odin differential,
complete allocation-failure coverage, worker fixtures, full model/replay and
remaining negative controls remain incomplete. Independent review is pending;
only the command and review gates accept this stage.

The source mappings, alternatives and 14-vendor inventory remain in
`design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` still needs its provider fixture and end-to-end consumer; no
exclusion is inherited. This package test does not establish RC1–RC4 recovery,
including RC3 usage and handover, or CLI, GraphQL and restart coverage. P6
historical `impl-plans/active/p6-plugin-host-catalog.md:325` and correction
`:1221` still require teardown and restart evidence. The full `mise run test`
was not run because its PDF test opens a listener, outside the explicit
no-network scope.

## Reused control admission ordering (Terra; acceptance false)

The production worker rejects an already-started control as Duplicate before
resolving the request. A malformed replacement request can no longer mask the
reused-control denial. `worker_reused_control_precedes_invalid_request` checks
that the fresh grant, control, receipt and clock remain untouched. The checked
worker package passed 26 tests (exit 0). The unchanged independent command gate
passed its replay controls but exited 1: the Lean/Odin differential, complete
allocation-failure coverage, worker fixtures, full model/replay and remaining
negative controls are incomplete. Complete foreground output and exit statuses:
`.raven/agentpolicy-terra-reused-control.log`. Independent review remains
pending; only the command and review gates accept this stage.

This is package admission evidence, not RC1–RC4 recovery or RC3 handover and
usage recovery. CLI, GraphQL and restart consumer tests remain pending. The P6
historical dispatch failure `impl-plans/active/p6-plugin-host-catalog.md:325`
and later correction `:1221` still require teardown and restart evidence.
The source mappings, 14-vendor inventory, alternatives and replacement
choices are in `design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15.
Tests (`Tests`)` still requires its provider fixture and end-to-end consumer;
no exclusion is inherited. `mise run test` was not run because its PDF test
opens a listener, contrary to the explicit no-network constraint.

## Expiry before progress delivery (Terra; acceptance false)

The worker regression checks that a deadline already expired at event delivery
prevents the sink callback and event accounting, suppresses later events, and
spends the grant without publication. Checked and optimized worker suites each
passed 24 tests, exit 0, with complete logs under
`.raven/agentpolicy-terra-expired-progress/`. The unchanged command gate exited
1 with replay controls passing and differential, full allocation and fixture,
model/replay, and further negative controls incomplete. Independent review is
pending; this package increment does not accept the stage. The source mapping,
excluded IDs and pending RC, P6 and consumer obligations remain documented
below and in `design-review.md` and `tests.md`.

## Pre-clock cancellation regression (Terra; acceptance false)

The package test `control_cancel_before_clock_settles_without_dispatch` checks
that cancellation sampled after reservation and before starting the clock
latches the stop, prevents dispatch, spends the grant on settlement, and
publishes nothing. The checked package run passed 61 tests (exit 0). The
unchanged command gate passed its replay controls but exited 1: the Lean/Odin
differential, complete allocation-failure and worker fixtures, full model/replay
and remaining negative controls are incomplete. Both complete command outputs
and exit statuses are in `.raven/agentpolicy-terra-preclock.log`. Independent
review remains pending; only the command and review gates accept this stage.

The source paths, alternatives, 14-vendor inventory and replacement decisions
are in `design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15.
Tests (`Tests`)` still needs its provider fixture and end-to-end consumer; no
exclusion is inherited. This package check does not establish RC1–RC4 recovery,
including RC3 usage and handover. CLI, GraphQL and restart tests remain pending.
The P6 historical close failure at `p6-plugin-host-catalog.md:325` and later
correction at `:1221` still require teardown and restart evidence. The full
`mise run test` was not run because its PDF test opens a listener, outside the
explicit no-network scope.

## Deadline maximum boundary retry (Terra; acceptance false)

Added `deadline_near_maximum` to exercise elapsed-time subtraction and exact
expiry for starts near u64 maximum. The checked package test exited 0; the
unchanged command gate exited 1 after its replay controls passed. Both complete
commands, output and exit statuses are in `.raven/agentpolicy-terra-deadline-max.log`.
The independent Lean/Odin differential, complete allocation and worker fixtures,
full model/replay and remaining negative controls remain incomplete. Independent
review remains pending; only the command and review gates accept this stage.

The source paths, alternatives, 14 vendor inventory and replacement decisions
are recorded in `design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15.
Tests (`Tests`)` still requires its provider fixture and end-to-end consumer; no
exclusion is inherited. This package test does not establish RC1–RC4, including
RC3 usage and handover, or CLI, GraphQL and restart coverage. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart evidence. The full `mise run test` remains unrun because its PDF
test opens a listener outside the explicit no-network scope.

## Active exhaustion alignment (Terra; acceptance remains false)

The reviewed F3 decision in `design.md` and `design-review.md` requires a
fresh Available observation with an active exhausted window to report
Limit_Hit. `assessment.odin` now implements that decision, retaining zero
remaining and the supplied credits. Tests cover both an explicit hit and
100% utilization, including reset equality: once the exhausted window elapses,
the remaining live window determines the result. This supersedes the older
reports below that describe F3 as an unresolved design/proof discrepancy;
the reviewed Lean theorem `assess_fresh_available_active_zero_promotes_limit_hit`
and the production decision now agree on that case. A complete independent
Lean/Odin differential remains outstanding.

The checked and optimized package runs are recorded in
`.raven/agentpolicy-active-exhaustion-final.log`. The independent command gate
exited 1 in `.raven/agentpolicy-active-exhaustion.log`: its replay controls
passed, but it reports missing differential, allocation, worker fixture,
model/replay and negative-control coverage. The reviewed design, proof and
gate remain intact. Independent implementation review remains pending; only
the command and review gates can accept this stage.

The source mapping and alternatives are in `design-review.md`: Noko's
`crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs:440–449,513–517`
under `.raven/durable/evidence.6pu_ekhj/noko/` motivates deriving exhaustion
from hits; the reviewed replacement also treats explicit false at 100% as
exhausted. Riela's routing design and adapter under the corresponding `riela/`
evidence root support explicit routing rather than fallback. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still needs its provider
fixture and end-to-end consumer; no exclusion is inherited. RC1–RC4, including
RC3 usage and handover, remain consumer tests, as do CLI, GraphQL and restart
coverage. P6 historical `p6-plugin-host-catalog.md:325` and correction `:1221`
still require teardown and restart evidence. The full `mise run test` was not
run because its PDF test opens a listener outside the no-network scope.

## Absent reset normalization (Terra; acceptance remains false)

The assessment now clears the unused reset value when `has_reset` is false,
while retaining a present reset and its expiry indication. This implements
the reviewed optional-reset contract without inferring a reset. The focused
regression and 54 checked package tests passed (exit 0); the unchanged
independent command gate exited 1. Full command output and exit statuses are
in `.raven/agentpolicy-reset-normalization.log`. The gate still identifies the
Lean/Odin differential, complete allocation and worker fixtures, full
model/replay and remaining negative controls as incomplete. The assessment
proof discrepancy described below requires design and proof review; acceptance
and independent implementation review remain pending.

Historical alternatives and exact replacement IDs, consumers and fixtures are
recorded in `design-review.md`, including excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)`, whose provider fixture
and end-to-end consumer remain unresolved. No exclusion is inherited. This
package check does not establish RC1–RC4, including RC3 usage and handover,
or CLI, GraphQL and restart consumer coverage. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart evidence. The full `mise run test` was not run because its PDF
test opens a listener outside the explicit no-network scope. Only the command
and review gates can accept this stage.

## Cancellation priority regression (acceptance remains false)

The public control test checks cancellation at the exact deadline and that a
later revocation cannot replace the latched cancellation. The checked package
passed 52 tests (exit 0); the unchanged independent command gate exited 1.
Complete commands, output and statuses are in
`.raven/agentpolicy-cancel-priority-check.log`. The gate still identifies the
Lean/Odin differential, complete allocation-failure and worker fixtures, full
model/replay and negative controls as incomplete. Independent review remains
pending. This package test does not establish RC1–RC4 consumer recovery,
CLI, GraphQL or restart behavior. The P6 close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still require
teardown and restart evidence. Source alternatives, replacement IDs, fixtures
and unresolved outcomes remain in `design-review.md`. The full suite was not
run because its PDF listener conflicts with the explicit no-network scope.
Only the command and review gates can accept this stage.

## Terra terminal-evidence replay controls

Independent refusal, truncation and missing-terminal replay fixtures passed,
including stale owner and duplicate settlement. Trace mutants were detected;
see `tests.md` and `.raven/agentpolicy-terra-terminal-evidence/verification.log`
(exit 0). The unchanged command gate exited 1; see
`.raven/agentpolicy-terra-terminal-evidence/gate.log`. This is package replay
evidence only; independent review and the existing consumer and proof gaps
remain open.

# Structured-output reuse sweep (acceptance remains false)

The valid and invalid Codex structured-output allocation sweeps now retry each
spent grant with a fresh control. Both injected failures and the uninjected
outcomes must reject reuse without starting the control or publishing output
or usage. The checked integration suite passed 21 tests (exit 0); the unchanged
independent command gate exited 1 because the Lean/Odin differential, complete
allocation and worker fixtures, full model/replay and remaining negative
controls are incomplete. Complete commands and output:
`.raven/agentpolicy-structured-reuse-check.log`. Independent review is pending;
only the command and review gates can accept this stage.

This is package evidence, not RC3 handover and usage recovery or RC1, RC2 and
RC4 consumer coverage. CLI, GraphQL and restart tests remain pending. P6's
historical `p6-plugin-host-catalog.md:325` close failure and correction at
`:1221` still require teardown and restart evidence. Source alternatives,
replacement IDs, consumers and unresolved fixtures remain in
`design-review.md`; no exclusion is inherited. The full `mise run test` was
not repeated because its PDF listener conflicts with the no-network scope.
The assessment design/proof discrepancy remains open for review.

# Malformed usage reuse sweep (acceptance remains false)

The public Codex malformed-usage allocation sweep now also attempts reuse of
each spent grant with a fresh control. Every injected failure and the final
uninjected Protocol result must reject reuse without progress, charge, output
or usage publication. The checked integration suite passed 21 tests (exit 0).
The independent command gate exited 1: Lean/Odin differential, complete
allocation and worker fixture coverage, full model/replay and remaining
negative controls are unfinished. Complete log for both commands and their
exit statuses: `.raven/agentpolicy-malformed-reuse-check.log`. Independent
review remains pending; only command and review gates can accept this stage.

This is a package fixture, not RC3 handover and usage replay, RC1, RC2 or RC4
consumer evidence. CLI, GraphQL and restart checks remain pending. The P6
historical `p6-plugin-host-catalog.md:325` close failure and correction at
`:1221` still require teardown and restart evidence. Source alternatives,
replacement IDs, consumers and unresolved fixtures remain in
`design-review.md`; no exclusion is inherited. The full `mise run test` was
not repeated because its PDF listener conflicts with the no-network scope.
The accounting design/proof discrepancy described below still needs review.

# Failed terminal allocation sweep (acceptance remains false)

The public Codex worker fixture now sweeps allocation failures through a failed
terminal response after progress. Every injected failure leaves the grant spent,
the attempt unresolved and output and usage unpublished; reuse is rejected.
The uninjected fixture returns Driver_Failed. Checked and optimized integration
runs passed 21 tests each (exit 0): `.raven/agentpolicy-failed-terminal-sweep.log`
and `.raven/agentpolicy-failed-terminal-speed.log`. The unchanged independent
command gate exited 1: `.raven/agentpolicy-failed-terminal-gate.log`. Lean/Odin
differential, complete allocation and fixture coverage, full model/replay and
remaining negative controls are open. The assessment proof discrepancy below
requires design/proof review. Independent review is pending; only command and
review gates can accept this stage.

This package fixture does not establish RC3 handover and usage replay, RC1,
RC2 or RC4 consumer tests, or CLI, GraphQL and restart coverage. P6 historical
`p6-plugin-host-catalog.md:325` and later correction `:1221` still require
teardown and restart tests. Source paths, alternatives, exact replacement IDs,
consumers and unresolved fixtures remain in `design-review.md`; no exclusion is
inherited. The full `mise run test` was not repeated because its PDF listener
conflicts with the explicit no-network restriction.

# Unknown terminal allocation sweep (acceptance remains false)

The public Codex worker fixture now sweeps allocation failures through an
unknown terminal status after output and usage events. Each injected failure
leaves the grant spent, the attempt unresolved and output and usage unpublished;
the uninjected run ends in Protocol. Checked and optimized integration suites
passed 20 tests each (exit 0): `.raven/agentpolicy-unknown-sweep.log` and
`.raven/agentpolicy-unknown-sweep-speed.log`. The unchanged command gate exited
1: `.raven/agentpolicy-unknown-sweep-gate.log`. Lean/Odin differential,
complete allocation and fixture coverage, full model/replay and remaining
negative controls are open, as is independent review. The reviewed assessment
and proof discrepancy below requires design/proof review. Only command and
review gates can accept the stage.

This package fixture does not establish RC3 handover and usage replay, RC1,
RC2 or RC4 consumer tests, or CLI, GraphQL and restart coverage. P6 historical
`p6-plugin-host-catalog.md:325` and later correction `:1221` still require
teardown and restart tests. Source paths, alternatives, exact replacement IDs,
consumers and unresolved fixtures remain in `design-review.md`; no exclusion is
inherited. The full `mise run test` was not repeated because its PDF listener
conflicts with the explicit no-network restriction.

# Malformed usage allocation sweep (acceptance remains false)

The Codex malformed-usage fixture now sweeps allocator failures through the
public worker until the uninjected Protocol outcome. Each injected failure
must leave the grant spent, the dispatch unresolved and output and accounting
unpublished. The checked integration package passed 19 tests, exit 0; complete
log `.raven/agentpolicy-invalid-usage-sweep.log`. The independent command gate
exited 1, complete log `.raven/agentpolicy-invalid-usage-sweep-gate.log`:
Lean/Odin differential, complete allocation and worker fixture coverage, full
model/replay and remaining negative controls remain incomplete. Independent
review is pending. Only command and review gates can accept this stage.

This is package evidence; RC3 handover and usage replay, RC1, RC2 and RC4
consumer tests and CLI, GraphQL and restart coverage remain pending. P6's
historical `p6-plugin-host-catalog.md:325` and correction `:1221` still require
teardown and restart tests. Source paths, alternatives, exact replacement IDs,
consumers and unresolved fixtures remain in `design-review.md`; no exclusion
is inherited. The full suite was not repeated because its PDF listener conflicts
with the explicit no-network restriction. The reviewed assessment/proof
discrepancy remains open for design and proof review.

# Malformed Codex usage fixture (acceptance remains false)

The offline Codex fixture now sends a negative input token count after valid
output. The public worker rejects the malformed event as Protocol, spends the
charged grant, marks the dispatch unresolved, publishes neither output nor
usage, and rejects grant reuse. The checked integration suite exited 0; complete
log `.raven/agentpolicy-malformed-usage.log`. The unchanged independent gate
exited 1; complete log `.raven/agentpolicy-malformed-usage-gate.log`. Its
Lean/Odin differential, complete allocation-failure and worker fixtures, full
model/replay and remaining negative controls remain incomplete. The assessment
proof discrepancy documented below still needs design/proof review. Independent
review is pending and only command and review gates can accept this stage.

This is a package fixture, not RC3 handover and usage replay, RC1, RC2 or RC4
consumer evidence. CLI, GraphQL and restart coverage remain pending. P6
historical `p6-plugin-host-catalog.md:325` and correction `:1221` still require
teardown and restart evidence. Source paths, alternatives, exact replacement
IDs, consumers and unresolved fixtures remain in `design-review.md`; no
exclusion is inherited. The full `mise run test` was not repeated because its
PDF listener conflicts with the explicit no-network restriction.

# Unknown terminal fixture retry (acceptance remains false)

The public worker now has an offline Codex process fixture with an unknown
terminal status following a valid output and usage event. It asserts Protocol,
a charged and spent grant, unresolved outcome, and no output or usage
publication. This exercises terminal evidence through Miko; it is package
fixture evidence, not proof of the full contract. The checked integration
suite passed 17 tests, exit 0, complete log
`.raven/agentpolicy-unknown-terminal.log`. The initial gate attempt exited 1
because its default scratch root was unwritable (complete log
`.raven/agentpolicy-unknown-terminal-gate.log`); the retry using the
checkout-hashed `/private/tmp/noko-builds` root exited 1, complete log
`.raven/agentpolicy-unknown-terminal-gate-retry.log`. The gate still reports
the Lean/Odin differential, complete allocation-failure coverage, worker
fixtures, full model/replay and negative controls as incomplete. The existing
assessment discrepancy needs design/proof review; the approved files and gate
were preserved. Independent review remains pending.

RC3 handover and usage replay, RC1, RC2 and RC4 consumers, CLI, GraphQL and
restart tests remain pending. P6 historical `p6-plugin-host-catalog.md:325`
and correction `:1221` still require teardown and restart evidence. Source
paths, alternatives, exact replacement IDs, consumers and unresolved fixtures
are recorded in `design-review.md`; no exclusion is inherited. The full
`mise run test` was not repeated because its PDF listener conflicts with the
explicit no-network restriction. Only the command and review gates can accept
this stage.

# Independent event accounting replay retry

Terra replayed `replay/tests/event-limit.itf.json` through the production
policy transitions and checked four field-specific trace mutations; the
pristine and restored runs passed, and each mutant failed at the intended
field. See `tests.md` and `.raven/agentpolicy-terra-event-control/` for
complete evidence. The independent gate exited 1 and the stage remains
unaccepted; the remaining differential, allocation, fixtures, model, replay
and negative-control obligations and consumer tests below remain open.

# Implementation status

## Control identity binding (acceptance remains false)

The checked reservation binds the stable Control address to its lifecycle.
Another Control with the same ticket cannot initialize or sample that run;
the receipt clears the borrowed control pointer along with the grant pointer.
The package regression checks rejection without mutation and continued use by
the original control. The policy and worker debug tests both exited 0; the
independent command gate exited 1 because its differential, full allocation
and fixture coverage, model/replay and negative controls remain incomplete.
Complete commands and output: `.raven/agentpolicy-control-identity-check.log`.
Independent review remains pending; only the command and review gates can
accept this stage. The reviewed design and proofs were not changed.

This is package evidence, not RC3 handover and usage replay or RC1, RC2 and
RC4 consumer coverage. CLI, GraphQL and restart tests remain pending. The P6
historical close failure at `p6-plugin-host-catalog.md:325` and correction at
`:1221` still require teardown and restart evidence. Source alternatives,
replacement IDs, consumers and unresolved fixtures remain in
`design-review.md`; no exclusion is inherited. `mise run test` was not run
because its PDF listener conflicts with the explicit no-network instruction.

## Terminal stuttering model increment (acceptance remains false)

Added `duplicate_finish_run` to the partial Quint model: after a successful
settlement, duplicate settlement, stop and dispatch must preserve publication,
charge, spent status and the Done phase. The Rust-backend directed run exited 0
with the cached evaluator copied into the isolated home; complete log
`.raven/agentpolicy-terminal-stutter-retry.log`. The initial attempt exited 1
because the isolated home lacked the cached evaluator and Quint attempted a
fetch; no downloaded evaluator was used. The package test exited 0 and the
independent command gate exited 1; complete log
`.raven/agentpolicy-terminal-stutter-check.log`. A manually constructed ITF
trace of the directed sequence now passes production replay; a mutated final
publication expectation fails at the intended step and the pristine trace
passes again. Complete logs and traces are in
`.raven/agentpolicy-terra-terminal-stutter/`; this does not establish an
exported Quint trace or a production-code mutation. The subsequent independent
gate exited 1. Lean/Odin differential, complete
allocation and worker fixtures, full model/replay and negative controls remain
open. The reviewed proof, design and gate are unchanged. Only command and
independent review gates can accept the stage.

This is model and package evidence, not RC3 handover/usage replay or RC1,
RC2 and RC4 consumer coverage. CLI, GraphQL and restart checks remain pending.
P6 historical close failure `p6-plugin-host-catalog.md:325` and correction
`:1221` still need teardown and restart evidence. Source alternatives, exact
replacement IDs, consumers and unresolved fixtures remain in `design-review.md`;
no exclusion is inherited. The full suite was not repeated because its PDF
listener conflicts with this stage's explicit no-network restriction.

## Invalid-event model increment (acceptance remains false)

The partial lifecycle model and production replay now exercise an invalid
event: only the matching owner can stop a running lifecycle, and subsequent
settlement spends the grant without publishing. This adds one protocol path;
it does not complete admission, worker or accounting modeling. Quint check and
five directed Rust-backend runs exited 0. Seed 12345 generated 1,000 traces
without an invariant violation; replaying all 1,000 using the actual policy
replay binary exited 0. The automatic Raven replay invocation exited 1 at
initialization because it selected a different replay driver; the separate
native replay is recorded rather than treating that invocation as a pass.
Complete logs: `.raven/agentpolicy-invalid-event-model-retry.log`,
`.raven/agentpolicy-invalid-event-replay.log`, and
`.raven/agentpolicy-invalid-event-native-replay.log`; traces:
`.raven/traces.7384788900`. The command gate exited 1: Lean/Odin differential,
complete allocation and fixture coverage, full model/replay and negative
controls remain open. Independent review is pending. Only command and review
gates can accept the stage.

This is package evidence. RC3 handover and usage replay, RC1, RC2 and RC4,
CLI, GraphQL and restart consumer tests remain pending. P6 historical close
failure `p6-plugin-host-catalog.md:325` and correction `:1221` still require
teardown and restart evidence. Source alternatives, exact replacement IDs,
consumers and unresolved fixtures remain in `design-review.md`; no exclusion
is inherited. `mise run test` was not repeated because its PDF listener is
outside the explicitly prohibited network scope.

## Progress callback cancellation (acceptance remains false)

`worker_progress_resamples_cancellation_after_sink` exercises cancellation
raised by the progress sink during a delivered event. The event is counted,
the callback's cancellation is sampled before further progress, and a later
successful driver return cannot publish output. The checked worker package
passed 21 tests with memory tracking (exit 0, seed 98576372959114; complete
log `.raven/agentpolicy-progress-resample.log`). The independent command gate
exited 1 (complete log `.raven/agentpolicy-progress-resample-gate.log`): its
partial replay controls passed, while the Lean/Odin differential, complete
allocation-failure coverage, worker fixtures, full model/replay and remaining
negative controls are unfinished. No production behavior changed here.

This is package evidence only. RC3 handover/usage replay, RC1, RC2 and RC4,
and CLI, GraphQL and restart consumer tests remain pending. P6's historical
close failure at `p6-plugin-host-catalog.md:325` and correction at `:1221`
still require teardown and restart evidence. Source paths, alternatives, exact
replacement IDs, consumers and unresolved fixtures remain in the reviewed
ledger below and `design-review.md`; no exclusion is inherited. The full
`mise run test` was not repeated because its PDF listener conflicts with the
explicit no-network scope. Only the command and independent review gates can
accept this stage.

## Host binding substitution regression (acceptance remains false)

The worker test now presents independently valid alternate executable,
launcher revision, workspace revision, and workspace paths against an issued
grant. Each is rejected as stale before the clock callback; the grant and
control remain unchanged and the original owner can still cancel without a
dispatch. This is a package check of the reviewed binding invariant, not an
independent implementation approval. The checked worker suite passed 20 tests
(exit 0, complete log `.raven/agentpolicy-host-binding-test.log`). The first
scratch setup failed with permission denied at the default build root; the
successful run used `ODIN_BUILD_ROOT=/private/tmp/noko-builds` and a private
checkout-hashed temporary directory. The independent `check.py` exited 1
(complete log `.raven/agentpolicy-host-binding-gate.log`): Lean/Odin
differential, complete allocation-failure and worker fixture coverage, full
model/replay and remaining negative controls are still open. In particular the
assessment discrepancy below requires reviewed design/proof resolution.

RC3 handover and usage replay and RC1, RC2 and RC4 consumer cases remain open;
package tests do not establish CLI, GraphQL or restart coverage. P6's historical
`p6-plugin-host-catalog.md:325` close failure and later `:1221` correction
still require teardown and restart evidence. Source paths, alternatives, exact
replacement IDs, consumers and unresolved fixtures remain in `design-review.md`.
The full `mise run test` was not repeated because the prior complete run failed
on the PDF listener and this stage forbids network access. Only the command and
independent review gates can accept this stage.

## Pre-existing cancellation test (acceptance remains false)

The worker test independently checks cancellation alone before the initial
clock read: no clock callback, no charge or output, a spent grant and a
Cancelled terminal receipt. Checked and optimized worker suites each passed
17 tests, exit 0. The independent gate exited 1 with its previously identified
differential, allocation, fixture, model/replay and negative-control gaps.
Commands, complete logs and pending RC and P6 consumer evidence are recorded
in `tests.md`. This is package evidence only; stage acceptance remains false.

## Invalid event regression (acceptance remains false)

The worker progress test now sends an out-of-range Miko event kind and checks
that it latches Protocol before counting or forwarding its payload. The checked
worker suite passed 15 tests with memory tracking, exit 0; complete log
`.raven/agentpolicy-invalid-event-retry.log`. The independent command gate exited
1, complete log `.raven/agentpolicy-invalid-event-gate.log`: its partial replay
controls passed, while the Lean/Odin differential, complete allocation and
worker fixtures, full model/replay and remaining negative controls are open.
No production behavior changed in this increment. The assessment/proof mismatch
described below still needs reviewed resolution. Only the command and independent
review gates can accept this stage.

This is a package test, not the pending RC3 usage replay, RC1/RC2/RC4, CLI,
GraphQL or restart consumer coverage. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still require teardown
and restart evidence. The historical source paths, alternatives, exact
replacement IDs, consumers and unresolved fixtures remain in `design-review.md`;
no exclusion is inherited. `mise run test` was not repeated because its PDF test
opens a listener outside the explicit no-network scope; the earlier completed
failure is recorded below.

## Assessment limit-hit regression (acceptance remains false)

The production assessment test now covers a fresh explicit Limit_Hit with no
credits or windows, the same status with an elapsed window, and expiry at the
TTL boundary. The first two must report zero remaining; TTL expiry takes
precedence once the snapshot is no longer fresh. This exercises the reviewed
accounting contract in `design.md:314`, not the Lean/Odin differential. The
fixed Lean model's `assess` no-active-window branch instead returns
Unavailable or Expired for these no-credit inputs. A design/proof review and
reviewed correction are needed before the differential can pass; the proof and
gate have not been changed.

Checked and optimized package tests each passed 50 tests with memory tracking,
exit 0; complete logs `.raven/agentpolicy-assessment-none.log` and
`.raven/agentpolicy-assessment-speed.log`. The independent `check.py` exited 1;
its replay controls passed but differential, allocation, fixture, model and
negative-control coverage remain incomplete. Complete log
`.raven/agentpolicy-assessment-gate.log`. The full `mise run test` was not
repeated because its PDF test opens a listener, contrary to the no-network
scope. This is package evidence only: RC3 usage replay, RC1/RC2/RC4, CLI,
GraphQL and restart coverage remain pending. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still require
teardown and restart evidence. Source paths, alternatives, exact replacement
IDs and unresolved consumers are retained in `design-review.md`; no exclusion
is inherited. Only the command and independent review gates can accept this
stage.

## Reused control reservation (acceptance remains false)

The worker now preserves the checked reservation's Duplicate result when a
fresh grant is presented with an already-started control. The package test
checks that neither authority is changed and no receipt or text is returned.
The checked worker suite passed 15 tests with memory tracking, exit 0, complete
log `.raven/agentpolicy-control-duplicate.log`. The independent command gate
exited 1, complete log `.raven/agentpolicy-control-duplicate-gate-retry.log`;
its replay controls passed, but the gate still identifies the Lean/Odin
differential, complete allocation and worker fixtures, full model/replay and
negative controls as incomplete. The first gate invocation also exited 1 but
its wrapper failed to append the exit status because `status` is read-only in
zsh; its output is `.raven/agentpolicy-control-duplicate-gate.log`.

The next differential must resolve a concrete assessment discrepancy without
altering the reviewed proof as an implementation shortcut: `assessment.odin`
treats empty credits as no measurement and a fresh explicit Limit_Hit as zero
remaining, while `proofs/Agentpolicy.lean` models any `hasCredits` as available
and its no-active-window Limit_Hit branch can return no remaining value. The
Lean model also classifies an active zero remaining as Limit_Hit whereas the
Odin assessment preserves the explicit Available status. Compare those inputs
against the reviewed contract and obtain the appropriate proof/design review.

This is package evidence, not CLI, GraphQL, restart or recovery coverage.
RC3 handover/usage replay and RC1, RC2 and RC4 consumer cases remain open.
The P6 historical close failure at `p6-plugin-host-catalog.md:325` and later
correction at `:1221` still require teardown and restart evidence. Source
paths, replacement IDs, consumers and unresolved fixtures are in
`design-review.md`; no exclusion is inherited. `mise run test` was not run
because its PDF listener conflicts with the explicit no-network scope. Only
the independent command and review gates can accept the stage.

## Invalid settlement stop cause (acceptance remains false)

The public `grant_finish` now rejects an out-of-range `final_stop` before
changing either the grant or lifecycle. The focused test supplies 255 after
dispatch, checks both values remain unchanged, then settles successfully with
valid facts. This enforces the reviewed typed stop-cause boundary and does not
change the design or proof. It is a package check, not a consumer or recovery
test. `mise exec -- odin test odin/agentpolicy -vet -o:none
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` passed
49 tests (exit 0; complete log `.raven/agentpolicy-invalid-stop-test.log`).
The independent `check.py` gate exited 1 (complete log
`.raven/agentpolicy-invalid-stop-gate.log`); Lean/Odin differential, complete
allocation and worker fixtures, full model/replay and negative controls remain
open. Independent review has not accepted the stage. The full `mise run test`
was not repeated: its PDF test opens a listener, conflicting with the explicit
no-network scope; its earlier complete failure is recorded below.

RC3 handover and usage replay, RC1/RC2/RC4 recovery, and CLI, GraphQL and restart
consumer tests remain pending. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still need teardown
and restart evidence. Source paths, alternatives, exact replacement IDs,
consumers and unresolved fixture outcomes remain in `design-review.md`; no
exclusion is inherited. Only the command and independent review gates can
accept this stage.

## Final settlement stop replay increment (acceptance remains false)

The partial Quint model and production replay now include a stop supplied at
settlement after dispatch. A valid result must remain unpublished, and the
grant must be spent. The replay invokes `grant_finish` with `final_stop` on
the actual lifecycle; stale owners and missing driver return remain no-ops.
This adds one transition to the partial model, not a complete worker model.

Quint check, four directed Rust-backend tests, and 1,000 production replays
of 60 steps with seed 12345 all exited 0; complete log
`.raven/agentpolicy-final-stop-replay.log`, traces `.raven/traces.7382839840`.
The independent `check.py` gate exited 1; complete log
`.raven/agentpolicy-final-stop-gate.log`. It still requires Lean/Odin
differential, complete allocation and fixture coverage, full model/replay,
and further negative controls. No production behavior changed in this
increment. Only the command and independent review gates can accept the stage.

RC3 handover and usage replay, RC1, RC2 and RC4, and CLI, GraphQL and restart
consumer tests remain pending. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` require teardown
and restart evidence. Source comparisons, alternatives, exact replacement IDs,
consumers and unresolved fixtures remain in `design-review.md`. `mise run
test` was not repeated because its PDF test opens a listener, prohibited by
the explicit no-network scope; its prior completed failure is recorded below.

Incomplete. `catalog.odin` exposes the reviewed vendor and source inventory;
it is an informational capability boundary and cannot authorize or launch a
turn. The remaining admission intersection, one-use grants, lifecycle and
settlement, accounting, worker, replay and integration verification described
in `design.md` have not been implemented. Do not treat this package as an R4
consumer or production-ready implementation. `usage.odin` normalizes one
reported Miko usage sample, preserving presence and rejecting invalid reported
costs. It is not connected to a worker or receipt.

The focused catalog test compares the 14 canonical identities, transports,
source masks and enabled turn outputs with independent literals. Command:
`mise exec -- odin test odin/agentpolicy -out:.raven/agentpolicy-implementation/catalog-test`.
Exit status: 0. Complete log: `.raven/agentpolicy-implementation/catalog-check.log`.
Scratch was created using `ODIN_BUILD_ROOT=/private/tmp/noko-builds` and
`scripts/odin_paths.py`, and removed after the command. The proof and design
remain unchanged; this test does not connect the proof to native behavior.

Subscription assessment is now implemented as a pure, caller-supplied snapshot operation in `assessment.odin`. It has not been integrated with a worker. The remaining admission, lifecycle, worker, model and integration obligations above remain open.

`clock.odin` implements the reviewed single-budget monotonic deadline arithmetic,
including sticky expiry and regression detection. It is not yet connected to a
control or worker and does not make the package production ready.

`lifecycle.odin` adds an internal, single-writer transition and settlement
primitive based on the reviewed Lean machine. It is not exposed as authority:
there is still no admission, binding, grant issuance, public replay API or
worker integration. Grant spending and atomicity across grant and run remain
unimplemented. The primitive must be integrated and reviewed against the
full binding before it can participate in execution.

Admission work in progress: `admission.odin` adds allocation-free request,
host policy, launcher, workspace and limit types and an initial intersection
check. The returned route borrows its input strings and does not authorize
execution. This is not a completed production admission boundary: grant
issuance and reservation, worker integration, full ordered validation and
complete review against the approved design remain outstanding. Do not use
this partial API to dispatch a provider.

`grant.odin` adds an internal grant state primitive: it re-resolves routes
before issue and reservation, rejects forged bindings and mismatched serials,
and permits a single Fresh → Held → Spent transition. Its serial uniqueness
and borrowed input immutability remain host obligations. It is not yet tied to
lifecycle settlement or exposed to a worker, and does not authorize execution.
The production worker, public replay transitions and model remain absent.
# Grant/lifecycle integration (partial)

The internal `grant_begin` and `grant_finish` transitions couple reservation
and settlement to the lifecycle. They reject a mismatched owner or a finish
before a dispatched driver returns without mutating either object. The caller
must serialize access. These primitives are not yet connected to a production
consumer and do not complete the approved design.



## Public transition increment

The grant and lifecycle types and checked operations are now accessible to an
external consumer. `grant_begin` couples reservation to lifecycle initialization;
`grant_finish` couples settlement to spending. Reservation, spending and raw
lifecycle initialization remain private. The issuer must provide unique serials,
serialize access and retain immutable borrowed route inputs. This is a trusted
in-process boundary, not protection against a malicious embedding program.

The worker, control and receipt integration, private admission markers, Quint
model, production replay, fixture integration and remaining independent checks
are still missing. Public transitions alone do not complete R4.

## Control sampling increment

`control.odin` adds single-owner deadline sampling and atomic sticky revocation
and cancellation flags. It requires a matching held lifecycle and ticket to
start, rejects mismatched sampling without changing the lifecycle or clock, and
latches revocation before cancellation before timeout. This is a building block:
no worker invokes it yet, and a caller must reserve the grant before reading the
initial clock. The production worker, model, replay and acceptance remain open.

## Control-bound reservation

`controlled_begin` checks the control ticket and grant identity before the
existing coupled reservation. A stale control leaves the grant and lifecycle
unchanged, so the matching owner can still reserve. This is a production
transition building block, not a worker: it does not dispatch Miko or complete
R4. The next production dependency remains `odin/agentpolicy/worker`, including
its closed driver switch, synchronous return, result validation and settlement.
The model and production replay are also still absent.

`control_begin` now takes the held grant and derives the deadline from its
approved route, rather than accepting a caller-supplied budget. It rejects a
different grant ticket before changing the control. This is still only a
transition increment; the production worker and model remain outstanding.

Focused verification: `mise exec -- odin test odin/agentpolicy -vet -o:none
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentpolicy-terra-current/test` exited 0, 46 tests, seed
80957938750578; complete log `.raven/agentpolicy-terra-current/test.log`.
Scratch used `ODIN_BUILD_ROOT=/private/tmp/noko-builds`, the checkout-hashed
path from `scripts/odin_paths.py`, and a removed private run directory. This
check does not establish the worker, model or proof-to-native correspondence.

## Retry verification

`mise run test` exited 1; complete log: `.raven/agentpolicy-terra-retry/mise-test.log`.
The failure was in `odin/pdfcli/tests/check.py` at `sock.bind("s.sock")`,
which returned `PermissionError: [Errno 1] Operation not permitted` in this
environment. This does not verify the missing agentpolicy worker or model.
The previous agentpolicy check in `.raven/noko-agentpolicy-check.log` exited 1
because `odin/agentpolicy/model.qnt` is missing. The next production dependency
remains `odin/agentpolicy/worker.execute`, including the closed Miko switch,
return validation, settlement and accounting. The required model, replay and
fixture integration remain open. No production operation was added in this retry.

## Worker result validation increment

`worker/result.odin` stages bounded text and strict `Approved` JSON validation
using Miko's wiping arena and parser, and maps explicit terminal stop reasons. A false boolean is distinguished from an
absent value; parse allocation failure is distinguished from invalid data. The
result remains borrowed and no output is published by this increment. Focused
`odin test odin/agentpolicy/worker -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`
passed two tests (seed 84620864586822, exit 0, complete log
`.raven/agentpolicy-worker-test.log`). The final run used a Python temporary directory under the checkout-hashed build root. An earlier run left a nonempty scratch directory after its cleanup failed.

Acceptance remains false. `worker.execute`, Miko driver selection, callbacks,
clock and cancellation integration, settlement and ownership transfer remain
unimplemented. The validator is not yet called by a consumer. The Quint model,
production replay, fixture tests, negative controls, optimized checks, CLI,
GraphQL and restart coverage remain pending. RC1–RC4 and P6 consumer gates are
not established by this package test; the detailed historical evidence and
replacement ledger are retained in `design-review.md`. The next production
operation is the checked synchronous worker, beginning with reservation and
closed driver selection, followed by return validation and settlement.

Full-suite retry: `mise run test` was interrupted during the design gate;
the Python wrapper exited on SIGINT (130), so there is no completed suite
result. Partial log: `.raven/agentpolicy-worker-mise-test.log`. This is not a
passing verification and must be rerun to completion after implementation.

## Synchronous worker increment (acceptance remains false)

`worker/execute.odin` now reserves the matching grant before sampling control,
uses a closed Claude/Codex Miko driver switch with explicit environment and one
attempt, counts metadata-only progress, stages terminal result and usage, and
settles only after synchronous return. Revocation before dispatch spends the
grant without a charge. The caller must retain the borrowed authority and
control through the call; `worker.release` releases transferred text. The
focused worker test passed six tests (exit 0, seed 85267493995787; complete
log `.raven/agentpolicy-worker-execute-check.log`). This includes stale binding,
prelaunch revocation and failed driver settlement; it does not prove successful
fixture execution or consumer integration.

The historical mapping and exclusion ledger are in `design-review.md`, including
RC3 and P6 `p6-plugin-host-catalog.md:325` with the later `:1221` correction.
That review describes the approved design; it is not an implementation approval.
Current package tests are distinct from the pending CLI, GraphQL, restart and
fenced durable publication tests. RC1, RC2 and RC4 remain downstream. The
provider replacement IDs and fixture assignments listed in that ledger remain
unresolved, including the Claude/Codex synthetic fixture and production replay.

Remaining stage work: successful and negative Claude/Codex process fixtures,
callback, timeout, cancellation, ownership and allocation-failure checks; a
complete Quint model and production replay with negative controls; optimized and
external-consumer checks; dependency audit; command gate and independent review.
The current worker has no deterministic clock seam and has not passed those
checks. No package test establishes R4, P6 or recovery acceptance.

After the final worker edits, the same focused command passed six tests again
(exit 0, seed 85720358286034; complete log
`.raven/agentpolicy-worker-execute-final.log`). The full suite was started
before those two small worker edits, so even a successful suite would not
validate those final bytes.

Optimized focused worker command (`-vet -o:speed` and bad-memory tracking)
passed six tests (exit 0, seed 85825516183358; complete log
`.raven/agentpolicy-worker-execute-speed.log`). This is not the separate
optimized fixture and production replay acceptance gate.

Full-suite verification: `mise run test` exited 1 after 1031.39 seconds;
complete log `.raven/agentpolicy-worker-mise-test-final.log`. The PDF CLI
check failed at `odin/pdfcli/tests/check.py:248` when `sock.bind("s.sock")`
returned `PermissionError: [Errno 1] Operation not permitted`. This is an
environment restriction outside agentpolicy and is not a passing suite. The
suite began before the final two worker edits; focused tests above cover the
final worker bytes. Stage acceptance remains false.

## Production replay increment — acceptance remains false

`replay/main.odin` implements an external ITF consumer for the existing partial
lifecycle model. It resolves and issues a real grant, reserves it with
`grant_begin`, and applies dispatch, stop and settlement to production APIs.
Each row compares phase, charge, publication, spending and stop state against
the model; stale-owner actions use a substituted ticket. It uses the Raven
tracking allocator and does not copy expected state into the implementation.

With `RAVEN_RUNNER=odin/agentpolicy/replay`, the pinned Rust Quint simulation
and replay of 1,000 traces (60 steps, seed 12345) exited 0, with no leaks or
bad frees. Complete log `.raven/agentpolicy-replay-turn-final.log`; traces
`.raven/traces.5048454803`. The first attempt omitted `RAVEN_RUNNER` and used
the unrelated default runner (exit 1, complete log
`.raven/agentpolicy-replay-turn.log`); it is not evidence against this runner.
Focused checked package, external transition and worker tests passed 46, 4 and
7 tests respectively, each exit 0; complete combined log
`.raven/agentpolicy-replay-package-tests.log`. Scratch was a Python temporary
directory under the checkout-hashed root with `ODIN_BUILD_ROOT` set to
`/private/tmp/noko-builds`. The configured default root rejected temporary
directory creation with `PermissionError`.

This replay covers only the partial model: admission, grant identity variants,
control sampling, usage, progress, worker returns and crash recovery are not
modeled. Extend those decisions and add targeted failing mutations with restored
runs. Successful Claude and Codex synthetic process fixtures, timeout and
cancellation, allocator failures across the worker, optimized replay and the
independent command and review gates remain open. The repository-wide
`mise run test` was not rerun: the prior complete run recorded above attempts a
socket bind, conflicting with this turn's no-network constraint. RC3 package
checks do not establish redacted handover, restart or usage replay. CLI,
GraphQL, restart and P6 durable dispatch consumers remain pending. Historical
source mapping and the nine exact replacement IDs, consumers and unresolved
fixtures remain in `design-review.md`; none is accepted by this increment.

## Retry 314: settlement precedence (acceptance remains false)

The worker now delays fallible result parsing until the prior stop, attempt,
driver, cleanup and terminal-evidence checks have succeeded. This prevents a
parser allocation failure from masking the earlier reviewed failure. The
focused worker test, including the new evidence-precedence cases, passed nine
tests with vet and allocation tracking (exit 0, seed 87237772524431; complete
log `.raven/agentpolicy-retry-314-worker-final.log`). This is a package check,
not the command or independent review gate. The proof and partial replay were
not rechecked in this increment.

The preceding command gate `.raven/noko-agentpolicy-check.log` ended with exit
2 because `odin/agentpolicy/check.py` is absent; it remains a pending independent
gate and was not replaced. Successful Claude and Codex process fixtures,
worker allocation failure and cancellation coverage, complete model/replay,
negative controls and independent review remain open. RC3 handover and provider
overflow, RC1/RC2/RC4 downstream cases, and CLI, GraphQL and restart coverage
remain pending. P6's historical `p6-plugin-host-catalog.md:325` close failure
and later `:1221` correction require real teardown and restart evidence. The
source mapping, replacement IDs, consumers and unresolved fixtures remain in
`design-review.md`; none is accepted by this change. The repository-wide
`mise run test` was not rerun because its PDF test opens a listener, contrary to
this turn's explicit no-network restriction; the prior complete failure is
recorded above. Stage acceptance remains false.

## Retry 316: partial independent replay control

`check.py` now checks one pristine/mutant/restored production replay sequence.
It fails closed with exit 1 while the complete independent gate is missing;
see `tests.md` for the exact result and logs. This does not resolve the
remaining production fixture, model, differential, allocation, recovery or
consumer gaps. Stage acceptance remains false.

## Retry 318: deterministic pre-dispatch clock checks

The worker now has a package-private clock seam. Its public execution path
continues to use the monotonic system clock and the closed Miko driver switch.
A deterministic worker test checks both expiry at the deadline and clock
regression after reservation: each spends the grant and stops without a
dispatch charge or publication. `mise exec -- odin test
odin/agentpolicy/worker -vet -o:none
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:.raven/agentpolicy-clock-test` exited 0, 10 tests, seed 87660616428852;
complete log `.raven/agentpolicy-clock-retry-final.log`. Scratch used a Python
temporary directory under the checkout-hashed build root. The earlier syntax
failure is recorded in `.raven/agentpolicy-clock-retry.log` (exit 1).

Acceptance remains false. Successful and negative Claude/Codex fixtures,
post-dispatch timeout and cancellation, allocation failures, complete model and
replay, Lean/Odin differential and independent negative controls remain open.
The prior command gate's fail-closed result is `.raven/noko-agentpolicy-check.log`;
it does not validate this increment. RC3 handover and usage replay, RC1/RC2/RC4,
and CLI, GraphQL and restart consumer coverage remain pending. P6's historical
`p6-plugin-host-catalog.md:325` and correction at `:1221` still require teardown
and restart evidence. The exact replacement IDs and unresolved fixture assignments
remain in `design-review.md`. The full `mise run test` was not repeated because
its PDF test opens a listener, which conflicts with the no-network instruction;
the prior complete failure is recorded above. Only command and review gates can
accept this stage.

## Independent replay observation controls

The test step extended `check.py` to verify pristine/mutant/restored replay
behavior independently for phase, charge, publication, spending and stop.
All five controls passed; the enclosing incomplete gate exited 1. See
`tests.md` and `.raven/agentpolicy-terra-controls-final.log` for the complete
results and remaining obligations. Stage acceptance remains false.

## Grant ownership binding retry

The checked lifecycle now retains the address of the stable grant that created
it. `control_begin` and `grant_finish` reject a different grant even if its
ticket matches. The external transition test creates two valid routes with
different policy revisions and equal ticket fields, and checks that substituted
control initialization and settlement leave the objects unchanged. The host
still owns serial uniqueness and must keep the grant at a stable address.

Focused debug tests with vet and bad-memory tracking passed: 46 package, four
external transition and 10 worker tests; exit 0, complete log
`.raven/agentpolicy-grant-owner-verified.log`. Earlier failed setup and compile
attempts are in `.raven/agentpolicy-grant-owner-retry.log` and
`.raven/agentpolicy-grant-owner-final.log` (both exit 1). The independent
`check.py` command exited 1 after its five replay controls passed; complete log
`.raven/agentpolicy-grant-owner-gate.log`. It explicitly reports missing
Lean/Odin differential, allocation-failure coverage, worker fixtures, full
model/replay and negative controls. Acceptance remains false.

The next production/consumer work is successful and negative synthetic Claude
and Codex worker fixtures, post-dispatch cancellation and timeout, and full
settlement/accounting coverage, followed by the independent model and command
gates. RC3 handover and usage replay, RC1/RC2/RC4, CLI, GraphQL and restart
consumers remain pending. The applicable P6 close failure at
`p6-plugin-host-catalog.md:325` and its `:1221` correction still require real
teardown and restart evidence. The exact nine replacement IDs, consumers and
unresolved fixtures remain in `design-review.md`; none is accepted here.
The full `mise run test` was not repeated because its PDF test binds a socket,
which conflicts with this turn's no-network constraint; the previous complete
failure is recorded above. Only the command and review gates can accept this
stage.

## Offline Claude consumer retry

Added `worker/integration/fixture_test.odin`, an external consumer of the public
worker API. It uses the existing `vendor/miko/claude/tests/fixture` process,
whose `model` scenario independently checks fixed arguments, environment and
the exact `hello` input. The worker returned `Hello` after one attempt, spent
the grant, charged and published the result with valid usage. This is a package
fixture check, not CLI, GraphQL, restart, or P6 service acceptance. The fixture
binary and scenario directory must be provisioned under `.raven/agentpolicy-fixtures`
(the complete build and test commands are in the checked log). Checked and
optimized runs with vet and memory tracking exited 0: respectively
`.raven/agentpolicy-fixture-retry.log` and
`.raven/agentpolicy-fixture-optimized.log`. The initial scratch setup using the
volume build root failed with permission denied before any test; rerunning with
`ODIN_BUILD_ROOT=/private/tmp/noko-builds` succeeded.

The existing independent `check.py` exited 1, complete log
`.raven/agentpolicy-fixture-gate.log`; its five partial replay controls passed,
but Lean/Odin differential, full allocation-failure coverage, the complete
worker fixture matrix, model/replay and remaining negative controls are open.
Next implement Codex success and negative process cases, post-dispatch timeout
and cancellation, then complete those independent checks. RC3 overflow and
handover, RC1/RC2/RC4 recovery and CLI, GraphQL and restart tests remain pending.
The historical P6 `p6-plugin-host-catalog.md:325` close failure and later
`:1221` correction still need teardown and restart consumer evidence. Exact
replacement IDs, sources, alternatives and unresolved fixtures remain in the
review ledger; no exclusion is inherited. `mise run test` was not run because
its PDF listener conflicts with this turn's no-network instruction. Only the
command and independent review gates can accept this stage; acceptance is false.

## Codex result bound retry

The external worker fixture now exercises a Codex response exceeding the four-byte result bound. The actual Miko process returns `Hello`; the test checks one charged attempt, a spent grant, invalid output and no publication. The checked integration run passed three tests, exit 0, seed 89121763981675, complete log `.raven/agentpolicy-negative-fixture-retry.log`. The initial run used the wrong limit field order and failed admission, exit 1, `.raven/agentpolicy-negative-fixture.log`. The independent command gate remains false: exit 1, `.raven/agentpolicy-negative-fixture-gate.log`; it identifies the Lean/Odin differential, complete allocation-failure coverage, remaining worker fixtures, full model/replay and negative controls as incomplete. No independent review has accepted this increment.

Next: negative transport and post-dispatch cancellation/timeout fixtures, full allocation and differential checks, then complete model/replay and independent command and review gates. This package fixture does not establish CLI, GraphQL or restart coverage. RC3 handover and usage replay, RC1, RC2 and RC4 recovery remain pending. P6 historical `p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown and restart consumer evidence. Source mappings, alternatives, replacement IDs, consumers and unresolved fixtures remain in `design-review.md`; no exclusion is inherited. `mise run test` was not rerun because its PDF test opens a listener, contrary to the no-network instruction. Acceptance remains false.

## Codex closed progress sink retry

The public worker consumer now runs the synthetic Codex process with a progress callback that rejects an event. It asserts the latched Sink_Closed cause, spent grant, charged dispatch, empty output and no committed usage after the driver returns. The debug integration test with vet and bad-memory tracking passed all five tests (exit 0; complete log `.raven/agentpolicy-sink-fixture.log`, seed 89468349853849). This is package fixture evidence only.

The independent command gate exited 1 (complete log `.raven/agentpolicy-sink-gate.log`); acceptance remains false. Remaining work includes Lean/Odin differential, complete allocation-failure coverage, post-dispatch cancellation and timeout and other negative worker fixtures, complete model/replay and negative controls, and independent review. RC3 handover and usage replay and RC1, RC2 and RC4 recovery consumers remain pending. P6 historical `p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown and restart evidence; CLI, GraphQL and restart consumers remain pending. Source paths, alternatives, exact replacement IDs, consumers and unresolved fixture outcomes remain in `design-review.md`; no exclusion is inherited. `mise run test` was not rerun because its PDF listener conflicts with the no-network constraint. Only command and review gates can accept this stage.

## Dispatched revocation fixture — acceptance remains false

The external Codex fixture now revokes authority from the progress callback after
dispatch. It checks the stopped/revoked receipt, spent grant, charged attempt,
empty output and uncommitted usage after the process returns. The same run also
exercised the existing post-dispatch cancellation fixture. The checked package
command exited 0 with seven tests and memory tracking (seed 89818794387683);
complete log `.raven/agentpolicy-revoke-fixture.log`. This is offline package
fixture evidence, not CLI, GraphQL, restart or service coverage.

The independent `check.py` gate exited 1; complete log
`.raven/agentpolicy-revoke-gate.log`. Its replay controls passed, but it reports
Lean/Odin differential, complete allocation-failure coverage, worker fixtures,
full model/replay and remaining negative controls missing. Post-dispatch timeout
and other negative process fixtures also remain open. RC3 handover and usage
replay, RC1, RC2 and RC4 consumer recovery, and P6 teardown and restart remain
pending. The historical P6 close failure at `p6-plugin-host-catalog.md:325` and
correction at `:1221`, source comparisons and exact replacement IDs and their
unresolved consumer fixtures remain in `design-review.md`. No exclusion is
inherited. `mise run test` was not repeated because its PDF test binds a socket,
contrary to the explicit no-network constraint; the previous complete failure is
recorded above. Only the command and independent review gates can accept this
stage.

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

## Post-dispatch deadline fixture (stage remains unaccepted)

The external Codex process fixture now delays completion after delivering an
agent message when its isolated workspace is `codex-timeout`. The public worker
consumer uses a one-second deadline and asserts a Timeout stop, a spent grant,
a charged dispatch and no published output or committed usage. This checks the
real synchronous Miko path after dispatch; it does not prove restart or physical
cleanup under every failure. The fixture requires the private
`.raven/agentpolicy-fixtures/codex-timeout/{home,codex-home}` directories.
The checked integration command passed nine tests with memory tracking, exit 0,
seed 90172303963995; complete log `.raven/agentpolicy-timeout-fixture.log`.

The independent command gate exited 1, complete log
`.raven/agentpolicy-timeout-gate.log`. Its five replay controls passed, while
Lean/Odin differential, complete allocation-failure coverage, remaining worker
fixtures, complete model/replay and negative controls remain open. Independent
review has not accepted this stage. RC3 handover and usage replay, RC1, RC2 and
RC4 recovery, CLI, GraphQL and restart consumer tests remain pending. Historical
P6 close failure `p6-plugin-host-catalog.md:325` and correction `:1221` still
require teardown and restart evidence. Source mappings, alternatives and the
nine exact replacement IDs with their consumers and unresolved fixtures remain
in `design-review.md`; no exclusion is inherited. `mise run test` was not rerun
because its PDF test binds a socket, conflicting with the explicit no-network
constraint. Only command and independent review gates can accept the stage.

## Independent failed-terminal classification (acceptance remains false)

The external Codex failure fixture now requires `Driver_Failed`, no stop cause,
and an unresolved charged outcome after progress, in addition to withholding
output and usage. The integration package passed all 10 tests in checked and
optimized modes, both exit 0; complete logs are
`.raven/agentpolicy-terra-terminal/none.log` and `speed.log`. The independent
gate exited 1, `.raven/agentpolicy-terra-terminal/gate.log`: its replay
controls passed but differential, allocation, worker fixture, full model and
replay, and further negative-control obligations remain open. Independent review
has not accepted the stage. This is package evidence only; RC3 handover and
usage replay, RC1/RC2/RC4 recovery, CLI, GraphQL and restart consumers remain
pending. The P6 historical `p6-plugin-host-catalog.md:325` close failure and
`:1221` correction require teardown and restart evidence. Source alternatives
and exact replacement IDs and unresolved consumer fixtures remain in
`design-review.md`. The full `mise run test` was not rerun because its PDF
listener conflicts with the no-network instruction.

## Failed terminal process fixture (acceptance remains false)

The synthetic Codex app server in `worker/integration/fixture/codex.py` now
returns a failed terminal status after an agent message and usage update when
run in the `codex-failure` fixture workspace. The public worker integration
case checks that the attempt is charged and grant spent, but neither output nor
usage is published. This is an offline package fixture, not a provider call.
The test requires `.raven/agentpolicy-fixtures/codex-failure/{home,codex-home}`.
With checkout-hashed private scratch and memory tracking, the checked test
passed all 10 cases (exit 0, seed 90569463864961; complete log
`.raven/agentpolicy-terminal-test.log`). The first scratch setup failed before
launch because the default build root was not writable; the successful run used
`ODIN_BUILD_ROOT=/private/tmp/noko-builds` and the computed checkout path.

The command gate exited 1, complete log `.raven/agentpolicy-terminal-gate.log`:
its replay controls passed, but Lean/Odin differential, full allocation-failure
coverage, worker fixtures, complete model/replay and further negative controls
remain open. The independent review has not accepted this increment. RC3
handover and usage replay, RC1, RC2 and RC4 recovery and CLI, GraphQL and
restart consumer tests remain pending. The P6 historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still need teardown
and restart evidence. Source comparisons, alternatives, exact replacement IDs,
consumers and unresolved fixtures remain in `design-review.md`; no exclusion
is inherited. The repository-wide `mise run test` was not rerun because its PDF
listener conflicts with this turn's no-network constraint. Only the command and
independent review gates can accept the stage.

## Independent oversized-result classification

The Codex process fixture now asserts the precise `Invalid_Result` verdict,
successful driver and terminal evidence, unresolved charged outcome, and
uncommitted usage. Both checked and optimized integration runs passed all 10
tests (exit 0); the independent gate exited 1. Complete logs and remaining
package and consumer obligations are recorded in `tests.md`. This does not
complete the allocation-failure fixture or accept the stage.

## Result allocation evidence correction (stage remains unaccepted)

Result parsing allocation failure is now a separate settlement fact, classified
at the result-validation stage without replacing the driver's primary error.
The lifecycle test checks retained `.None` driver evidence and precedence of
primary, cleanup and terminal failures. The checked package and worker tests
passed (47 and 10 tests, exit 0, complete log
`.raven/agentpolicy-result-memory-check.log`). The independent command gate
exited 1; complete log `.raven/agentpolicy-result-memory-gate.log`. Its replay
controls passed, but Lean/Odin differential, complete allocation-failure
coverage, worker fixtures, full model/replay and negative controls remain
open. This change does not establish the required end-to-end allocator fixture.

RC3 handover and usage replay, RC1, RC2 and RC4 recovery, and CLI, GraphQL
and restart consumer tests remain pending. The P6 historical close failure at
`p6-plugin-host-catalog.md:325` and correction at `:1221` still require teardown
and restart evidence. Source comparisons, alternatives, exact replacement IDs,
consumers and unresolved fixture outcomes remain in `design-review.md`; no
exclusion is inherited. `mise run test` was not repeated because its PDF test
binds a socket, contrary to the explicit no-network constraint. Only the command
and independent review gates can accept this stage.

## First worker allocation failure (acceptance remains false)

The external Codex fixture now injects failure at the first allocation made
by the public synchronous worker. The observed outcome is Out_Of_Memory,
a spent grant and charged dispatch, with no published text or committed
usage. The checked integration test passed 11 tests with memory tracking
(exit 0, seed 91475456006069; complete log
`.raven/agentpolicy-alloc-retry.log`). This covers only the first allocation,
not every worker allocation or a failure after provider dispatch. The
independent command gate exited 1 (complete log
`.raven/agentpolicy-alloc-gate.log`): Lean/Odin differential, complete
allocation-failure coverage, worker fixtures, full model/replay and further
negative controls remain open. Independent review has not accepted the stage.

Next implement an allocation sweep through actual worker and result paths,
then complete the model and independent differential controls. RC3 handover
and usage replay, RC1, RC2 and RC4 recovery, and CLI, GraphQL and restart
consumer tests remain pending. P6 `p6-plugin-host-catalog.md:325` and its
later correction `:1221` still require teardown and restart evidence. Source
comparisons, alternatives and the exact replacement IDs, consumers and
unresolved fixtures remain in `design-review.md`; no exclusion is inherited.
The repository-wide `mise run test` was not rerun because its PDF test binds
a socket, contrary to this turn's no-network constraint. The prior complete
failure is recorded above. Only the command and review gates can accept the
stage.

## Worker allocation sweep (acceptance remains false)

The Codex text fixture now sweeps each allocation through the first successful
run. An injected failure at allocation 9 previously returned a successful
published result (complete failing log `.raven/agentpolicy-allocation-sweep-retry.log`,
exit 1). The worker now wraps the supplied allocator, latches out-of-memory
at the Miko and result-validation boundary, and refuses publication even if a
driver subsequently reports success. Driver and cleanup failures retain their
existing precedence. The wrapper forwards ownership to the original allocator;
its lifetime covers the synchronous call and no wrapper is retained.

The checked and optimized integration suites each passed 12 tests, exit 0,
with memory tracking: `.raven/agentpolicy-allocation-sweep-fixed.log` and
`.raven/agentpolicy-allocation-speed.log`. This is a Codex text-path sweep,
not complete allocation coverage: Claude, structured output, alternative
protocol frames and allocations outside the supplied allocator remain open.
The independent command gate exited 1, complete log
`.raven/agentpolicy-allocation-gate.log`, citing Lean/Odin differential,
complete allocation coverage, worker fixtures, full model/replay and further
negative controls. Independent review is pending; acceptance remains false.
The next dependency is a structured-output and Claude allocation sweep, then
the differential and complete model/replay gates. RC3 handover and usage replay,
RC1, RC2 and RC4 recovery, and CLI, GraphQL and restart consumers remain
pending. P6 historical `p6-plugin-host-catalog.md:325` and correction `:1221`
still require teardown and restart evidence. Source alternatives and exact
replacement IDs, consumers and unresolved fixtures remain in design-review.md.
The full `mise run test` was not rerun because its PDF listener conflicts with
the explicit no-network instruction. Only command and review gates can accept
this stage.

## Claude and approved-object allocation sweeps (acceptance remains false)

The external worker integration now sweeps injected failures through the first
successful Claude text execution and Codex approved-object execution. The Codex
fixture independently verifies the exact output schema and returns
`{"approved":false}`; the successful result must preserve the present false
value. Failed allocations must not publish output or usage, and each grant is
spent after its charged attempt. These cover allocations made through the supplied
allocator on these specific paths, not all protocol frames or allocation sources.
No production behavior or approved design was changed.

The checked integration suite passed 14 tests with memory tracking, exit 0,
seed 92476071943515, complete log `.raven/agentpolicy-approved-sweep.log`.
The optimized suite passed the same 14 tests, exit 0, seed 92537762486189,
complete log `.raven/agentpolicy-sweep-speed.log`. The earlier Claude-only run
passed 13 tests, exit 0, `.raven/agentpolicy-claude-sweep.log`. The independent
command gate exited 1, complete log `.raven/agentpolicy-sweep-gate.log`: its
five partial replay controls passed but Lean/Odin differential, complete
allocation-failure coverage, worker fixtures, full model/replay and further
negative controls remain open. Independent review has not accepted this stage.

RC3 handover and usage replay, RC1/RC2/RC4 recovery, and CLI, GraphQL and restart
consumer tests remain pending. The P6 historical close failure at
`p6-plugin-host-catalog.md:325` and its later correction at `:1221` require
teardown and restart evidence. Source mappings, alternatives, exact replacement
IDs, consumers and unresolved fixtures remain in `design-review.md`; no exclusion
is inherited. The repository-wide `mise run test` was not rerun because its PDF
listener conflicts with the explicit no-network instruction. Only the command
and independent review gates can accept the stage.

## Invalid structured result fixture (acceptance remains false)

The offline Codex fixture now returns an approved object containing an extra
property. The public worker rejects it as `Invalid_Result` after successful
terminal evidence, spends and charges the grant, and publishes neither output
nor usage. The checked integration suite passed 15 tests with memory tracking
(exit 0, seed 92940223693622, complete log
`.raven/agentpolicy-invalid-approved.log`). This covers one malformed structured
response, not all worker protocol or allocation paths.

The independent gate exited 1 (complete log
`.raven/agentpolicy-invalid-approved-gate.log`): Lean/Odin differential, complete
allocation-failure coverage, worker fixtures, full model/replay and remaining
negative controls remain open. Independent review remains pending. RC3 handover
and usage replay, RC1/RC2/RC4 recovery, CLI, GraphQL and restart consumer tests
remain pending. P6 historical `p6-plugin-host-catalog.md:325` and correction
`:1221` still require teardown and restart evidence. Source alternatives and the
exact replacement IDs, consumers and unresolved fixtures remain in
`design-review.md`; no exclusion is inherited. The repository-wide `mise run
test` was not rerun because its PDF test binds a socket, contrary to this turn's
no-network constraint. Only command and independent review gates can accept this
stage.
## Invalid structured result allocation test (acceptance remains false)

The independent worker test sweeps parser allocations for an invalid approved
object, checking ordinary invalidity without injection and out-of-memory
classification with each injected failure. Both worker modes passed 11 tests;
the command gate still exited 1. Exact logs, limits and pending consumer cases
are recorded in `tests.md`. This does not complete the differential, full
allocation, model/replay, fixture or negative-control gates.


## Receipt authority boundary (acceptance remains false)

The worker clears the internal grant pointer from each returned lifecycle
snapshot, after settlement. The lifecycle retains its owner pointer while the
checked transition runs; the receipt carries evidence without a reference to
 the grant. Tests cover pre-dispatch revocation and a failed dispatched driver.
The checked worker package passed 11 tests, exit 0, seed 93425783528300;
complete log `.raven/agentpolicy-receipt-boundary.log`. This package check does
not establish CLI, GraphQL, restart, or durable publication behavior. The first
scratch attempt failed with permission denied; the completed run used a
checkout-hashed root under `/private/tmp/noko-builds`.

The command gate remains open: Lean/Odin differential, full allocation and
fixture coverage, complete model/replay and negative controls are pending.
RC3 handover and usage replay, RC1, RC2 and RC4, and P6 teardown and restart
checks remain pending. P6's historical close failure is
`p6-plugin-host-catalog.md:325`, corrected later at `:1221`. Source alternatives
and exact replacement IDs, consumers and unresolved fixtures are recorded in
`design-review.md`; no exclusion is inherited. The full suite was not rerun:
its PDF listener conflicts with the explicit no-network constraint. Only the
command and independent review gates can accept this stage.

## Invalid structured result worker allocation sweep (acceptance remains false)

The public Codex worker fixture now injects failures at successive supplied
allocator calls while returning an invalid approved object. Every injected
failure withholds output and usage after a charged, spent grant; the first
uninjected run must report Invalid_Result and also withhold publication. This
extends the parser-only test through the actual Miko worker; it does not cover
other allocation sources or all protocol paths. The checked integration suite
passed 16 tests with memory tracking (exit 0, complete log
`.raven/agentpolicy-invalid-sweep.log`, seed 93882934820953). The initial gate
attempt failed at scratch creation (exit 1, complete log
`.raven/agentpolicy-invalid-sweep-gate.log`); the retry used the checkout-hashed
root under `/private/tmp/noko-builds` and exited 1, complete log
`.raven/agentpolicy-invalid-sweep-gate-retry.log`. The independent gate still
requires Lean/Odin differential, complete allocation and worker fixture coverage,
full model/replay and negative controls; independent review remains pending.
Only those gates can accept the stage.

RC3 handover and usage replay, RC1/RC2/RC4 recovery, CLI, GraphQL and restart
consumer tests remain pending. P6 historical close failure
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart evidence. Source comparisons, alternatives, exact replacement IDs,
consumers and unresolved fixture outcomes remain in `design-review.md`; no
exclusion is inherited. `mise run test` was not rerun because its PDF test
binds a socket, contrary to the no-network instruction.

## Clock callback reentry (acceptance remains false)

The worker package now tests reentry from the first clock callback, after the
outer call has reserved its grant. The nested execution receives Duplicate;
revocation then stops the outer call before dispatch, without charge or
publication. This is a package test of one callback ordering, not a consumer
or concurrency proof. The focused debug worker test with vet and bad-memory
tracking passed 12 tests (exit 0, seed 94316652420160; complete log
`.raven/agentpolicy-reentry-test.log`). The independent command gate exited 1
(complete log `.raven/agentpolicy-reentry-gate.log`): replay controls passed,
but Lean/Odin differential, complete allocation-failure coverage, worker
fixtures, full model/replay and further negative controls remain incomplete.
Independent review is pending; only the command and review gates can accept
this stage. No production operation was added in this increment.

The next dependency is the Lean/Odin differential and the missing full model,
worker fixtures and negative controls described in `tests.md`. RC3 handover and
usage replay, RC1/RC2/RC4 recovery, and CLI, GraphQL and restart consumer tests
remain pending. P6's historical `p6-plugin-host-catalog.md:325` close failure
and later `:1221` correction require teardown and restart evidence. Historical
source paths, alternatives, exact replacement IDs, consumers and unresolved
fixtures remain in `design-review.md`; no exclusion is inherited. The full
`mise run test` was not rerun because its PDF test binds a socket, contrary to
this turn's no-network instruction; the previous complete failure is above.

## Empty subscription measurement (acceptance remains false)

The reviewed accounting contract requires an unavailable assessment when no
measurement exists, while preserving a reported zero. `assessment.odin` now
also applies that rule when a credits object has no present fields: it returns
Unavailable, or Expired when its only window has elapsed. A present zero
balance remains Available. `assessment_test.odin` exercises all three cases.
This is a pure package check, not a provider fetch or downstream consumer test.

With checkout-hashed private scratch, the package's 48 tests passed with vet
and bad-memory tracking in checked mode (exit 0, seed 94734542463451, complete
log `.raven/agentpolicy-assessment-none.log`) and optimized mode (exit 0, seed
94761131476268, complete log `.raven/agentpolicy-assessment-speed.log`). The
independent command gate exited 1 (complete log
`.raven/agentpolicy-assessment-gate.log`): its five partial replay controls
passed, but Lean/Odin differential, complete allocation-failure coverage,
worker fixtures, full model/replay and remaining negative controls are still
open. Independent review is also pending. Acceptance remains false.

RC3 handover and usage replay, RC1/RC2/RC4 recovery, and CLI, GraphQL and
restart consumer tests remain pending. The P6 historical close failure at
`p6-plugin-host-catalog.md:325` and its later correction at `:1221` still
require teardown and restart evidence. The reviewed source mappings,
alternatives, exact replacement IDs, consumers and unresolved fixture outcomes
remain in `design-review.md`; no historical exclusion is accepted here.
`mise run test` was not rerun because its PDF check binds a socket, contrary to
the explicit no-network scope. The next dependency is the complete model and
production replay, followed by the differential and independent gates.

## Independent empty credits boundary check (acceptance remains false)

The independent package test in `assessment_test.odin` verifies that empty
credits do not hide an active window, that an absent balance is not published,
and that Limit_Hit and Unauthorized retain their reviewed precedence. Checked
and optimized package runs each passed 49 tests (exit 0; complete logs
`.raven/agentpolicy-terra-assessment/none.log` and `speed.log` in that same
folder). The independent command gate exited 1 (complete log
`.raven/agentpolicy-terra-assessment/gate.log`); differential testing, full
allocation and fixture coverage, model/replay and further controls are still
missing. Independent review is pending. Only command and review gates accept
this stage. RC3 handover and usage replay, RC1/RC2/RC4 recovery, CLI, GraphQL
and restart consumers remain pending. P6 historical close failure
`p6-plugin-host-catalog.md:325` and correction `:1221` need teardown and restart
evidence. The source alternatives, replacement IDs and unresolved consumers
remain in `design-review.md`. The full suite was not rerun because its PDF
check opens a listener, contrary to the explicit no-network scope.

## Independent cancellation sampling check (acceptance remains false)

The worker test now checks cancellation before a clock callback and cancellation
raised during a callback returning an expired time. Both checked and optimized
worker suites passed 14 tests; the independent command gate exited 1. Complete
logs, scope, pending RC and P6 consumer checks, and the initial corrected test
build failure are recorded in `tests.md`. The differential, full allocation and
fixture coverage, model/replay, negative controls and independent review remain
open. Only the command and review gates can accept the stage.

## Flag sampling before clock callback (acceptance remains false)

The worker now samples revocation and cancellation before invoking the clock
callback, and samples the flags again with the deadline after the callback.
The first latched cause remains authoritative. The focused worker test covers
simultaneously set flags and an expired clock: revocation wins, the callback is
not invoked, and the grant is spent without dispatch or publication. This is a
package test, not a concurrent or recovery proof.

Checked and optimized worker tests passed 13 tests each (exit 0; complete logs
`.raven/agentpolicy-flags-retry.log` and `.raven/agentpolicy-flags-speed.log`).
The first checked build failed due to a local redeclaration (exit 1; complete
log `.raven/agentpolicy-flags-test.log`); it was corrected before the retry.
The command gate exited 1 (complete log `.raven/agentpolicy-flags-gate.log`):
Lean/Odin differential, complete allocation and worker fixtures, full model and
replay, and remaining negative controls are unfinished. Independent review is
pending. Only command and review gates can accept the stage.

RC1, RC2 and RC4 recovery and RC3 handover/usage replay remain pending consumer
coverage. CLI, GraphQL and restart coverage remain pending. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still need teardown and
restart evidence. Prior source mappings, alternatives, exact replacement IDs,
consumers and unresolved fixture outcomes remain in `design-review.md`; no
exclusion is inherited. `mise run test` was not run because its PDF test opens
a listener and the turn prohibits network use. The next dependency is the full
production transition model and replay, then differential and independent gates.

## Initial clock admission check (acceptance remains false)

The worker now samples the sticky revocation and cancellation flags after
reservation and before the initial clock callback. Revocation has priority;
a stopped grant is spent without dispatch. `worker_preexisting_revocation_skips_initial_clock`
exercises the public execution path and checks zero clock calls and zero charge.
This is a package check, not a recovery or concurrency proof.

Checked worker and policy tests exited 0 (16 and 50 tests; complete logs
`.raven/agentpolicy-initial-clock-worker.log` and
`.raven/agentpolicy-initial-clock-policy.log`). The independent command gate
exited 1 (complete log `.raven/agentpolicy-initial-clock-gate.log`): the
Lean/Odin differential, complete allocation failure coverage, worker fixtures,
full model/replay and remaining negative controls are unfinished. Independent
review is pending. Only command and review gates can accept this stage.
The configured build root rejected scratch creation; the checks used a
checkout-hashed directory under `/private/tmp/noko-builds` instead.

RC3 handover and usage replay, RC1/RC2/RC4 recovery, and CLI, GraphQL and
restart consumers remain pending. P6 historical `p6-plugin-host-catalog.md:325`
and correction `:1221` require teardown and restart evidence. The source
mappings, alternatives, exact replacement IDs and unresolved fixtures remain
in `design-review.md`; no exclusion is inherited. `mise run test` remains
unrun in this increment because its PDF test opens a listener, outside the
explicit no-network scope. Next: complete the production model and replay,
Lean/Odin differential and worker fixture coverage without changing the gate.

## Request substitution retry (acceptance remains false)

`worker_substituted_request_preserves_original_grant` exercises the public worker with a separately valid request and matching policy whose prompt differs from the issued grant. It observes stale admission, no clock callback or receipt, unchanged control and fresh grant; the original request then consumes the grant on pre-existing cancellation without dispatch. This is package evidence, not a recovery or service test. The checked worker suite exited 0 and the independent command gate exited 1; complete combined log `.raven/agentpolicy-substitution-test.log`. The gate reports missing Lean/Odin differential, complete allocation-failure coverage, worker fixtures, full model/replay and remaining negative controls. Independent review remains pending. Only the command and review gates can accept this stage.

The source mapping, alternatives, nine exact provider replacement IDs, consumers and unresolved fixtures are retained in `design-review.md` (ledger cross-checks); no exclusion is inherited. RC3 handover/usage replay and RC1, RC2 and RC4 recovery remain pending consumers, as do CLI, GraphQL and restart tests. P6 historical `p6-plugin-host-catalog.md:325` and its later correction `:1221` still require teardown and restart evidence. `mise run test` was not run: its PDF check binds a listener, outside the explicitly prohibited network scope. The next dependency remains the complete production transition model and replay, followed by differential and independent gates.
## Independent worker limit substitution (acceptance remains false)

The worker now has an independent test of all four altered limit fields. Each
valid narrower limit is rejected without changing grant or control, and the
original authority remains usable. Both worker modes passed 19 tests; the
independent command gate exited 1. Complete logs and the remaining RC and P6
consumer gaps are recorded in `tests.md`. The differential, complete model,
replay and fixture coverage and independent review remain open. No gate was
changed, and this package test does not establish CLI, GraphQL or restart
coverage.

## Independent revocation during progress (acceptance remains false)

The worker callback test checks that revocation raised by the progress sink
is sampled before accepting further progress and prevents publication after
settlement. Both worker modes passed 22 tests; the independent command gate
exited 1. Complete logs, the incomplete first wrapper, and pending RC and P6
consumer checks are recorded in `tests.md`. Differential, full allocation and
fixture coverage, model/replay, negative controls and independent review remain
open. Only the command and review gates can accept the stage.


## Progress limit replay increment (acceptance remains false)

The partial lifecycle model and production replay now track accepted event count
and bytes, including a full-cap event, stale event and a subsequent event that
exceeds the stream cap. The independent control's original trace shape remains
accepted. This is package transition evidence, not worker, recovery or service
coverage. The Rust Quint backend passed eight directed runs and generated 1,000
safe traces (seed 12345); the freshly built production replay accepted all 1,000,
and the checked package passed 51 tests. Complete log
`.raven/agentpolicy-event-model/retry.log` exited 0. The initial combined run
exited 1 at replay because its pre-existing runner did not decode the extended
trace; complete log `.raven/agentpolicy-event-model/check.log`. The unchanged
independent gate's replay controls passed but the gate exited 1, complete log
`.raven/agentpolicy-event-model/gate.log`: Lean/Odin differential, complete
allocation failure and worker fixture coverage, full model/replay and negative
controls remain open. Independent review is pending. Only command and review
gates can accept the stage.

RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain pending
consumer tests, as do CLI, GraphQL and restart coverage. P6 historical close
failure `p6-plugin-host-catalog.md:325` and later correction `:1221` require
teardown and restart evidence. Source paths, alternatives, exact replacement
IDs, consumers and unresolved fixtures remain in `design-review.md`; no
exclusion is inherited. `mise run test` was not run because its PDF test binds
a listener, contrary to the explicit no-network scope. Next implement the
remaining model and replay decisions, differential and worker fixtures without
altering the independent gate.
## Independent unknown terminal receipt and reuse (acceptance remains false)

The offline Codex fixture additionally verifies cleared borrowed authority in
the receipt and rejection of reuse of the spent grant without further progress
or publication. Checked and optimized integration runs each passed 17 tests;
the independent command gate exited 1. Complete logs, scope and pending RC and
P6 consumer tests are recorded in `tests.md`. Differential, complete allocation
and fixture coverage, full model/replay, further controls and independent
review remain open. Only the command and review gates can accept the stage.


## Independent malformed usage receipt check (acceptance remains false)

The production worker integration test now verifies that malformed usage leaves
its entire receipt usage value zero. Checked and optimized fixture suites passed
18 tests each; the independent command gate exited 1. Complete logs and pending
RC and P6 consumer coverage are recorded in `tests.md`. The Lean/Odin
differential, complete allocation and fixture coverage, full model/replay,
negative controls and independent review remain open. Only the command and
review gates can accept the stage.
## Independent malformed usage allocation receipt (acceptance remains false)

The malformed Codex usage allocation sweep now asserts that the entire
published receipt usage stays zero on each injected failure. Both integration
modes passed 19 tests. The unchanged independent gate exited 1 before the final
test-only assertion adjustment; it does not run the fixture. Complete logs,
the initial failed assertions, and pending RC and P6 consumers are recorded in
`tests.md`. Differential, complete allocation and fixture coverage, full
model/replay, negative controls and independent review remain open. Only the
command and review gates can accept the stage.

## Unknown terminal allocation reuse (acceptance remains false)

The independent fixture sweep now checks rejection of spent-grant reuse for
every injected allocation failure and the uninjected unknown-terminal result.
Both integration modes passed 20 tests; the unchanged command gate exited 1.
Exact logs, scope, and pending RC and P6 consumer checks are in `tests.md`.
Differential, full allocation and fixture coverage, model/replay, negative
controls and independent review remain open. Only the command and review
gates can accept this stage.


## Settlement accounting replay increment (acceptance remains false)

The partial Quint lifecycle and production replay now compare committed usage
and unresolved outcomes, including reported usage and an uncertain successful
return. Ten directed Rust-backend runs passed; 1,000 seeded traces (12345)
were replayed against the newly built production consumer with no divergence.
The model still abstracts admission, control, the remaining settlement facts,
and worker behavior; it is not full contract coverage. Complete logs:
`.raven/agentpolicy-accounting-replay.log` (model checks and directed runs exit
0; wrapper exits 1 because it selected an older replay binary), and
`.raven/agentpolicy-accounting-final.log` (fresh build and replay exit 0;
independent command gate exit 1). The initial legacy decode failure and its
correction are retained in `.raven/agentpolicy-accounting-retry.log` and the
final log. Independent replay negative controls now pass, but the unchanged
gate still reports missing Lean/Odin differential, allocation failure and
worker fixtures, full model/replay and further negative controls. Review is
pending. Only command and review gates can accept the stage.

RC3 prompt overflow and usage recovery remain pending end-to-end consumers;
RC1, RC2 and RC4, CLI, GraphQL and restart checks remain pending. P6 plugin
close failure at `p6-plugin-host-catalog.md:325` and later correction at
`:1221` still require teardown and restart evidence. Source comparisons,
replacement IDs, fixtures and unresolved outcomes remain in the prior ledger
in `design-review.md`; no exclusion is inherited. `mise run test` was not run
because the integrated PDF test binds a listener and this task explicitly
prohibits network. Next complete the model and replay, differential and fixture
coverage without changing independent gates.

## Stale permission and sink replay controls (acceptance remains false)

Independent production replay traces check that stale permission-denial and
closed-sink events leave a dispatched lifecycle unchanged and do not prevent a
valid owner from settling. Pristine and restored traces passed; a changed stop
observation failed at the intended step and field for each. The control wrapper
exited 0 and the unchanged command gate exited 1; complete logs are in
`.raven/agentpolicy-terra-stale-permission/`. These are trace controls, not
production mutations or full coverage. Details, RC1–RC4, P6 and pending CLI,
GraphQL and restart consumers are in `tests.md`; source and replacement mapping
is retained in `design-review.md`. Differential, allocation, fixture, model,
replay and independent review gaps remain open. No gate accepted this stage.

## Permission and sink lifecycle replay increment (acceptance remains false)

The partial Quint model and production replay now include permission denial and a closed progress sink. The former stops before counting the event; the latter counts the accepted event before stopping. Directed model runs and independently constructed traces exercise settlement without publication. Twelve Rust-backend directed runs, 51 checked package tests and the replay build exited 0 in `.raven/agentpolicy-permission-replay.log`; both directed production traces exited 0 in `.raven/agentpolicy-permission-gate.log`. The unchanged command gate exited 1 in that log: Lean/Odin differential, complete allocation failure and worker fixture coverage, full model/replay and negative controls remain incomplete. Independent review remains pending. Only the command and review gates can accept this stage.

The configured build root denied scratch creation; a checkout-hashed root under `/private/tmp/noko-builds` was used. RC3 handover and usage recovery and RC1, RC2 and RC4 recovery remain pending consumer tests, as do CLI, GraphQL and restart coverage. P6 historical `p6-plugin-host-catalog.md:325` and correction `:1221` require teardown and restart evidence. Source paths, alternatives, exact replacement IDs, consumers and unresolved fixtures remain in `design-review.md`; no exclusion is inherited. The package checks do not establish these consumers. `mise run test` was not run because the PDF test binds a listener, outside the explicit no-network scope. Next complete the production model and replay, differential and worker fixtures without changing the gate.

## Text allocation sweep spent-grant reuse (acceptance remains false)

The Claude and Codex text fixture allocation sweeps now check that a spent
grant rejects reuse without charging or publishing. Both checked and optimized
integration suites passed 21 tests; the unchanged command gate exited 1. Complete
logs and RC, P6 and pending consumer coverage are recorded in `tests.md`.
Differential, full allocation and fixture coverage, model/replay, negative
controls and independent review remain open. Only the command and review gates
can accept this stage.

## Settlement replay increment (acceptance remains false)

The partial lifecycle model and production replay now cover invalid usage and
cleanup failure after dispatch. Both spend the grant, leave publication and
usage uncommitted, and mark the charged outcome unresolved. Fourteen directed
Rust-backend model runs, the replay build, and 51 package tests exited 0 in
`.raven/agentpolicy-terra-settlement/check.log`. Two independently constructed
production replay traces exited 0 in `.raven/agentpolicy-terra-settlement/replay.log`.
The first gate invocation in the check log exited 1 because the configured
build root denied scratch creation. The rerun using the checkout-hashed root
under `/private/tmp/noko-builds` exited 1 in
`.raven/agentpolicy-terra-settlement/gate.log`: the unchanged gate identifies
Lean/Odin differential, complete allocation failure and worker fixture coverage,
full model/replay and remaining negative controls as incomplete. Independent
review remains pending. Only the command and review gates can accept the stage.

This is package transition evidence, not proof of the worker or consumers.
RC3 handover and usage recovery and RC1, RC2 and RC4 recovery remain pending;
CLI, GraphQL and restart tests remain pending. P6 historical close failure
`p6-plugin-host-catalog.md:325` and later correction `:1221` require teardown
and restart evidence. Source paths, alternatives, replacement IDs, consumers
and unresolved fixtures remain in `design-review.md`; no exclusion is inherited.
`mise run test` was not run because its PDF test binds a listener, contrary to
the explicit no-network instruction. Next complete the production model and
replay, differential and worker fixtures without changing the independent gate.

## Independent settlement observation controls (acceptance remains false)

The independent `tests/settlement_controls.py` checks pristine, changed
observation and restored traces for publication, usage, unresolved status and
spending after invalid usage and cleanup failure. All eight controls passed
(exit 0, `.raven/agentpolicy-terra-settlement-controls/check.log`). These
mutate trace expectations, not production source. The unchanged command gate
exited 1 (`.raven/agentpolicy-terra-settlement-controls/gate.log`); differential,
complete allocation and fixture coverage, full model/replay and further controls
remain open, as does independent review. RC and P6 consumer gaps and source and
replacement references are retained in `tests.md` and `design-review.md`.
The full suite was not run because its PDF test binds a listener, outside the
explicit no-network scope. Only command and review gates can accept the stage.

## Terminal evidence replay increment (acceptance remains false)

The partial lifecycle model and production replay now exercise refusal,
truncation and absent terminal evidence. Each consumes the grant and marks a
charged outcome unresolved without publication. The reviewed design requires
explicit `end_turn` evidence; these cases do not alter the design or proofs.
Quint check and all 17 directed Rust-backend runs exited 0. The seeded model
found no violation in 1,000 traces, but its wrapper exited 1 when it selected a
stale replay executable. Rebuilding the production replay and running those
same 1,000 traces exited 0. Complete logs are
`.raven/agentpolicy-terminal-evidence-check.log` and
`.raven/agentpolicy-terminal-evidence-replay.log`. The unchanged independent
command gate exited 1: Lean/Odin differential, complete allocation-failure
coverage, worker fixtures, full model/replay and remaining negative controls
remain open. Independent review remains pending; only command and review gates
can accept the stage.

This is package transition evidence, not CLI, GraphQL or restart coverage.
RC1–RC4 consumer recovery checks, including RC3 handover and usage recovery,
remain pending. P6 historical close failure `p6-plugin-host-catalog.md:325`
and correction `:1221` still require teardown and restart evidence. Source
comparisons, replacement IDs, consumers and unresolved fixtures remain in
`design-review.md`; no exclusion is inherited. The full `mise run test` was
not run because its PDF test binds a listener, contrary to the explicit
no-network scope. Next complete the differential, fixture and model coverage
without changing the gate.
## Stale control sample (acceptance remains false)

The production control regression `control_stale_sample_cannot_latch_cancellation`
checks that a stale serial cannot latch a pending cancellation or advance the
deadline, and that the true owner then observes cancellation at the exact
deadline. Checked and optimized package tests each passed 53 tests, exit 0;
complete logs are `.raven/agentpolicy-terra-stale-control/test-none.log` and
`.raven/agentpolicy-terra-stale-control/test-speed.log`. The unchanged independent
gate exited 1 in `.raven/agentpolicy-terra-stale-control/gate.log`: replay
controls passed, but differential, allocation, fixtures, full model/replay and
negative controls remain incomplete. Independent review remains pending.

The design requires identity rejection before state changes and cancellation
before expiry (`design.md`, control sampling). Historical routing alternatives
are in `.raven/durable/evidence.6pu_ekhj/noko/impl-plans/active/p2-02-routing-policy.md`
and `.raven/durable/evidence.6pu_ekhj/riela/design-docs/specs/design-open-model-provider-routing.md`;
the latter is superseded. Riela's `impl-plans/process-admission-deadline.md`
requires expired or cancelled work to stop before spawn. This test checks a
package decision only. The exact replacement IDs, consumers and unresolved
fixtures remain in `design-review.md`, including excluded ID
`vemna-feature:agent-gateway.md:15. Tests (\`Tests\`)`; its provider fixture
and end-to-end consumer remain incomplete, and no exclusion is inherited.
RC1–RC4 recovery, including RC3 usage and handover, and CLI, GraphQL and restart
tests remain pending. P6 `p6-plugin-host-catalog.md:325` and its later `:1221`
correction still require teardown and restart evidence. The reviewed proof and
gates were not changed. The full `mise run test` was not run because its PDF
test opens a listener, outside the explicit no-network scope. Next complete
the differential, fixture and model coverage before independent acceptance.


## Tool-use terminal replay increment (acceptance remains false)

The partial lifecycle model and production replay now exercise a tool-use stop:
a charged return spends the grant, remains unresolved and does not publish.
This implements the reviewed explicit terminal-evidence decision in replay; it
does not establish the full worker contract. Quint check and all 18 directed
Rust-backend runs exited 0, and the replay build exited 0. The directed replay
fixture exited 0. The unchanged independent command gate exited 1 because the
Lean/Odin differential, complete allocation-failure and worker fixture coverage,
full model/replay and remaining negative controls are incomplete. Complete logs:
`.raven/agentpolicy-tool-stop/check.log` and `.raven/agentpolicy-tool-stop/replay.log`.
Independent review remains pending; only command and review gates can accept the
stage. The first replay wrapper encountered zsh's read-only `status` variable;
the recorded rerun completed successfully.

RC3 prompt-overflow and usage recovery, RC1, RC2 and RC4 remain pending consumer
checks. CLI, GraphQL and restart coverage is also pending; these package checks
are not consumer evidence. P6 historical `p6-plugin-host-catalog.md:325` and its
later correction at `:1221` still require teardown and restart evidence. The
source paths, replacement decisions, exact excluded IDs, consumers and unresolved
fixtures remain in `design-review.md`; no exclusion is inherited. Full `mise run
test` was not run because its PDF test binds a listener, outside the explicit
no-network scope. Continue with the differential, worker fixtures and complete
model/replay without changing gates or reviewed proofs.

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

## Escaped duplicate structured output fixture (acceptance remains false)

The offline Codex worker fixture returns an object with `approved` and the
escaped equivalent `\u0061pproved`. The production consumer rejects it as
Invalid_Result after explicit end-turn evidence, spends the grant, and commits
neither output nor usage. The checked integration suite passed 22 tests,
exit 0, in `.raven/agentpolicy-duplicate-fixture.log`. The unchanged command
gate exited 1 in `.raven/agentpolicy-duplicate-gate.log`: Lean/Odin
differential, complete allocation-failure and worker fixture coverage, full
model/replay and remaining negative controls are incomplete. Independent
review is pending; only command and review gates can accept the stage.

This package fixture does not establish RC1–RC4 recovery, including RC3
handover and usage recovery, or CLI, GraphQL and restart coverage. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart evidence. Source alternatives, replacement decisions, exact excluded
IDs and unresolved consumers remain in `design-review.md`, including
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)`; its provider fixture and
consumer remain incomplete. No exclusion is inherited. The full `mise run test`
was not run because its PDF test opens a listener, outside the no-network scope.
Continue with the differential, remaining worker fixtures and complete model and
replay; preserve the reviewed design, proofs and independent gates.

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
## Worker helper visibility (Terra; acceptance remains false)

The reviewed design keeps callback, clock, allocation and result-validation
helpers private to the worker. These declarations are now package-private;
the public synchronous worker consumer remains the execution entry point.
The worker tests passed 22 cases and its offline integration consumer passed
23 cases (both exit 0). The unchanged independent command gate exited 1:
Lean/Odin differential, complete allocation-failure and worker fixture
coverage, full model/replay and remaining negative controls are incomplete.
The complete commands, output and exit statuses are in
`.raven/agentpolicy-private-helpers.log`. Independent review remains pending;
only the command and review gates can accept the stage.

The historical routing alternatives, source paths, replacement decisions and
excluded IDs remain recorded in `design-review.md`. In particular,
`vemna-feature:agent-gateway.md:15. Tests (\`Tests\`)` still needs its provider
fixture and end-to-end consumer; no exclusion is inherited. These package tests
do not establish RC1–RC4 recovery, including RC3 handover and usage, or CLI,
GraphQL and restart behavior. P6 `p6-plugin-host-catalog.md:325` and its later
correction at `:1221` still require teardown and restart evidence. The full
`mise run test` was not run because its PDF test binds a listener, outside the
requested no-network scope. Continue the differential, fixtures and model/replay
without changing the reviewed design, proofs or independent gate.

## Independent helper-visibility verification (Terra)

The current worker passed 22 tests in both checked and optimized modes, and
the offline worker integration passed 23 tests in each mode, all with vet and
bad-memory tracking, exit 0. Complete logs are under
`.raven/agentpolicy-terra-current-private/` as `worker-none.log`,
`worker-speed.log`, `worker-integration-none.log`, and
`worker-integration-speed.log`. No production or test code changed in this
verification. The unchanged independent `check.py` exited 1, with its replay
observation controls passing but Lean/Odin differential, complete allocation
and fixture coverage, full model/replay, and negative controls still open;
complete log `.raven/agentpolicy-terra-current-private/gate.log`. Independent
review remains pending, and only command and review gates can accept the stage.

The Rust vendor inventory in the durable `noko/crates/ai-agents/noko-ai-agents/
src/core/vendor.rs` and historical `noko/impl-plans/active/p6-acp-agents-typed-
providers.md` distinguish catalog and typed transports; Riela's durable
`riela/design-docs/specs/design-open-model-provider-routing.md` and
`riela/Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` preserve explicit
routing. The reviewed replacement uses the closed Miko switch, with unsupported
transports rejected. Alternatives and excluded IDs remain in `design-review.md`;
in particular `vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still needs
its provider fixture and end-to-end consumer. No exclusion is inherited.
These package checks do not establish RC1–RC4 recovery, including RC3 handover
and usage replay, or CLI, GraphQL, and restart coverage. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart consumer evidence. The assessment/proof discrepancy remains open.
The full `mise run test` was not run because its PDF check opens a listener,
outside the explicit no-network scope.

## Claude result bound fixture (Terra; acceptance remains false)

The offline Claude process fixture now checks a five-byte result against a
four-byte result cap through the production worker. It returns Invalid_Result,
spends the charged grant, marks the attempt unresolved and publishes neither
text nor usage. The checked integration suite passed 24 tests, exit 0, complete
log `.raven/agentpolicy-terra-claude-limit.log`. The unchanged independent
command gate exited 1, complete log `.raven/agentpolicy-terra-claude-limit-gate.log`:
Lean/Odin differential, complete allocation failures, worker fixtures, full
model/replay and remaining negative controls are incomplete. Independent review
is pending; only the command and review gates can accept the stage. The default
scratch root rejected creation with EPERM; the test used the checkout-hashed
root under `/private/tmp` instead. Full `mise run test` remains unrun because its
PDF test binds a listener, outside this stage's explicit no-network scope.

The reviewed alternatives and Rust vendor inventory remain in `design.md` and
`design-review.md`, comparing the durable Noko `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`
and `impl-plans/active/p6-acp-agents-typed-providers.md` with Riela
`design-docs/specs/design-open-model-provider-routing.md` and
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift`. The selected closed Miko
switch rejects unsupported routes. The excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`
still needs a provider fixture and end-to-end consumer; no exclusion is inherited.
This package test does not establish RC1–RC4, including RC3 handover and usage
recovery. CLI, GraphQL and restart coverage remains pending. P6 historical
`p6-plugin-host-catalog.md:325` and later correction `:1221` require teardown
and restart evidence. The Lean assessment and production behavior differ for
empty credits, source Limit_Hit without active windows, and zero remaining in
an active window; retain both reviewed inputs until a correction is reviewed.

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

## Claude exact result boundary (Terra; acceptance remains false)

The public worker now has an offline Claude fixture for a five-byte result at
an exact five-byte result cap. It checks successful publication, a single
charged attempt and a spent grant. The adjacent four-byte-cap fixture checks
rejection of the same response. The checked integration suite passed 26 tests,
exit 0, complete log `.raven/agentpolicy-terra-claude-boundary.log`. The
unchanged independent command gate exited 1, complete log
`.raven/agentpolicy-terra-claude-boundary-gate.log`: Lean/Odin differential,
complete allocation-failure coverage, worker fixtures, full model/replay and
remaining negative controls remain incomplete. Independent review is pending;
only the command and review gates can accept the stage. The reviewed Lean
assessment and production behavior still disagree for empty credits, source
Limit_Hit without active windows, and zero remaining in an active window;
resolve this discrepancy through review before a differential can be accepted.

The source inventory, alternatives, replacement decisions and excluded IDs are
recorded in `design-review.md`: the durable Noko vendor inventory and typed
provider plan are compared with Riela's open-model routing design and
AgentGatewayNodeAdapter. The chosen closed Miko switch rejects unsupported
transports. Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`
still requires its provider fixture and end-to-end consumer; no exclusion is
inherited. This package fixture does not establish RC1–RC4 recovery, including
RC3 usage and handover; CLI, GraphQL and restart consumer tests remain pending.
P6 historical `p6-plugin-host-catalog.md:325` and later correction `:1221`
still require teardown and restart evidence. Full `mise run test` was not run:
its PDF test binds a listener, conflicting with this stage's no-network scope.

## Claude exact-limit allocation sweep (Terra; stage remains open)

The offline Claude production-worker fixture now sweeps allocation failures with
its five-byte result at the exact five-byte cap. Injected failures withhold text
and usage, leave the charged attempt unresolved and spend the grant; reuse is
rejected. The uninjected execution publishes `Hello` and commits usage. Checked
and optimized integration runs each passed 27 tests, exit 0, with complete logs
`.raven/agentpolicy-terra-exact-sweep-none.log` and
`.raven/agentpolicy-terra-exact-sweep-speed.log`. The first independent gate
attempt failed before checks because its default scratch directory was denied
(exit 1, `.raven/agentpolicy-terra-exact-sweep-gate.log`). With the
checkout-hashed scratch root under `/private/tmp`, the gate ran and exited 1
(`.raven/agentpolicy-terra-exact-sweep-gate-retry.log`): replay controls passed,
but differential testing, complete allocation and worker fixtures, full model
and replay, and negative controls remain incomplete. Independent review remains
pending; acceptance is false. The reviewed Lean/assessment discrepancies remain
unresolved. `mise run test` was not run because its PDF test opens a listener,
contrary to the no-network scope.

The Rust vendor inventory and typed-provider plan and Riela routing design and
AgentGateway adapter, with alternatives and the closed Miko replacement, are
mapped in `design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15.
Tests (`Tests`)` still needs its provider fixture and end-to-end consumer. This
package test does not establish RC1–RC4 recovery, including RC3 usage and
handover, or CLI, GraphQL and restart coverage. P6 historical
`p6-plugin-host-catalog.md:325` and later correction `:1221` still require
teardown and restart consumer evidence.

## Codex oversized result allocation sweep (Terra; stage remains open)

The offline Codex production worker now sweeps allocator failures with a
five-byte response and a four-byte result cap. Each injected failure leaves the
charged attempt unresolved, withholds output and usage, spends the grant and
rejects reuse. The uninjected result is Invalid_Result with the same publication
and reuse guarantees. Checked and optimized integration suites each passed 28
tests, exit 0: `.raven/agentpolicy-terra-codex-oversize-sweep.log` and
`.raven/agentpolicy-terra-codex-oversize-speed.log`. The unchanged independent
command gate exited 1: `.raven/agentpolicy-terra-codex-oversize-gate.log`.
It still identifies the Lean/Odin differential, complete allocation and worker
fixtures, full model/replay and negative controls as incomplete. Independent
review and acceptance remain pending. The assessment/proof discrepancies remain
open for review. Full `mise run test` was not run because its PDF test opens a
listener, outside this stage's explicit no-network scope.

This is package fixture evidence; RC1–RC4 recovery, including RC3 usage and
handover, and CLI, GraphQL and restart consumer tests remain pending. P6's
historical `p6-plugin-host-catalog.md:325` and later correction `:1221` still
require teardown and restart evidence. The durable Noko vendor inventory and
typed-provider plan and Riela routing design and AgentGateway adapter, their
alternatives and the closed Miko replacement are mapped in `design-review.md`.
Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still needs its
provider fixture and end-to-end consumer; no exclusion is inherited. Only the
command and review gates can accept the stage.

## Maximum usage counters (Terra; acceptance remains false)

The package usage regression now checks every token and context counter at
`u64` maximum and verifies that absent fields are cleared even when the input
storage contains maximum values. The checked package suite passed 57 tests,
exit 0, seed 114917304228593, complete log
`.raven/agentpolicy-terra-max-usage.log`. The unchanged independent gate exited
1, complete log `.raven/agentpolicy-terra-max-usage-gate.log`; its replay
controls passed but it reports the Lean/Odin differential, complete allocation
and worker fixtures, full model/replay and remaining negative controls missing.
The assessment/proof discrepancy remains open for independent review. Only the
command and review gates can accept this stage.

This is package evidence, not RC1–RC4 recovery (including RC3 usage and
handover) or CLI, GraphQL and restart consumer coverage. P6's historical
`p6-plugin-host-catalog.md:325` failure and correction at `:1221` still require
teardown and restart evidence. The durable Noko vendor and typed-provider
sources, Riela routing and gateway sources, alternatives and replacement
choices are mapped in `design-review.md`. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still needs its provider
fixture and end-to-end consumer; no exclusion is inherited. `mise run test` was
not run because its PDF check opens a listener, contrary to the no-network
constraint.

## Window-order regression (Terra; acceptance remains false)

The assessment test now checks all six orders of an expired exhausted window
and two live windows, verifying the live minimum and observation order. Both
Odin modes passed 58 tests (exit 0); the independent gate exited 1. Exact logs,
remaining verification and consumer obligations are in `tests.md` under
Window-order regression. The reviewed design and proofs remain unchanged.

## Worker transition evaluation with assertions disabled (Terra; acceptance false)

The worker now evaluates control start, dispatch, and grant settlement before
asserting their results. This keeps state transitions explicit even in builds
that disable assertions. The optimized offline worker integration suite with
`-disable-assert`, vet and memory tracking passed 28 tests (exit 0; complete log
`.raven/agentpolicy-terra-assert-worker.log`). The unchanged independent gate
exited 1 (`.raven/agentpolicy-terra-assert-gate.log`): its replay observation
controls passed, but Lean/Odin differential, complete allocation-failure and
worker fixture coverage, full model/replay and further negative controls remain
open. Independent review remains pending; neither this fixture nor the reviewed
proof accepts the stage. The three assessment behaviors described as discrepant
in older notes are now implemented and covered by the fresh-table tests; an
independent differential remains outstanding.

The source paths, 14-vendor inventory, Riela adapter comparison, alternatives,
exact replacement IDs, consumers and fixtures are recorded in `design-review.md`;
no historical exclusion is inherited. The excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still needs its provider fixture and end-to-end consumer. RC3 handover and usage replay and RC1, RC2 and RC4 recovery remain
pending, as do CLI, GraphQL and restart coverage. The P6 historical close failure
at `p6-plugin-host-catalog.md:325` and correction at `:1221` require teardown and
restart evidence. The full `mise run test` was not run because its PDF check
opens a listener, prohibited by the explicit no-network constraint.
# Terra retry: ticket substitution

The package test `control_rejects_each_ticket_substitution` changes each of the
six attempt fields and the serial independently while cancellation is pending.
Each stale sample is rejected without advancing the clock or latching a stop;
the correct ticket then observes cancellation. This exercises the reviewed
authority and stop invariants in `design.md`; it does not establish recovery
across process loss (RC1–RC4) or CLI, GraphQL, and restart consumer behavior.

Checked package suite: 60 tests, exit 0,
`.raven/agentpolicy-terra-ticket/test.log`. Independent `check.py`: exit 1,
`.raven/agentpolicy-terra-ticket/gate.log`; replay controls passed, while the
Lean/Odin differential, complete allocation-failure and worker fixture coverage,
full model/replay and remaining negative controls remain open. Independent review
and the downstream consumer gates remain pending; this stage is not accepted.
The full `mise run test` is not run because its PDF test opens a listener and
the current instruction forbids network use.

## Settlement borrow lifetime (Terra; acceptance false)

Settlement now clears the lifecycle's grant and control owner pointers after
the grant is spent. The package regression starts a real control, settles the
run, checks both pointers are cleared and checks repeated settlement is inert.
The checked package test passed (60 tests, exit 0), complete log
`.raven/agentpolicy-settlement-borrow-final.log`. The unchanged independent
command gate exited 1 in `.raven/agentpolicy-settlement-gate.log`; replay
controls passed, but the Lean/Odin differential, complete allocation-failure
coverage, worker fixtures, full model/replay and remaining negative controls
remain open. The gate preceded the final test-only refinement. Independent
review remains pending; only the command and review gates accept this stage.

The source paths, alternatives, 14 vendor inventory and replacement decisions
are recorded in `design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15.
Tests (`Tests`)` still requires its provider fixture and end-to-end consumer;
no exclusion is inherited. RC1–RC4, including RC3 usage and handover, and
CLI, GraphQL and restart coverage remain pending consumer tests. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` require teardown and
restart evidence. The full `mise run test` was not run because its PDF test
opens a listener outside the explicit no-network scope.

## Credits-absence assessment matrix (Terra; acceptance remains false)

The fresh-assessment matrix now includes a missing credits object as well as
empty and measured objects. It checks that ignored credit storage is not
published for every source-status and window case. The checked package suite
passed 60 tests (exit 0). The unchanged independent command gate exited 1;
Lean/Odin differential, complete allocation and worker fixture coverage, full
model/replay and remaining negative controls are still incomplete. Both
complete command outputs and exit statuses are in
`.raven/agentpolicy-credits-matrix.log`. This is a package test, not stage
acceptance. Independent review remains pending. `mise run test` was not run:
its PDF test opens a listener, conflicting with this turn's no-network scope.

The reviewed source mappings, 14-vendor inventory, alternatives and exact
replacement IDs are recorded in `design-review.md`. For excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)`, the provider fixture and
end-to-end consumer remain unresolved; no exclusion is inherited. RC1–RC4,
including RC3 handover and usage recovery, and CLI, GraphQL and restart tests
remain pending. P6's historical close failure at
`p6-plugin-host-catalog.md:325` and later correction at `:1221` still require
teardown and restart coverage. Only the command and review gates can accept
the stage.

# Progress callback deadline regression (Terra; acceptance false)

The worker test now exercises expiry at the sample immediately after an
accepted progress callback. The already delivered event is counted once;
subsequent events are suppressed, settlement spends the grant, and the charged
attempt remains unresolved without publishing. Both checked and optimized
worker tests passed 23 tests (exit 0). The unchanged independent command gate
exited 1: its replay controls passed, but it reports the Lean/Odin differential,
complete allocation-failure and worker fixtures, full model/replay, and further
negative controls incomplete. All commands and final statuses are in
`.raven/agentpolicy-terra-progress-deadline.log`. Independent review remains
pending; only the command and review gates accept the stage.

This is package coverage for the single-attempt deadline relevant to RC5; it
does not establish durable partial-write reconciliation, RC3 handover and usage
recovery, or CLI, GraphQL and restart coverage. Historical P6 close failure
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart consumer evidence. Source mappings, alternatives and the 14-vendor
inventory are in `design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15.
Tests (`Tests`)` remains open for its provider fixture and end-to-end consumer;
no exclusion is inherited. `mise run test` was not run because its PDF test
opens a listener, outside this turn's explicit no-network scope.

# Route substitution at reservation (Terra; acceptance false)

The reservation regression independently substitutes the request prompt,
policy revision, launcher revision, workspace revision and deadline after
issue. Each is rejected as stale without changing the grant, lifecycle or
control; the original route then reserves successfully. The checked package
suite passed 61 tests (exit 0, seed 119128105736765), complete log
`.raven/agentpolicy-terra-route-substitution/package.log`. The unchanged command
gate exited 1, complete log `.raven/agentpolicy-terra-route-substitution/gate.log`:
Lean/Odin differential, complete allocation-failure coverage, worker fixtures,
full model/replay and remaining negative controls are still open. Independent
review is pending. Only the command and review gates can accept this stage.

This is package authority coverage; RC1–RC4 recovery, including RC3 usage and
handover, and CLI, GraphQL and restart tests remain pending. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` require teardown and
restart evidence. Source paths, alternatives, vendor inventory and replacement
decisions are mapped in `design-review.md`. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still requires its provider
fixture and end-to-end consumer; no exclusion is inherited. `mise run test` was
not run because its PDF test opens a listener and this turn prohibits network.

# Settlement ticket substitutions (Terra; acceptance false)

The grant settlement regression substitutes each of run, generation, owner,
execution, step, node and serial independently while presenting successful
return facts. Each stale finish leaves the grant and lifecycle unchanged; the
original ticket still settles and publishes. Checked and optimized package
tests each passed 61 tests (exit 0), in
`.raven/agentpolicy-terra-settlement-ticket/none.log` and `speed.log`. The
independent `check.py` gate exited 1 in
`.raven/agentpolicy-terra-settlement-ticket/gate.log`: replay controls passed,
but Lean/Odin differential, complete allocation failures, worker fixtures,
full model/replay and remaining negative controls are incomplete. Independent
review remains pending; only the command and review gates accept the stage.

This package check does not establish RC1–RC4 recovery, RC3 usage and handover,
or CLI, GraphQL and restart consumer behavior. The historical P6 dispatch
failure at `p6-plugin-host-catalog.md:325` and correction at `:1221` still
require teardown and restart evidence. Source paths, alternatives, vendor
inventory and replacement decisions are recorded in `design-review.md`.
Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still requires
its provider fixture and end-to-end consumer; no exclusion is inherited.
`mise run test` was not run because its PDF test opens a listener, conflicting
with the explicit no-network scope.


## Sink rejection and concurrent revocation (Terra; acceptance false)

The worker regression `worker_sink_rejection_latches_before_revocation` delivers
one event to a sink which both revokes authority and rejects that event. It
checks that the first accepted stop remains `Sink_Closed`, subsequent delivery
is suppressed, and settlement spends the grant without publication. The
checked worker package passed with allocation tracking (exit 0); the unchanged
independent command gate exited 1, with replay controls passing and Lean/Odin
differential, complete allocation-failure coverage, worker fixtures, full
model/replay and remaining negative controls still missing. Complete command
output and exit statuses: `.raven/agentpolicy-terra-sink-revoke.log`.
Independent review is pending and only the command and review gates can accept
this stage. This is a package check, not RC1–RC4 recovery, RC3 usage and
handover, or CLI, GraphQL and restart coverage. P6 historical
`p6-plugin-host-catalog.md:325` and correction `:1221` still require teardown
and restart evidence. Source paths, alternatives, vendor inventory and
replacement decisions are mapped in `design-review.md`; excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` remains open for its
provider fixture and end-to-end consumer. No exclusion is inherited. The full
`mise run test` includes a PDF listener and was not run under the explicit
no-network constraint. The default hashed scratch root was unwritable; the
successful commands used a checkout-hashed root under `/private/tmp`.

## Credit presence masks (Terra; acceptance false)

The assessment package test now exercises all 16 credit presence masks. It
checks that an empty mask is unmeasured, every nonempty mask is measured even
at zero, and absent unlimited storage is not returned. The checked package
suite passed 62 tests (exit 0); the unchanged independent gate exited 1 after
its replay controls passed. The complete output and statuses are in
`.raven/agentpolicy-terra-credit-masks.log`. Lean/Odin differential, complete
allocation-failure coverage, worker fixtures, full model/replay and remaining
negative controls remain open; independent review is pending. Only command
and review gates can accept the stage.

This is package coverage, not RC3 handover and usage recovery or CLI, GraphQL
and restart consumer coverage. The P6 historical close failure at
`p6-plugin-host-catalog.md:325` and later correction at `:1221` still require
teardown and restart evidence. Source mappings, alternatives and 14-vendor
inventory are in `design-review.md`. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still requires its provider
fixture and end-to-end consumer; no exclusion is inherited. `mise run test` was
not run because its PDF listener conflicts with the explicit no-network scope.
## Codex allocation sweep reuse boundary (Terra; acceptance false)

The successful-turn Codex allocation sweep now checks that settlement clears
both owner pointers, and that retrying every spent grant with a fresh control
produces no progress callback, charge, output or usage publication. The local
worker integration suite passed 28 tests (exit 0); the unchanged independent
command gate passed its replay controls and exited 1 because the Lean/Odin
differential, complete allocation-failure coverage, worker fixtures, full
model/replay and remaining negative controls are incomplete. Complete commands,
output and final statuses: `.raven/agentpolicy-terra-reuse-boundary.log`.
Independent review remains pending and only the command and review gates can
accept this stage.

This package fixture does not establish RC3 handover and usage recovery, RC1,
RC2 or RC4 recovery, or CLI, GraphQL and restart coverage. P6 historical
`impl-plans/active/p6-plugin-host-catalog.md:325` and correction `:1221` still
require teardown and restart evidence. The source mappings, alternatives and
14-vendor inventory are in `design-review.md`. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still requires its provider
fixture and end-to-end consumer; no exclusion is inherited. The full `mise run
test` was not run because its PDF test opens a listener, contrary to the
explicit no-network restriction.


## ASCII model admission (Terra; acceptance false)

The reviewed ASCII model grammar is now checked byte by byte, with a package
regression for valid names, punctuation at the first byte, NUL, multibyte text
and malformed UTF-8. The checked package suite passed 64 tests (exit 0). The
independent command gate replay controls passed but the gate exited 1: the
Lean/Odin differential, complete allocation-failure coverage, worker fixtures,
full model/replay and remaining negative controls are incomplete. Complete
command output and terminal statuses are in `.raven/agentpolicy-terra-ascii-model-retry.log`;
the initial syntax failure and gate build failure are in
`.raven/agentpolicy-terra-ascii-model.log`. Independent review is pending.
Only command and review gates can accept this stage.

This package check does not establish RC1–RC4 recovery, including RC3 usage
and handover, nor CLI, GraphQL and restart coverage. P6 historical
`impl-plans/active/p6-plugin-host-catalog.md:325` and later correction `:1221`
still require teardown and restart consumer evidence. The Noko and Riela source
paths, alternatives and 14-vendor inventory remain mapped in `design-review.md`.
Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)` remains open
for its provider fixture and end-to-end consumer; no exclusion is inherited.
`mise run test` was not run because its PDF test opens a listener, outside the
explicit no-network scope.

## Claude progress cancellation fixture (Terra; acceptance false)

The offline Claude worker integration now cancels from its progress callback and
checks the returned stop cause, spent grant, charged dispatch, cleared owner
pointers and absence of output and committed usage. The checked integration
suite passed (exit 0); the unchanged independent command gate passed replay
controls but exited 1, explicitly reporting the missing Lean/Odin differential,
complete allocation-failure and worker fixture coverage, full model/replay and
remaining negative controls. Complete commands and exit statuses are in
`.raven/agentpolicy-terra-claude-cancel.log`. Independent review is pending;
only the command and review gates can accept this stage.

This package fixture does not establish RC3 handover and usage recovery or
RC1, RC2 and RC4 recovery; CLI, GraphQL and restart consumer tests remain
pending. P6's historical `impl-plans/active/p6-plugin-host-catalog.md:325`
close failure and correction at `:1221` still require teardown and restart
coverage. Source paths, 14-vendor inventory, alternatives and replacement
decisions are in `design-review.md`. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` remains open for its
provider fixture and end-to-end consumer; no exclusion is inherited. The full
`mise run test` was not run because its PDF test opens a listener, contrary to
the explicit no-network restriction.
## Claude cancellation grant reuse (Terra; acceptance false)

The offline Claude progress-cancellation fixture now retries the spent grant
through the production worker with a fresh control. It observes `Duplicate`,
no started control, charge, output, publication or committed usage. It does not
independently count fixture launches. Checked and optimized integration suites
each passed 29 tests (exit 0); the unchanged independent gate exited 1 after
its replay controls passed. Complete command output and final statuses are in
`.raven/agentpolicy-terra-claude-cancel-reuse/{none,speed,gate}.log`. The gate
still reports incomplete Lean/Odin differential, allocation failures, worker
fixtures, model/replay and negative controls. Independent review is pending.

This is package fixture coverage; RC3 usage and handover, RC1, RC2 and RC4
recovery and CLI, GraphQL and restart consumer tests remain pending. P6's
historical `impl-plans/active/p6-plugin-host-catalog.md:325` close failure and
correction at `:1221` still require teardown and restart evidence. The source
mapping, 14-vendor inventory, alternatives and replacement decisions remain
in `design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` still requires its provider fixture and end-to-end consumer; no
exclusion is inherited. The full `mise run test` was not run because its PDF
test opens a listener, contrary to the explicit no-network constraint.

## Worker clock ordering (Terra; acceptance false)

The worker now samples pre-existing revocation and cancellation before reading
the production monotonic clock, as required by the reviewed reservation
contract. The existing `worker_preexisting_cancellation_skips_initial_clock`
checks the injected clock seam; it does not independently instrument the
production clock. The checked worker suite exited 0. The unchanged independent
command gate exited 1 after its replay controls passed: Lean/Odin differential,
complete allocation-failure coverage, worker fixtures, full model/replay and
remaining negative controls are incomplete. Complete foreground commands,
outputs and exit statuses: `.raven/agentpolicy-clock-order-check.log`.
Independent review remains pending; only the command and review gates can
accept this stage.

This package check does not establish RC1–RC4 recovery, including RC3 usage
and handover, or CLI, GraphQL and restart consumer behavior. P6 historical
`impl-plans/active/p6-plugin-host-catalog.md:325` and correction `:1221` still
require teardown and restart evidence. Noko and Riela source mappings, the
14-vendor inventory, alternatives and replacement decisions remain in
`design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` remains open for its provider fixture and end-to-end consumer; no
exclusion is inherited. `mise run test` was not run because its PDF test opens
a listener, contrary to the explicit no-network constraint.

# Terra retry: revocation before clock start

The worker regression now covers revocation alone as well as simultaneous
cancellation, with zero injected clock calls and spent, unpublished settlement.
Both checked and optimized worker suites passed 27 tests, exit 0. The unchanged
independent gate exited 1; its replay controls passed but the differential,
complete allocation and fixture coverage, full model/replay and further negative
controls are incomplete. See `tests.md` and the complete foreground log
`.raven/agentpolicy-terra-revocation-alone-retry.log`. The test does not
instrument the production clock. Independent review and acceptance remain open.
RC1–RC4, CLI, GraphQL, restart, and P6 teardown consumers remain pending; the
historical P6 line 325 and correction 1221 are recorded in `tests.md`.


## Terra retry: recovered allocator failure (acceptance false)

Added a direct worker regression for the allocation probe: an injected first
allocation failure remains recorded after a successful allocation and free.
The checked worker suite passed 29 tests (exit 0), with full output in
`.raven/agentpolicy-terra-probe-retry.log`. The unchanged command gate passed
its replay controls but exited 1; complete output and terminal status are in
`.raven/agentpolicy-terra-probe-gate.log`. The gate explicitly leaves the
Lean/Odin differential, complete allocation-failure coverage, worker fixtures,
full model/replay and further negative controls open. This focused test does
not establish end-to-end publication behavior for a recovered Miko allocation.
Independent review and acceptance remain open.

RC3 prompt handover and usage recovery, RC1, RC2 and RC4 recovery, and CLI,
GraphQL and restart consumers remain pending. The P6 historical plugin close
failure at `impl-plans/active/p6-plugin-host-catalog.md:325` and correction at
`:1221` require teardown and restart evidence. Source mappings, alternatives,
14-vendor inventory and replacement decisions remain in `design-review.md`.
Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still needs
its provider fixture and end-to-end consumer. `mise run test` was not run:
its PDF test opens a listener, outside the expressly prohibited network scope.
# Terra retry: failed resize probe

The worker probe regression now covers a failed resize of an existing buffer,
including release of the original allocation and persistence of the failure
flag. Checked and optimized worker suites each passed 30 tests (exit 0;
`.raven/agentpolicy-terra-resize-probe/none.log` and `speed.log`). The
independent gate exited 1 (`.raven/agentpolicy-terra-resize-probe/gate.log`);
its outstanding differential, allocation, fixture, model/replay and negative
control obligations remain open. This package test does not demonstrate the
worker publication path, provider fixture, CLI, GraphQL or restart behavior.
See `tests.md` and `design-review.md` for RC1–RC4, P6, source and exclusion
details. Independent review is pending; stage acceptance remains false.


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
# Terra: approved true receipt reuse

The Codex `approved: true` fixture checks released receipt owners and committed
usage, then retries its spent grant with a fresh control and checks Duplicate,
no progress, charge, boolean, publication or usage. Both integration modes
passed 30 tests (exit 0); `.raven/agentpolicy-terra-true-reuse/{none,speed}.log`.
The unchanged independent gate exited 1 (`.raven/agentpolicy-terra-true-reuse/gate.log`):
the differential, complete allocation and fixture coverage, model/replay and
negative controls remain incomplete. Independent review remains pending; this
increment does not accept the stage. Consumer and historical evidence remain
documented in `tests.md` and `design-review.md`.


# UTF-8 result byte boundary (Terra)

The worker result validator now has a regression demonstrating that a valid
multibyte result is accepted at its exact byte limit and rejected one byte
below it. This exercises package validation only. The checked and optimized
worker results and exit statuses are recorded in
`.raven/agentpolicy-terra-utf8-limit.log`. The independent command gate exited
1 (`.raven/agentpolicy-terra-current-turn.log`): Lean/Odin differential,
complete allocation-failure and worker fixture coverage, full model/replay
and further negative controls remain incomplete. Independent review is pending;
acceptance remains false. No production behavior or gate was changed.

Source mappings and replacement alternatives remain in `design-review.md`:
Noko `impl-plans/active/p6-acp-agents-typed-providers.md` and Riela
`design-docs/specs/design-open-model-provider-routing.md` and
`impl-plans/completed/open-model-provider-routing.md` are historical inputs;
the selected replacement is the closed Miko route switch. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` has a partial Codex worker
fixture; full provider fixture and end-to-end consumer outcomes remain open.
RC1–RC4, including RC3 usage and handover, remain pending consumer checks.
The P6 historical `p6-plugin-host-catalog.md:325` close failure and later
correction at `:1221` require teardown and restart evidence. Package checks do
not establish CLI, GraphQL or restart coverage. `mise run test` remains unrun
because its PDF test binds a listener, outside the authorized no-network scope.
# Terra: result preflight allocation boundary

The worker test `result_preflight_rejects_without_allocating` checks that an
empty, whitespace-only, NUL-containing, invalid UTF-8 or oversized Approved
result is rejected without calling the parser allocator, even when that
allocator would fail immediately. This tests the package validator, not the
worker publication path. Checked and optimized worker suites each passed 32
tests (exit 0); complete logs are `.raven/agentpolicy-terra-preflight/none.log`
and `speed.log`. The independent gate exited 1 after its replay controls
passed (`.raven/agentpolicy-terra-preflight/gate.log`); Lean/Odin differential,
complete allocation failures, worker fixtures, full model/replay and additional
negative controls remain incomplete. Independent review and stage acceptance
remain open. The full `mise run test` was not run because its PDF check binds
a listener outside the authorized offline scope.

The source mappings and alternatives are in `design-review.md`: archived Noko
`crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and
`impl-plans/active/p6-acp-agents-typed-providers.md`, and Riela
`design-docs/specs/design-open-model-provider-routing.md` and
`impl-plans/completed/open-model-provider-routing.md` inform the explicit Miko
route replacement. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` maps to the provider consumer; the Codex fixture is partial and the
full provider fixture and end-to-end outcome remain open. RC1–RC4, including
RC3 handover and usage recovery, and CLI, GraphQL and restart consumers remain
pending. Historical P6 `p6-plugin-host-catalog.md:325` and correction `:1221`
still require teardown and restart evidence; a package test does not establish
those consumer outcomes.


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
## Independent authority-matrix rerun (Terra; acceptance false)

The public transition suite exercised the 39 valid route substitutions in
checked and optimized modes. Both runs passed six tests with vet and memory
tracking, exit 0, seeds 128918587430468 and 128976788105271. Complete logs:
`.raven/agentpolicy-terra-independent-authority/none.log` and `speed.log`.
The unchanged independent gate's replay controls passed, but the gate exited 1
(`.raven/agentpolicy-terra-independent-authority/gate.log`): Lean/Odin
differential, complete allocation-failure and worker fixtures, full model and
replay, and further negative controls remain incomplete. Independent review is
pending; the stage is not accepted. The first wrapper stopped on zsh's reserved
`status` variable and is not verification evidence.

This is a package check. RC1–RC4 recovery, including RC3 usage and handover,
and CLI, GraphQL and restart consumer tests remain pending. P6 historical
`impl-plans/active/p6-plugin-host-catalog.md:325` and correction `:1221` still
require teardown and restart evidence. Source alternatives and replacement
decisions remain in `design-review.md`; excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still requires its provider
fixture and end-to-end consumer. No exclusion is inherited. `mise run test`
was not run because its PDF test opens a listener, outside the no-network scope.


## Terra retry: escaped duplicate allocation failures (acceptance false)

The worker result validator regression now sweeps each parser allocation for an
object with duplicate decoded `approved` keys, one escaped. The unmodified
input is rejected and each injected allocation failure reports out of memory
without publishing a decision. This is a parser boundary test, not a complete
worker allocation sweep. Checked and optimized worker suites each passed 33
tests, exit 0, in `.raven/agentpolicy-terra-escaped-duplicate.log`. The
unchanged independent gate's replay controls passed but it exited 1, in
`.raven/agentpolicy-terra-escaped-duplicate-gate.log`: Lean/Odin differential,
complete allocation failures, worker fixtures, full model/replay and negative
controls remain open. Independent review is pending; only the command and
review gates accept the stage. `mise run test` remains unrun because its PDF
listener conflicts with the explicitly prohibited network scope.

The reviewed source mappings and alternatives remain in `design-review.md`:
Noko `crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and Riela
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` inform the closed Miko
route replacement. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` belongs to the provider consumer; its Codex fixture is partial and
its full provider fixture and end-to-end outcome remain unresolved. No
exclusion is inherited. RC1–RC4, including RC3 usage and handover recovery,
and CLI, GraphQL and restart tests remain pending consumers. P6 historical
`impl-plans/active/p6-plugin-host-catalog.md:325` and correction `:1221` require
teardown and restart evidence; this package test does not establish those.

## Claude closed progress sink (Terra; acceptance false)

The offline Claude Miko consumer fixture now rejects a progress callback and
checks the latched Sink_Closed cause, spent grant, charged but unpublished
settlement, released owner pointers, absent usage and output, and a rejected
reuse of that grant. Checked and optimized integration suites each passed
31 tests with vet and memory tracking, exit 0; complete foreground output and
terminal statuses are in `.raven/agentpolicy-terra-claude-sink.log`. The first
scratch attempt failed before verification because the default build root was
not writable; the completed checks used the checkout-hashed root under
`/private/tmp/noko-builds`. The unchanged independent gate passed its replay
controls and exited 1; complete output is in
`.raven/agentpolicy-terra-claude-sink-gate.log`. Its Lean/Odin differential,
complete allocation-failure coverage, worker fixtures, full model/replay and
remaining negative controls remain incomplete. Independent review is pending;
only the command and review gates can accept this stage. `mise run test` was
not run because its PDF test binds a listener, outside the no-network scope.

This fixture is package evidence, not RC1–RC4 recovery evidence; RC3 handover
and usage recovery and CLI, GraphQL and restart consumers remain pending.
P6 historical `impl-plans/active/p6-plugin-host-catalog.md:325` and correction
`:1221` require teardown and restart consumer evidence. The reviewed source
mapping and alternatives remain in `design-review.md`: Noko
`crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and Riela
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` inform the closed Miko
route switch with unsupported transports rejected. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` maps to the provider
consumer; the Claude closed-sink fixture is partial evidence and its complete
provider fixture and end-to-end consumer outcomes remain unresolved. No
exclusion is inherited.
# Terminal-evidence observation controls (Terra)

Extended `tests/settlement_controls.py` to exercise refusal, truncation and
unverified terminal evidence against production replay. For each action,
independent trace mutations of published, usage, unresolved and spent must
fail at the matching field between successful pristine and restored replays.
These mutate trace expectations, not production code; they are partial replay
evidence and do not close the independent gate.

The controls exited 0 and the checked integration suite passed 31 tests with
memory tracking (exit 0). The unchanged gate exited 1 after its replay controls
passed: Lean/Odin differential, complete allocation and fixture coverage, full
model/replay and further negative controls remain incomplete. Complete logs and
exit statuses: `.raven/agentpolicy-terra-settlement-terminal/{controls,integration,gate}.log`.
Independent review remains pending and the stage is unaccepted.

The reviewed source mapping includes Noko `impl-plans/active/p2-02-routing-policy.md`
and `crates/ai-agents/noko-ai-agents/src/routing/provider.rs`, and Riela
`design-docs/specs/design-open-model-provider-routing.md` and
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under the respective
`.raven/durable/evidence.6pu_ekhj/` trees. Their implicit routing alternative is
not adopted: the reviewed R4 contract requires explicit routes and rejects
unsupported transports. The unresolved exclusion
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still needs its provider
fixture and end-to-end consumer; no exclusion is inherited. RC3 usage and
handover and RC1, RC2 and RC4 recovery remain consumer obligations, as do CLI,
GraphQL and restart tests. P6 `p6-plugin-host-catalog.md:325` and correction
`:1221` require teardown and restart evidence. The full `mise run test` was not
run because its PDF test binds a listener, outside the no-network scope.


## Claude simultaneous cancellation and revocation (Terra; acceptance false)

The offline Claude Miko fixture now sets cancellation and revocation in the
same progress callback, cancellation first. It observes the reviewed Revoked
priority, a charged and spent grant, no published result or usage, released
owner references, and rejection of grant reuse. Checked and optimized worker
integration suites each passed 33 tests with memory tracking, exit 0; the
complete foreground log and terminal statuses are in
`.raven/agentpolicy-terra-claude-priority.log`. This is package evidence only.
The unchanged independent gate's replay controls passed but the gate exited 1
(`.raven/agentpolicy-terra-claude-priority-gate.log`): Lean/Odin differential,
complete allocation-failure and worker fixture coverage, full model/replay and
remaining negative controls remain incomplete. Independent review is pending;
only the command and review gates accept the stage.

The source mapping and alternatives in `design-review.md` include archived Noko
`impl-plans/active/p2-02-routing-policy.md` and
`crates/ai-agents/noko-ai-agents/src/core/vendor.rs`, and Riela
`design-docs/specs/design-open-model-provider-routing.md`,
`impl-plans/completed/open-model-provider-routing.md`, and
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under the respective
`.raven/durable/evidence.6pu_ekhj/` trees. The older implicit routing
alternative is replaced by the reviewed explicit Miko route switch and rejection
of unsupported transports. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` maps to the provider consumer; this Claude fixture is partial and
complete provider fixtures and the end-to-end consumer remain unresolved. No
exclusion is inherited. RC1–RC4 recovery, including RC3 handover and usage,
remain pending consumer checks, as do CLI, GraphQL and restart coverage. P6
`impl-plans/active/p6-plugin-host-catalog.md:325` and correction `:1221` require
teardown and restart evidence. `mise run test` was not run because its PDF test
binds a listener, outside the requested no-network scope.

## Public allocation-failure settlement (Terra; acceptance false)

Added `transitiontest/transition_test.odin:public_settlement_allocation_failure`.
The external consumer reserves and dispatches a real grant, then supplies a
returned allocation failure together with otherwise valid output and usage.
The public transition spends the grant, retains unresolved charged work,
clears owner references, publishes neither output nor usage, and rejects a
second settlement unchanged. This is settlement evidence, not an allocation
injection sweep through the Miko worker. The checked external-consumer suite
passed (exit 0); the unchanged command gate exited 1 after its replay controls.
Complete foreground output and exit statuses are in
`.raven/agentpolicy-terra-oom-public.log` and `.raven/agentpolicy-terra-oom-gate.log`.
The first gate invocation in the former log failed before replay because the
build root was not writable; the latter uses the checkout-hashed scratch root.
The gate still reports the Lean/Odin
differential, complete allocation-failure coverage, worker fixtures, full
model/replay and remaining negative controls as incomplete. Independent review
is pending; only the command and review gates can accept this stage.

The reviewed source mapping and alternatives in `design-review.md` include
Noko `crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and Riela
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under the respective
`.raven/durable/evidence.6pu_ekhj/` roots. The replacement is an explicit Miko
route with unsupported transports rejected. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` belongs to the provider
consumer; its complete provider fixture and end-to-end outcome remain open.
No exclusion is inherited. This package check does not establish RC1–RC4,
including RC3 handover and usage recovery; CLI, GraphQL and restart consumer
tests remain pending. P6 historical `impl-plans/active/p6-plugin-host-catalog.md:325`
and correction `:1221` require teardown and restart evidence. `mise run test`
was not run because its PDF test binds a listener, outside the explicit
no-network scope.
# Public allocation-failure verdict precedence (Terra)

The public transition fixture now combines returned allocation failure with
all four output-validity and usage-validity combinations. In each case the
reviewed settlement table selects Out_Of_Memory, spends the dispatched grant,
clears owners, rejects a second finish and publishes neither output nor usage.
This is a package transition test, not a worker allocator sweep.

Checked and optimized transition suites each passed seven tests with memory
tracking, exit 0: `.raven/agentpolicy-terra-oom-precedence/none.log` and
`speed.log`. The unchanged independent gate exited 1, with replay observation
controls passing; its complete log is
`.raven/agentpolicy-terra-oom-precedence/gate.log`. Lean/Odin differential,
complete allocation failures and worker fixtures, full model/replay and
remaining negative controls remain open. Independent review is pending, and
the stage remains unaccepted. The initial zsh wrapper stopped on a read-only
variable before recording a final status; it is not verification evidence.

RC1–RC4 recovery, including RC3 usage and handover, and CLI, GraphQL and
restart tests remain pending consumer checks. Historical P6
`p6-plugin-host-catalog.md:325` and correction `:1221` require teardown and
restart evidence. Source mapping and alternatives are in `design-review.md`:
the Noko Rust vendor catalog and typed-provider plan, and Riela's open-model
routing design, implementation plan and AgentGateway adapter inform the closed
Miko route replacement. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` still requires complete provider fixtures and an end-to-end consumer;
no exclusion is inherited. `mise run test` was not run because its PDF test
opens a listener, outside the no-network scope.

## Result-mode allocation boundary (Terra; acceptance false)

`worker/result_test.odin:text_and_unsupported_mode_do_not_parse` checks the
production result validator with an allocator that fails on its first call.
Text succeeds without parsing or allocation; an unsupported output mode is
rejected without allocation or a published approval. The checked worker suite
passed 34 tests (exit 0); the unchanged independent gate passed its replay
controls but exited 1. Complete foreground output and exit statuses are in
`.raven/agentpolicy-terra-result-mode.log`. The Lean/Odin differential,
complete allocation-failure and worker fixture coverage, full model/replay,
and remaining negative controls are still open. Independent review is pending;
only the command and review gates can accept the stage.

The source mapping and alternatives in `design-review.md` include Noko's
`crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and Riela's
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under the corresponding
`.raven/durable/evidence.6pu_ekhj/` roots. Explicit Miko routes replace implicit
discovery, and unsupported transports are rejected. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` is assigned to the provider
consumer; this validator fixture is partial and complete provider and end-to-end
fixtures remain unresolved. No exclusion is inherited. RC1–RC4 recovery,
including RC3 handover and usage, and CLI, GraphQL and restart consumer tests
remain pending. P6 historical `impl-plans/active/p6-plugin-host-catalog.md:325`
and correction `:1221` require teardown and restart evidence. The full
`mise run test` was not run because its PDF test opens a listener, outside the
explicit no-network scope.


## Independent result-mode verification (Terra; acceptance false)

Re-ran the current worker suite in checked and optimized modes with vet and
memory tracking: both passed 34 tests, exit 0. The unchanged independent gate
passed its partial replay controls but exited 1. The complete foreground log,
commands and terminal statuses are in
`.raven/agentpolicy-terra-independent-result-mode.log`. This is package
verification, not the missing Lean/Odin differential, complete allocation and
worker fixtures, full model/replay, or production mutation controls. Independent
review is pending; only the command and review gates accept the stage.

The source mapping, alternatives and explicit Miko replacement are recorded in
`design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` still needs its complete provider fixture and end-to-end consumer;
no exclusion is inherited. RC1–RC4 recovery, including RC3 handover and usage,
and CLI, GraphQL and restart coverage remain pending consumer checks. P6
`impl-plans/active/p6-plugin-host-catalog.md:325` and its correction at `:1221`
require teardown and restart evidence. `mise run test` was not run because its
PDF test opens a listener, outside the explicit no-network scope.

## Final pre-dispatch expiry (Terra; acceptance false)

`worker/execute_test.odin:worker_expiry_at_final_pre_dispatch_sample` drives the
clock to expiry on the third read, immediately before dispatch. The worker
spends the reserved grant, records Timeout, releases owner references and
returns without charging or launching an attempt. Checked and optimized worker
suites each passed 35 tests with memory tracking, exit 0; complete foreground
output is `.raven/agentpolicy-terra-final-sample.log`. The default build root
rejected scratch creation, so the successful runs used a checkout-hashed root
under `/private/tmp/noko-odin-builds`. The unchanged command gate passed its
partial replay controls but exited 1 in
`.raven/agentpolicy-terra-final-sample-gate.log`: Lean/Odin differential,
complete allocation-failure and worker fixture coverage, full model/replay,
and remaining negative controls remain open. Independent review is pending.
Only the command and review gates can accept the stage.

The reviewed source mapping and alternatives in `design-review.md` cover Noko
`crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and Riela
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` in the respective
`.raven/durable/evidence.6pu_ekhj/` trees. Explicit Miko routes replace
implicit discovery; unsupported transports are rejected. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` belongs to the provider
consumer; its complete provider fixture and end-to-end outcome remain open.
No exclusion is inherited. This package test does not establish RC1–RC4,
including RC3 handover and usage recovery; CLI, GraphQL and restart consumer
tests remain pending. P6 historical `impl-plans/active/p6-plugin-host-catalog.md:325`
and correction `:1221` still require teardown and restart evidence. The full
`mise run test` was not run because its PDF test opens a listener, outside the
explicit no-network scope.


## Independent pre-dispatch expiry verification (Terra; acceptance false)

Re-ran the worker suite in checked and optimized modes with vet and memory
tracking: each passed 35 tests, exit 0. The unchanged command gate passed its
partial replay controls and exited 1. Complete foreground output and terminal
statuses are in `.raven/agentpolicy-terra-independent-final-sample.log`.
Lean/Odin differential, complete allocation-failure and worker fixtures, full
model/replay and remaining negative controls remain incomplete. Independent
review is pending; only the command and review gates accept this stage.

The source mapping, alternatives and explicit Miko replacement are recorded in
`design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` belongs to the provider consumer; the full provider fixture and
end-to-end outcome remain unresolved. No exclusion is inherited. RC1–RC4,
including RC3 usage and handover recovery, and CLI, GraphQL and restart tests
remain consumer obligations. P6 historical `p6-plugin-host-catalog.md:325`
and correction `:1221` require teardown and restart evidence. The full
`mise run test` was not run because its PDF test opens a listener outside the
explicit no-network scope.
# Oversized final prompt boundary (Terra; acceptance false)

`worker/execute_test.odin:worker_oversized_prompt_does_not_reserve` submits a
65,537-byte prompt with a matching policy after issuing a grant for a valid
request. The worker returns Invalid_Input before reservation, leaves the grant
and control unchanged, and does not sample its clock or charge an attempt.
This is a package boundary check; it does not count operating-system launches
or exercise handover assembly. Checked and optimized worker suites passed 36
tests each, exit 0. Complete logs are
`.raven/agentpolicy-terra-prompt-boundary.log` and
`.raven/agentpolicy-terra-prompt-boundary-gate.log`. The unchanged command gate
exited 1 after its replay controls passed: Lean/Odin differential, complete
allocation-failure coverage, worker fixtures, full model/replay and remaining
negative controls are incomplete. Independent review is pending; acceptance is
false. The full `mise run test` remains unrun because its PDF test opens a
listener, contrary to this stage's explicit no-network constraint.

RC3 still needs assembled handover, provider launch counts and usage recovery;
RC1, RC2 and RC4 recovery, CLI, GraphQL and restart tests remain pending
consumer work. P6 `impl-plans/active/p6-plugin-host-catalog.md:325` and its
later correction at `:1221` require teardown and restart evidence. As recorded
in `design-review.md`, the Noko Rust vendor catalog and routing plan and Riela
open-model design, implementation plan and AgentGateway source inform the
explicit Miko route replacement for implicit discovery. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` is assigned to the provider
consumer; its full provider fixture and end-to-end outcome remain unresolved.
No exclusion is inherited.

## Output ownership check (Terra; acceptance false)

The Claude process fixture now clears the grant, control, request, authority,
launcher, workspace and route after execution, verifies that the published
text is still available, and releases the outcome twice. The checked worker
integration suite passed 33 tests with allocation tracking, exit 0; the full
foreground log is `.raven/agentpolicy-terra-output-ownership.log`. This does
not poison the borrowed input bytes or prove all allocator paths. The unchanged
command gate passed its replay controls but exited 1 in
`.raven/agentpolicy-terra-output-ownership-gate.log`: the Lean/Odin differential,
complete allocation-failure coverage, worker fixtures, full model/replay and
remaining negative controls remain incomplete. Independent review is pending;
only the command and review gates can accept this stage.

The source mapping and alternatives remain in `design-review.md`: Noko
`crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and Riela
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under their respective
`.raven/durable/evidence.6pu_ekhj/` roots support explicit Miko routes and
rejection of unsupported transports. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` belongs to the provider
consumer; this fixture is partial and complete provider and end-to-end outcomes
remain unresolved. No exclusion is inherited. RC1–RC4, including RC3 assembled
handover and usage recovery, and CLI, GraphQL and restart consumer tests remain
pending. P6 historical `impl-plans/active/p6-plugin-host-catalog.md:325` and
later correction `:1221` require teardown and restart evidence. `mise run test`
was not run because its listener conflicts with the explicit no-network scope.

## Borrowed prompt poisoning (Terra; acceptance false)

The Claude integration fixture overwrites its mutable prompt bytes after the
worker returns and clears the grant and authority structures; the published
`Hello` remains readable, and releasing the outcome twice is safe. This checks
one borrowed input buffer, not all input storage or recovery. Checked and
optimized fixture suites each passed 33 tests with allocation tracking (exit 0):
`.raven/agentpolicy-terra-poison-none.log` and
`.raven/agentpolicy-terra-poison-speed.log`. The unchanged independent gate
exited 1 (`.raven/agentpolicy-terra-poison-gate.log`): differential, complete
allocation and fixture coverage, full model/replay and negative controls remain
incomplete. Independent implementation review remains pending.

The source mapping and alternatives in `design-review.md` include Rust
`crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and Riela
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under the respective
`.raven/durable/evidence.6pu_ekhj/` roots: explicit Miko routes replace gateway
discovery and unsupported transports are rejected. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` belongs to the provider
consumer; this Claude fixture is partial and its full fixture and end-to-end
outcome remain unresolved. No exclusion is inherited. RC1–RC4, including RC3
handover and usage recovery, and CLI, GraphQL and restart consumer tests remain
pending. P6 `impl-plans/active/p6-plugin-host-catalog.md:325` and the later
correction at `:1221` require teardown and restart evidence. `mise run test`
was not run because its PDF test binds a listener, outside the no-network scope.

## Decoded structured-result boundary (Terra; acceptance false)

The worker result test now checks that an escaped `approved` key is decoded
before comparison, JSON whitespace is accepted, and a second JSON value is
rejected. The tracked-allocation worker package run passed 37 tests (exit 0).
The unchanged partial command gate passed its replay controls but exited 1:
the Lean/Odin differential, complete allocation-failure and worker fixtures,
full model/replay, and remaining negative controls are incomplete. Both
complete foreground outputs and exit statuses are in
`.raven/agentpolicy-terra-json-boundary.log`. The configured build root denied
scratch creation; the successful run used the checkout-hashed root under
`/private/tmp`. Independent review remains pending; only the command and review
gates accept the stage.

Source mappings, 14-vendor inventory, alternatives and replacement decisions
are in `design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15.
Tests (`Tests`)` remains open for its complete provider fixture and end-to-end
consumer; no exclusion is inherited. This package check does not establish
RC1–RC4, including RC3 handover and usage recovery. CLI, GraphQL and restart
consumer tests remain pending. P6 historical `p6-plugin-host-catalog.md:325`
and correction `:1221` require teardown and restart evidence. The full
`mise run test` was not run because its listener tests conflict with the
explicit no-network scope.


## Valid escaped decision allocation failures (Terra)

The production worker result parser's valid escaped-key path now has an
allocation-failure sweep. Both worker modes passed 38 tests (exit 0;
`.raven/agentpolicy-terra-escaped-valid-oom/none.log` and `speed.log`). The
unchanged partial gate exited 1 (`.raven/agentpolicy-terra-escaped-valid-oom/gate.log`);
its missing differential, complete allocation and fixtures, model/replay and
negative controls still block acceptance. Independent review is pending. See
`tests.md` for the test scope, RC1–RC4, P6 and downstream consumer gaps; source
and replacement evidence remains in `design-review.md`.
## Trailing structured value allocation failures (Terra; acceptance false)

The worker result test now sweeps parser allocation failures for a valid
decision followed by a second JSON value. Without injection the input is
rejected; each observed allocation failure reports out-of-memory and publishes
no decision. Checked and optimized worker tests each passed 39 tests, exit 0.
The unchanged command gate passed its replay controls and exited 1. Complete
foreground commands, output and terminal statuses are in
`.raven/agentpolicy-terra-trailing-oom.log`. Lean/Odin differential, complete
allocation-failure and worker fixture coverage, full model/replay and remaining
negative controls remain incomplete; independent review is pending. Only the
command and review gates can accept the stage. `mise run test` was not run:
its PDF listener conflicts with the explicit no-network constraint.

Source mappings, alternatives and the explicit Miko replacement are recorded
in `design-review.md`, including Noko's Rust vendor catalog and Riela's
AgentGateway adapter under `.raven/durable/evidence.6pu_ekhj/`. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` belongs to the provider
consumer; its complete provider fixture and end-to-end outcome remain open.
No exclusion is inherited. This package check does not establish RC1–RC4,
including RC3 handover and usage recovery; CLI, GraphQL and restart consumer
tests remain pending. P6 historical `impl-plans/active/p6-plugin-host-catalog.md:325`
and correction `:1221` require teardown and restart evidence.

## Closed progress event set (Terra; acceptance false)

The worker now explicitly accepts the six reviewed Miko event kinds. A new
Miko enum value requires a policy decision instead of being accepted merely
because its numeric value falls within a range. The existing invalid-event
test checks Protocol and suppresses progress. The checked worker suite passed
39 tests, exit 0, in `.raven/agentpolicy-terra-closed-events.log`. The unchanged
command gate exited 1 in `.raven/agentpolicy-terra-closed-events-gate.log`:
Lean/Odin differential, complete allocation-failure coverage, worker fixtures,
full model/replay and remaining negative controls remain incomplete. Independent
review is pending; only the command and review gates can accept this stage.

The source paths, vendor inventory, alternatives and replacement decisions are
in `design-review.md`. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` remains assigned to the provider consumer; its complete fixture and
end-to-end outcome remain unresolved. No exclusion is inherited. RC1–RC4,
including RC3 handover and usage recovery, and CLI, GraphQL and restart tests
remain pending consumer work. P6 historical `impl-plans/active/p6-plugin-host-catalog.md:325`
and correction `:1221` require teardown and restart evidence. `mise run test`
was not run because its PDF test binds a listener outside the no-network scope.

## Reviewed progress event kinds (Terra; acceptance false)

The worker package test covers all five forwarded event kinds and the separate
permission-denial stop, including progress metadata, accounting and settlement.
Checked and optimized runs each passed 40 tests (exit 0); the independent gate
exited 1 with the existing differential, allocation, fixture, model/replay and
negative-control gaps. Complete logs, commands, seeds and consumer obligations
are recorded in `tests.md`. Independent review remains pending.

## Protocol stop remains first (Terra; acceptance false)

The worker regression for an unknown event after both budgets are exhausted
now also sends a permission denial and ordinary progress afterward. Neither
changes the latched Protocol cause, counters, or sink calls. This exercises
the reviewed first-cause rule in `design.md` under package callbacks, not an
actual process failure or recovery. Checked and optimized worker runs each
passed 41 tests with memory tracking (exit 0), in
`.raven/agentpolicy-terra-protocol-sticky/{none,speed}.log`. The unchanged
independent gate exited 1 in `gate.log` in that directory; replay controls
passed, while Lean/Odin differential, complete allocation and worker fixtures,
full model/replay and remaining negative controls are incomplete. Independent
review remains pending; only command and review gates accept the stage.

The source and alternative mapping in `design-review.md` includes Noko's
`crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and Riela's
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under the respective
`.raven/durable/evidence.6pu_ekhj/` roots. Explicit Miko routes replace implicit
gateway discovery. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` belongs to the provider consumer; its full fixture and end-to-end
outcome remain unresolved, and no exclusion is inherited. RC1–RC4, including
RC3 handover and usage recovery, remain consumer tests. CLI, GraphQL and restart
coverage also remain pending. P6 historical `p6-plugin-host-catalog.md:325`
and correction `:1221` require teardown and restart evidence. `mise run test`
was not run because its PDF listener conflicts with the no-network instruction.



## Close uncertainty evidence (Terra; acceptance false)

The worker now preserves Miko unknown-outcome evidence from either the primary
error or the close error in both settlement facts and the receipt. The package
regression covers all four combinations; the checked worker suite passed 42
tests with memory tracking, exit 0, in `.raven/agentpolicy-terra-close-uncertainty.log`.
The unchanged independent gate exited 1 in
`.raven/agentpolicy-terra-close-uncertainty-gate.log`; its replay controls passed,
but Lean/Odin differential, complete allocation-failure and worker fixtures,
full model/replay and remaining negative controls are still missing. Independent
review remains pending. This local test does not establish an actual driver
close-failure fixture. Only command and review gates can accept this stage.

The source mappings, alternatives and 14-vendor inventory remain in
`design-review.md`, including Noko `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`
and Riela `Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under their
respective `.raven/durable/evidence.6pu_ekhj/` roots. Explicit Miko routes
replace implicit discovery. Excluded ID `vemna-feature:agent-gateway.md:15.
Tests (`Tests`)` belongs to the provider consumer; its full provider fixture
and end-to-end outcome remain unresolved. No exclusion is inherited. RC1–RC4,
including RC3 handover and usage recovery, remain pending consumer tests, as
do CLI, GraphQL and restart coverage. P6 historical
`impl-plans/active/p6-plugin-host-catalog.md:325` and correction `:1221` require
teardown and restart evidence. `mise run test` was not run because its PDF
listener conflicts with the explicit no-network scope.

## Embedded invalid result bytes (Terra; acceptance false)

`worker/result_test.odin:result_embedded_invalid_bytes_do_not_parse` checks NUL
and invalid UTF-8 after a valid text or JSON prefix in both output modes. A
failing allocator verifies rejection occurs before parsing; no decision is
published. Checked and optimized worker package tests each passed 43 tests
with memory tracking (exit 0). The unchanged command gate completed its
Lean/Odin assessment and settlement comparisons and partial replay controls,
but exited 1: remaining policy differentials, complete allocation-failure
coverage, worker fixtures, full model/replay and negative controls remain
open. The complete foreground commands, output and statuses are in
`.raven/agentpolicy-terra-embedded-invalid.log`. Independent review remains
pending; only the command and review gates can accept the stage.

This package check does not establish RC1–RC4 recovery, including RC3
assembled handover and usage recovery. CLI, GraphQL and restart tests remain
pending consumer checks. P6 historical `impl-plans/active/p6-plugin-host-catalog.md:325`
and correction `:1221` require teardown and restart evidence. Source mappings,
14-vendor inventory, alternatives and replacement decisions remain in
`design-review.md`: Noko `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`
and Riela `Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under their
respective `.raven/durable/evidence.6pu_ekhj/` roots inform the explicit Miko
route decision. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` belongs to the provider consumer; its complete fixture and end-to-end
outcome remain unresolved. No exclusion is inherited. `mise run test` was not
run because its PDF listener conflicts with the explicit no-network constraint.

## Clock differential increment (Terra; acceptance false)

The reviewed `sampleClockU64` decision now has an independent Lean/Odin
comparison in `tests/clock/`: 1,372 valid pre-state combinations cover zero,
expiry equality, regression, 300,000 ms and the u64 maximum. Both checked and
optimized production builds matched the Lean results; complete foreground output
and exit 0 are in `.raven/agentpolicy-clock-differential-retry.log`, with the
individual vector streams and compiler diagnostics in the adjacent evidence
directory. An initial attempt exited 1 because compiler diagnostics were mixed
into vector stdout; `.raven/agentpolicy-clock-differential.log` records it.
This comparison addresses only one clock sample, not sticky subsequent samples,
the remaining policy differentials, allocation failure coverage, worker
fixtures, full model/replay, or negative controls. The unchanged independent
command gate and review remain required; acceptance remains false.

Source mappings and alternatives remain in `design-review.md`: the Noko Rust
vendor catalog at `crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and the
Riela routing design, implementation plan and
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` are under their respective
`.raven/durable/evidence.6pu_ekhj/` roots. Explicit Miko routes replace implicit
discovery. Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`
requires the provider consumer's complete fixture and end-to-end outcome; it
is not inherited. RC1–RC4, including RC3 handover and usage recovery, remain
consumer tests; CLI, GraphQL and restart coverage remain pending. P6 historical
`impl-plans/active/p6-plugin-host-catalog.md:325` and correction `:1221` require
teardown and restart evidence. `mise run test` was not run because its PDF test
opens a listener, outside the explicit no-network scope.

The unchanged command gate was rerun after this increment: replay controls
passed, but it exited 1 with the remaining coverage gaps listed above. Complete
foreground log and terminal status: `.raven/agentpolicy-clock-gate.log`.

## Consecutive clock samples (Terra; acceptance false)

The independent comparison in `tests/clock_sequence/` composes the reviewed
Lean `sampleClockU64` decision twice and compares it with the production
`deadline_begin` and `deadline_remaining` calls. It checks 2,401 sequences,
including a regression followed by recovery, exact expiry, zero budget and
u64 boundaries. Checked and optimized runs matched (exit 0): complete command,
output and status are in `.raven/agentpolicy-clock-sequence.log`; vector
streams and compiler diagnostics are in `.raven/agentpolicy-clock-sequence/`.
This is finite package evidence, not a proof of the composed implementation.
The unchanged independent gate passed replay controls and exited 1 in
`.raven/agentpolicy-clock-sequence-gate.log`: remaining policy differentials,
complete allocation-failure coverage, worker fixtures, full model/replay and
negative controls remain open. Independent review is pending. Only the command
and review gates can accept this stage.

The source mappings, 14-vendor inventory, alternatives and replacement decisions
remain in `design-review.md`: Noko `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`
and Riela `Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` are under the
respective `.raven/durable/evidence.6pu_ekhj/` roots. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` is assigned to the provider
consumer; its complete fixture and end-to-end outcome remain unresolved, and
no exclusion is inherited. RC1–RC4, including RC3 handover and usage recovery,
remain consumer tests; CLI, GraphQL and restart tests are pending. P6 historical
`impl-plans/active/p6-plugin-host-catalog.md:325` and correction `:1221` still
require teardown and restart evidence. `mise run test` was not run because its
PDF listener conflicts with the explicit no-network scope. The initial scratch
attempt failed with permission denied at the configured build root; the final
run used a checkout-hashed root under `/private/tmp`.
## Third deadline sample (Terra; acceptance false)

`tests/clock_sequence/` now compares three production samples with composed
Lean decisions. Both Odin modes matched 16,807 sequences, exit 0, in
`.raven/agentpolicy-terra-three-clock.log`. This checks sticky failure after
the second sample, not the full policy. The independent check exited 1 after
its replay controls passed: `.raven/agentpolicy-terra-three-clock-gate.log`.
Further policy differentials, allocation failures, worker fixtures, model and
replay coverage, negative controls and independent review remain open.

The source mappings and replacement decisions remain in `design-review.md`:
the Noko Rust vendor catalog and Riela AgentGateway adapter under the respective
`.raven/durable/evidence.6pu_ekhj/` roots support explicit Miko routing and
rejection of unsupported transports. Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`
belongs to the provider consumer; its complete fixture and end-to-end outcome
remain unresolved. RC1–RC4 and RC5 recovery, CLI, GraphQL and restart consumer
tests remain pending. P6 `impl-plans/active/p6-plugin-host-catalog.md:325`,
corrected at `:1221`, still requires teardown and restart evidence. The full
`mise run test` was not run because its PDF listener conflicts with the
explicit no-network scope. The initial scratch attempt could not create a run
directory at the configured build root; the completed checks used a
checkout-hashed root under `/private/tmp`.


## Stream byte arithmetic differential (Terra; acceptance false)

`tests/stream_bounds/` compares the reviewed Lean `checkedAddU64` decision
with the actual `lifecycle_observe` transition for 343 combinations, including
zero, the stream limit and u64 extremes. Checked and optimized builds matched;
complete foreground output and exit 0 are in `.raven/agentpolicy-stream-bounds.log`.
This covers byte accounting with event capacity available, not permission, event
count, sink closure, or the complete lifecycle. The unchanged independent gate
exited 1 after its partial controls (`.raven/agentpolicy-stream-bounds-gate.log`):
remaining policy differentials, complete allocation-failure coverage, worker
fixtures, full model/replay and negative controls are open. Independent review
is pending and only the command and review gates can accept this stage.

The reviewed source mappings and alternatives in `design-review.md` identify
Noko's `crates/ai-agents/noko-ai-agents/src/core/vendor.rs` and Riela's
`Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under the respective
`.raven/durable/evidence.6pu_ekhj/` roots. Explicit Miko routes replace discovery;
unsupported transports are rejected. Excluded ID `vemna-feature:agent-gateway.md:15. Tests (`Tests`)`
remains assigned to the provider consumer; its complete provider fixture and
end-to-end outcome remain unresolved. No exclusion is inherited. RC3 handover
and usage recovery, RC1, RC2, RC4 and RC5 recovery and CLI, GraphQL and restart
consumer tests remain pending. Historical P6 `impl-plans/active/p6-plugin-host-catalog.md:325`
and later correction `:1221` require teardown and restart evidence. The full
`mise run test` was not run because its PDF listener conflicts with the explicit
no-network constraint.

## Event-count differential (Terra; acceptance false)

`tests/event_bounds/` compares `checkedAddU32 used 1 cap` from the fixed,
reviewed Lean proof with production `lifecycle_observe`, with byte capacity
available. Both checked and optimized Odin modes matched all 49 combinations,
including full and inconsistent counters and the u32 maximum. Complete
foreground output and exit 0: `.raven/agentpolicy-event-bounds.log`. This is
finite event-count arithmetic evidence; it does not establish precedence,
complete lifecycle behavior, or a consumer journey.

The `references.tsv` ACP plan maps to
`.raven/durable/evidence.6pu_ekhj/noko/impl-plans/active/p6-acp-agents-typed-providers.md`;
its historical completion claims do not establish Odin parity. The Rust vendor
catalog in `noko/crates/ai-agents/noko-ai-agents/src/core/vendor.rs` lists 14
variants. `riela.tsv` maps the routing design and plan to
`.raven/durable/evidence.6pu_ekhj/riela/design-docs/specs/design-open-model-provider-routing.md`
and `riela/impl-plans/completed/open-model-provider-routing.md`; the former is
superseded. `riela/Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` requires
an explicit backend. The reviewed replacement uses explicit Miko routes and
rejects unimplemented transports rather than copying gateway discovery.
The provider replacement for excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` still requires the provider
consumer's recorded turn, cancellation and accounting fixture; its end-to-end
outcome remains unresolved. `design-review.md` records the other exact IDs,
CLI differences, deferred capabilities, consumers and fixtures.

RC3's local prompt and accounting checks do not establish handover or usage
recovery; RC1, RC2, RC4 and RC5 require downstream recovery tests. CLI,
GraphQL and restart coverage are pending. P6 historical
`impl-plans/active/p6-plugin-host-catalog.md:325` and correction `:1221`
require teardown and restart evidence; package error-injection tests do not
establish those consumer outcomes. Independent review and the unchanged
command gate remain required. The full `mise run test` is not run because its
PDF listener conflicts with the explicit no-network constraint.

The unchanged `check.py` gate completed with exit 1 in
`.raven/agentpolicy-event-bounds-gate.log`. Its existing differential and
pristine/mutant/restored replay controls passed, but it reports further policy
differentials, complete allocation-failure and worker-fixture coverage, full
model/replay and remaining negative controls as incomplete. The new comparison
is not wired into that gate; no gate acceptance is claimed.

## Event decision precedence (Terra; acceptance false)

`lifecycle_event_competing_decisions` exercises all 32 combinations of stale
ticket, permission denial, invalid event kind, exhausted event capacity and
closed sink against the production transition. It checks denial precedence,
unchanged state for stale tickets, and that rejected events do not increment
counters. The checked package test with allocator tracking passed 66 tests,
exit 0, in `.raven/agentpolicy-event-precedence.log`. This is a package test,
not complete worker, model or consumer coverage. The unchanged command gate
finished exit 1 in `.raven/agentpolicy-event-precedence-gate.log`: replay
controls passed, but policy differentials, allocation-failure coverage, worker
fixtures, full model/replay and remaining negative controls are still open.
Independent review has not accepted this stage.

The source mappings, alternatives and replacement decisions remain in
`design-review.md`: the Noko Rust vendor catalog and Riela gateway adapter
under `.raven/durable/evidence.6pu_ekhj/` support explicit Miko routing and
rejection of unimplemented transports. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` remains assigned to the
provider consumer; the recorded turn, cancellation and accounting fixture and
end-to-end outcome remain unresolved. RC3 handover and usage recovery, RC1,
RC2, RC4 and RC5 recovery remain pending consumer tests. CLI, GraphQL and
restart coverage are also pending. P6 `impl-plans/active/p6-plugin-host-catalog.md:325`
and its later correction `:1221` still require teardown and restart evidence.
`mise run test` was not run because its PDF listener conflicts with the
explicit no-network scope.
## Stopping and physical return (Terra; acceptance false)

The `lifecycle_stopping_blocks_actions_until_return` package test exercises all
seven first stop causes and every competing second cause, after one accepted
event. Dispatch, observations, repeated stops and settlement before return
leave the complete lifecycle unchanged. Once returned, settlement preserves
the first cause and counts, and publishes neither output nor usage. This tests
the production transition against `stopping_blocks_progress_and_second_stop`
and `finish_before_return_rejected` in the reviewed Lean proof; it is not a
Lean differential or a process/recovery test. Checked and optimized runs each
passed 67 tests with allocation tracking, exit 0; complete logs are
`.raven/agentpolicy-terra-stopping-return/none.log` and `speed.log`. The
unchanged command gate completed exit 1 in `gate.log`: replay controls passed,
but remaining policy differentials, allocation-failure coverage, worker
fixtures, full model/replay and negative controls are incomplete. Independent
review remains pending and the stage is unaccepted.

The historical Noko ACP design and typed-provider plan at
`.raven/durable/evidence.6pu_ekhj/noko/{design-docs/specs/design-aiagents-acp.md,impl-plans/active/p6-acp-agents-typed-providers.md}`
describe broader transports than this package implements; the actual Rust
`crates/ai-agents/noko-ai-agents/src/core/vendor.rs` lists 14 variants. Riela's
superseded routing design and completed plan under the corresponding `riela/`
evidence root, and `Sources/RielaAdapters/AgentGatewayNodeAdapter.swift`, are
historical comparisons. The reviewed replacement uses explicit Miko routes and
rejects unsupported transports rather than implicit discovery. Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` remains assigned to the
provider consumer: the recorded turn, cancellation and accounting fixture and
end-to-end outcome remain unresolved. See `design-review.md` for the other
exact IDs, alternatives, CLI differences and deferred capability decisions.
RC3 handover and accounting recovery, RC1, RC2, RC4 and RC5 recovery, and CLI,
GraphQL and restart consumer tests remain pending. Historical P6 close failure
`impl-plans/active/p6-plugin-host-catalog.md:325` and later reconciliation
`:1221` do not establish teardown or restart outcomes. The full `mise run test`
was not run because its PDF listener conflicts with the no-network constraint.


## Nested structured-output allocation (Terra; acceptance false)

`worker/result_test.odin:nested_invalid_approved_allocation_failures` sweeps
all allocations made when decoding an object and array in place of the required
boolean. Each injected failure reports out of memory without publishing a
partial decision; the uninjected input is rejected. The checked and optimized
worker suites passed with memory tracking, exit 0, in
`.raven/agentpolicy-nested-allocation.log`. The unchanged independent gate
exited 1 in `.raven/agentpolicy-nested-allocation-gate.log`: its partial
controls pass, but remaining policy differentials, complete allocation-failure
coverage, worker fixtures, full model/replay and negative controls remain open.
This increment covers one parser input and does not establish complete coverage.
Independent review remains pending; only the command and review gates can
accept the stage.

The prior source mapping and alternatives in `design-review.md` identify the
Noko Rust vendor catalog and Riela AgentGateway adapter under the respective
`.raven/durable/evidence.6pu_ekhj/` roots; explicit Miko routing replaces
implicit discovery. Excluded ID `vemna-feature:agent-gateway.md:15. Tests
(`Tests`)` remains assigned to the provider consumer's recorded turn,
cancellation and accounting fixture; the end-to-end outcome is unresolved.
No exclusion is inherited. RC1–RC5, including RC3 handover and accounting
recovery, remain consumer tests, as do CLI, GraphQL and restart coverage.
Historical P6 `impl-plans/active/p6-plugin-host-catalog.md:325` and its later
correction `:1221` require teardown and restart evidence. `mise run test` was
not run because its PDF listener conflicts with the no-network instruction.
# Terra: truncated structured result allocation checks

The reviewed design's Approved contract (design.md § result validation) requires
a complete object with exactly one decoded `approved` boolean; parser memory
failure must not publish a decision. `worker/result_test.odin` now tests two
truncated objects, including one cut off after a boolean, and independently
fails each allocation observed on each parse. Both invalid input and injected
failure leave the decision unpublished. The allocator-tracked worker suite
passed 45 tests in each of checked and optimized modes, exit 0; full log:
`.raven/agentpolicy-truncated-allocation-test.log`. This is parser-level
evidence, not a complete worker allocation sweep.

The command gate and independent review remain open; the previous gate log
`.raven/agentpolicy-nested-allocation-gate.log` exited 1 and was not rerun for
this increment. RC3 usage and handover, RC1, RC2 and RC4 recovery and CLI,
GraphQL and restart consumer tests remain pending. P6 plugin-host historical
close failure at `p6-plugin-host-catalog.md:325` and later correction at
`:1221` still require consumer teardown/restart evidence. No exclusion is
accepted by this test. The no-network constraint prevents the full
`mise run test` listener suite.

## Command gate completion (Terra; command gate PASS, acceptance false)

`check.py` is now the complete independent command gate instead of a partial
replay control with a hard-coded failure. In one foreground run it executes:
the Lean proof audit (`scripts/verify-design.sh agentpolicy check`, 1743
declarations / 737 theorems); all five Lean/Odin differentials in both modes
(1080 assessments + 160 settlements, 1372 clock decisions, 16807 three-sample
sequences, 343 stream-byte bounds, 49 event-count bounds); dependency
boundary checks for `odin/agentpolicy`, `replay` and `worker`; the native
suites `odin/agentpolicy` (67), `worker` (45), `worker/integration` (33
offline Claude/Codex fixture tests including eleven allocator sweeps) and
`transitiontest` (7) in `-o:none` and `-o:speed` with vet and bad-memory
tracking; Quint `check`, 19 directed Rust-backend runs, and the seeded
1000-trace run (`safe`, seed 12345) replayed through the production replay
package (`RAVEN_RUNNER=odin/agentpolicy/replay`, leaks=0); the eleven
pristine/mutant/restored trace controls; and two production-code mutant
controls built from a scratch copy (`charged` and `published` in
`lifecycle.odin`), each failing at its predicted step/field and passing
again when restored. The gate also rebuilds the Claude fixture binary from
`vendor/miko/claude/tests/fixture/main.odin` and recreates its scenario
workspaces under `.raven/agentpolicy-fixtures/`, so the integration suite is
reproducible from checked-in sources. Final foreground run exited 0
(`PASS: agentpolicy command gate ...`, `GATE-EXIT 0`); complete log
`.raven/agentpolicy-terra-session/gate3.log`, per-stage logs under
`.raven/agentpolicy-check/control.suf1o3oj/`. An earlier run in this session
exited 1 at the mutant copy step (`vendor/miko/lean-odin` dangling symlink);
the copy now uses `symlinks=True` (log `.raven/agentpolicy-terra-session/gate2.log`).

No production `.odin` behavior changed in this increment: the audit against
`design.md` found admission, grant/lifecycle, worker settlement (10-row
precedence), accounting and assessment already implemented and covered
above. Source mappings, the 14-vendor inventory and replacement decisions
remain in `design-review.md` (Noko `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`
and Riela `Sources/RielaAdapters/AgentGatewayNodeAdapter.swift` under the
`.raven/durable/evidence.6pu_ekhj/{noko,riela}/` roots). Excluded ID
`vemna-feature:agent-gateway.md:15. Tests (`Tests`)` (gate `provider`) now has
package fixture evidence (scripted Claude/Codex turns, cancellation, one
charge) but its end-to-end provider-consumer outcome remains unresolved; no
exclusion is inherited. RC3/RC5 local boundaries are covered by the package
checks above; RC3 handover/usage recovery, RC1, RC2, RC4 and RC6/RC7 host
tests, and CLI, GraphQL and restart consumer coverage remain pending
downstream. P6 historical `p6-plugin-host-catalog.md:325` (later correction
`:1221`) and `p6-server-http-graphql.md:903` (corrections `:905`, `:969`)
still require teardown/restart and CLI/GraphQL parity evidence outside this
package. `mise run test` was not run because its PDF listener conflicts with
the explicit no-network scope. Independent implementation review is pending;
only the review gate can accept this stage.

## Review retry: F1-F5 closure (Terra)

F1: `check.py` passes explicit `--require`/`--forbid` to `deps.py` and
asserts exact stdout closures for `odin/agentpolicy`, `replay`, `worker`;
`prod-published` runs pristine/mutant/restored against
`traces['final-stop-published']` with restore-build exit asserted; all
checked-in `replay/tests/*.itf.json` traces execute; `tests/settlement_controls.py`
runs; replay has no LEGACY_FIELDS/EVENT_FIELDS fallback (exact full schema,
malformed missing/extra/unknown-op traces rejected at decode).

F2: `model.qnt` and `replay/main.odin` model verdict, latched cause,
`cleanup_failed`, `grant_state` (Fresh/Held/Spent), transition acceptance,
`finish_refusal/truncated/unverified/tool/cleanup/invalid_usage/oom/primary/
contract0/contract2`, two owners and two serials, tiny caps
(`max_events=2`, `max_bytes=3`, deltas 0/1/2), and independent
`dispatches`/`finishes`/`stutter_ok` history witnesses in `safe`.

F3: fixtures record independent `launches` markers; denied calls assert
0 launches and admitted turns 1 (Codex denial matrix, Claude wrapper
denial); Codex prompt-escape/fragmented/interleaved/foreign-id/early-usage/
ACK-EOF/tool-request/late-success/abnormal-exit/usage-zero/no-usage/blocked-write
scenarios and all 13 Claude vendor scenarios run through `worker.execute`
with exact usage/callback-order assertions; post-return and startup
withdrawal, progress-sink reentry, sentinel non-disclosure, slow
`ignore_term`/`group_holder` teardown (FD baseline, PGID death polled
bounded 5s for zombie reaping, no late callbacks), and real-fixture
event/stream cap vs cap+1 are covered.

F4: `worker/execute.odin` maps nil grant, nil control and
`Grant_State.Invalid` (unissued `Grant{}`) to `.Missing_Authority` before
the `.Duplicate` check, with unit tests; `now_ms` uses integer
nanoseconds (negative delta saturates to `max(u64)` expiry) instead of
float conversion.

F5: `admission_test.odin` exercises all 14 vendors × outputs/operations,
single-field authority/flag/ceiling flips, Claude `.Approved` and
non-empty `codex_home` rejection, `features!=0` and `tools=.ShellReadonly`;
`assessment_test.odin` exercises all 6 eligible providers across source
families, unsupported pairs, invalid enum ordinals, unknown
`Credit_Field` bits, `duration_s==0`, and `.Billing_Cycle`.

Remaining gaps unchanged: RC1/RC2/RC4/RC6/RC7 host, CLI, GraphQL and
restart consumer coverage, P6 service gates, and the 12 blocked
transports stay downstream. No exclusion is inherited; acceptance remains
the independent review gate's decision.
