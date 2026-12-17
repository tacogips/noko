# Independent test status

## Remaining consumer differentials, 2026-12-17

The consumer now also compares the exact 1,048,576-byte source ceiling
(runs on both runners) against the 1,048,577-byte `Limit` rejection,
all five cross-wave join tails from `flowrun/tests/check.py` as exact
`Role_Conflict` rejections, and advisory plans fed invalid (empty and
4097-byte) agent output, which fails settlement on both runners without
selecting the advisory fallback. Checked and optimized consumer runs
report `inspect=12 pure=30 agent=18 wave=4 reject=48 ext=7 preflight=2 conc=1`,
exit 0 (`.raven/flowplan-terra-consumer-remain1.log`); `check.py`
exited 0 in both modes including replay and mutation controls
(`.raven/flowplan-terra-check-remain.log`). The integrated
`mise run test` outcome remains the recorded exit 1 at `test:aicli`
pty exhaustion in `.raven/flowplan-terra-suite-new.log`. RC,
replacement-gate, P6, CLI, GraphQL and restart consumers remain open;
independent gates have not accepted the stage.

## Consumer matrix completion, 2026-12-17

The executable consumer now inspects the issue-boundary fixture, compares
43 malformed inputs against `flowrun.plan_compile` with exact code, phase,
offset and related-location assertions (including the remaining
`flowrun/tests/check.py` shapes listed in `implementation.md`), and checks
unknown-field-plus-missing-grant rejection with zero driver starts.
Checked and optimized consumer runs report
`inspect=12 pure=29 agent=18 wave=4 reject=43 ext=6 preflight=2 conc=1`,
exit 0 (`.raven/flowplan-terra-consumer-new8.log`,
`.raven/flowplan-terra-speed-current.log`). Package tests passed 63 and
local tests 25 in both modes; `odin/flowplan/check.py` exited 0 in both
modes including replay and mutation controls
(`.raven/flowplan-terra-check-new.log`), and the design recheck exited 0
(`.raven/flowplan-terra-design-recheck.log`). The full foreground
`MISE_OFFLINE=1 mise run test` exited 1 after 788.74 seconds at
`test:aicli` (`pty.openpty` out of pty devices, outside this package);
complete log and final status are in `.raven/flowplan-terra-suite-new.log`.
It is not a passing integrated suite. The consumer gaps named there
(oversize-source differential, cross-wave join tails,
advisory-plus-invalid-output comparison) are closed by the next
increment above; all RC, replacement-gate, P6, CLI, GraphQL and restart
consumers remain open as recorded in `implementation.md`; independent
command and review gates have not accepted the stage.

## Fanout item boundary, 2026-12-17

`compile_fanout_item_boundary` exercises the public compiler with eight and
nine items in an otherwise executable local fanout. Eight compile; the ninth
returns no owner and reports `Count_Limit` in schema at the ninth item's byte
offset and full indexed path, without a related location. Both checked and
optimized package runs passed 51 tests with memory tracking (exit 0); complete
output and statuses are in `.raven/flowplan-terra-fanout-final.log`. This
package fixture leaves the remaining P1-1 matrix and CLI, GraphQL and restart
consumers open. RC1, RC2, RC5, RC6 and RC7 consumer checks remain pending.
Only the independent command and review gates can accept the stage.

## Public nesting ceiling, 2026-12-17

`compile_nesting_ceiling_precedes_trailing_syntax` independently checks that
the root object and 63 nested arrays reach schema validation, while opening a
64th array fails at its exact byte offset with a syntax-phase limit. Appending
invalid trailing syntax wins at depth 64, but cannot override the earlier
depth-65 limit. Both checked and optimized builds passed 50 tests with memory
tracking (exit 0); `.raven/flowplan-terra-depth.log` contains complete output.
This package fixture does not close the P1-1 consumer and boundary matrix or
the pending CLI, GraphQL and restart checks. RC1, RC2, RC5, RC6 and RC7
consumer recovery remains open, as do independent command and review gates.

## Terra workflow ID boundary, 2026-12-17

`compile_workflow_id_byte_boundary` compiles an otherwise valid local workflow
with 128- and 129-byte ASCII workflow IDs. The former succeeds; the latter
returns no plan and reports `Invalid_Id` in schema at the ID token, with the
source path and no related location. Checked and optimized package tests each
passed 47 tests with memory tracking, exit 0; the complete log is
`.raven/flowplan-terra-id-boundary-final.log`. This is one package boundary,
not the complete P1-1 dimension matrix. CLI, GraphQL and restart coverage,
and RC1, RC2, RC5, RC6 and RC7 consumer cases remain pending. Stage approval
remains subject to the independent command and review gates.

The foreground `MISE_OFFLINE=1 mise run test` exited 1 after 437.82 seconds;
the complete log and exit status are in `.raven/flowplan-terra-id-suite.log`.
The `test:cliargs` Quint Rust-backend tests reported QNT516 because release
v0.8.0 could not be fetched with the isolated HOME and restricted network.
This is a failed suite, not passing flowplan command-gate evidence.

## Execution allocation sweep, 2026-12-17

The production `local.execute` allocation-failure fixture now measures the
allocation count from its own completed run instead of assuming five, then
fails each observed allocation. Every failure must return out of memory, issue
no driver starts or joins, publish no output and release all allocations. The
baseline reaches the agent and joins it; its recoverable completion is Failed
because the fixture has no advisory policy. Checked and optimized local runs
each passed 25 tests, exit 0; complete output and commands are in
`.raven/flowplan-terra-dynamic-allocation-final.log`. The first checked run
failed because the new baseline expected success; that test assertion was
corrected, and its output is `.raven/flowplan-terra-dynamic-allocation.log`.
This package check does not cover CLI, GraphQL or restart, RC1, RC2, RC5,
RC6 or RC7 consumer recovery, or the remaining P1-1 parity, bounds and
concurrency matrix. Direct Lean/Odin differential checks and independent
command and review acceptance remain open.

## Atomic source export, 2026-12-17

The public `export_source` test checks every destination capacity below the
source length against a sentinel-filled buffer, then checks the exact-size
copy, bytes beyond the destination, caller-source mutation and release. The
compiled binding differs from the authored default; the export is exactly the
authored source. Checked and optimized package tests both exited 0; commands
and output are in `.raven/flowplan-export-check.log`. This is a package test,
not an independent SHA-256 vector or a CLI export test. RC1 pinned history,
RC2 question recovery, RC5 partial-write/restart and RC7 review convergence
remain pending consumer checks. CLI, GraphQL and restart coverage, the
independent `check.py`, differential matrix, mutation controls and command
and review gates remain open.
The full foreground offline suite exited 1 on the PDF CLI fixture's denied
AF_UNIX bind; `.raven/flowplan-export-suite.log` contains the complete output
and final status. The independent gate exited 2 because `check.py` is absent;
see `.raven/flowplan-export-gate.log`.

## Expiry before first issue, 2026-12-17

`local/execute_test.odin` advances the production runner's monotonic clock
from its initial sample to the exact elapsed budget before the first
scheduling check. The result is Timeout with zero issued steps, output,
driver starts, joins and waits. Checked and optimized package runs each
passed 15 tests with vet and bad-memory tracking; full commands and statuses
are in `.raven/flowplan-expiry-check.log` (exit 0). `deadline_ms` is an
elapsed budget, not a wall-clock timestamp. This RC5 package fixture does
not establish persisted expiry, partial-write recovery, CLI, GraphQL or
restart behavior. The independent `check.py`, differential matrix, mutation
controls, command gate and review gate remain open.
The foreground `MISE_OFFLINE=1 mise run test` exited 1 after 921.19 seconds:
`odin/pdfcli/tests/check.py:248` was denied an AF_UNIX socket bind. Complete
output and final status are in `.raven/flowplan-expiry-suite.log`. The
independent `python3 -B odin/flowplan/check.py` retry exited 2 because the
file is absent; see `.raven/flowplan-expiry-gate.log`.

## Cancellation before first issue, 2026-12-17

`local/execute_test.odin` calls the production bridge and real runner with
cancellation already visible. The expected result is Cancelled, zero issued
steps, empty output, and no driver starts or joins. Checked and optimized
builds each passed 13 tests, exit 0, with vet and bad-memory tracking; the
complete commands, seeds and output are in `.raven/flowplan-precancel-check.log`.
This package fixture contributes to RC5's pre-dispatch cancellation boundary;
it does not establish deadline expiry, partial writes or recovery after restart.
The independent `check.py`, semantic mutation controls, concurrent completion
comparisons and CLI, GraphQL and restart consumer checks remain open.
The independent `python3 -B odin/flowplan/check.py` retry exited 2 because
the script is absent; `.raven/flowplan-precancel-gate.log` records the result.
The foreground offline `mise run test` exited 1 after 1113.13 seconds:
`odin/pdfcli/tests/check.py:248` received `PermissionError` binding an AF_UNIX
socket. Full output and final status are in `.raven/flowplan-precancel-suite.log`.

## Cancellation racing completion, 2026-12-17

`local/execute_test.odin` completes an agent job successfully inside the
driver and then reports cancellation before the runner can settle it. The
real runner returns Cancelled without publishing output, joins the job once,
and retains the borrowed prompt through join. Checked and optimized runs each
passed 12 local tests with vet and bad-memory tracking (exit 0 each; seeds
92455693142234 and 92494854089858). Commands and complete output are in
`.raven/flowplan-race-check.log`. This deterministic package fixture does not
establish concurrent worker scheduling, CLI, GraphQL or restart behavior.
The independent command and review gates remain open.

## Deadline drain, 2026-12-17

`local/execute_test.odin` drives the real runner with a fake clock to expiry
after an agent starts. It checks that stop is requested before the one physical
join, the borrowed prompt remains intact, and a successful completion during
join cannot replace the timeout or publish output. Checked and optimized tests
each passed 10 tests with vet and bad-memory tracking (exit 0 each); complete
commands, output and statuses are in `.raven/flowplan-terra-deadline-check.log`.
This is one deterministic package fixture, not the RC5 zero-launch expiry,
partial-write, restart or CLI/GraphQL consumer coverage. The independent
`check.py`, differential and mutation controls, and stage gates remain open.
The foreground full suite was interrupted after several minutes without
output in the AI CLI stage (wrapper exit 130, child status not recorded);
`.raven/flowplan-terra-deadline-suite.log` is incomplete, not a passing check.

## Advisory terminal outcomes, 2026-12-17

`local/execute_test.odin` now drives failed, cancelled, timed-out,
out-of-memory and internal driver completions through `local.execute` and
the real flowrun runner with an advisory policy. Each remains terminal,
produces no output, consumes two steps and joins the started job once; the
observed disposition is retained. The existing recoverable case checks the
fallback path. Checked and optimized local tests each passed eight tests with
vet and bad-memory tracking (exit 0; seeds 89128982156133 and 89151353052218).
Complete output and individual exit statuses: `.raven/flowplan-terra-outcomes-final.log`.
The first checked run passed but its wrapper exited 1 due to a read-only zsh
variable; see `.raven/flowplan-terra-outcomes.log`.

This is package-level evidence only. It does not cover CLI, GraphQL, restart,
RC1–RC4 consumers, concurrency or the missing independent `check.py` and
negative controls. The stage remains unaccepted.

The full `MISE_OFFLINE=1 mise run test` was interrupted after output stopped
following the offline adapter consumer. The foreground session exited 130;
the wrapper did not record a child exit. Its incomplete output is
`.raven/flowplan-terra-outcomes-suite.log`, and is not a passing suite.

## Local view independent checks, 2026-12-17

`local/view_test.odin` now checks reversed branch declaration order, exact
matching and fallback after the compiler plan has been released, and injects
failure at each allocation made by the production view builder. Each failure
returns Out_Of_Memory with no owned allocation left. Both checked and optimized
Odin tests passed three tests with vet and bad-memory tracking (exit 0; seeds
85420401897778 and 85444730649212). The complete foreground log is
`.raven/flowplan-local-independent-final.log`. An initial wrapper attempt
passed the checked tests but exited 1 due to a read-only shell variable; its
log is `.raven/flowplan-local-independent-20261217.log`.

These checks exercise the unadmitted descriptor only. `local.execute`, stable
per-job projection, physical join, executable runner comparison and the
independent `check.py` differential and mutant controls remain missing. The
existing model and production replay do not establish execution parity. RC1–RC4
and the CLI, GraphQL and restart consumers remain pending as described in
implementation.md. The full `MISE_OFFLINE=1 mise run test` retry was interrupted at the AI CLI
stage after it stopped producing output; the foreground wrapper exited 130.
Its captured log and terminal status are in
`.raven/flowplan-terra-view-suite-final.log`; this is not a passing suite.
The prior complete retry exited 1 on the sandbox-denied PDF CLI AF_UNIX bind
as recorded in `.raven/flowplan-terra-bridge-offline-verification.log`.

## Public compile allocation failures, 2026-12-17

Added a test that first counts allocations in a successful public compile, then
fails each allocation in turn. Each failure must report Out_Of_Memory, return a
zero owner and release all successful allocations. The checked native run passed
28 tests (exit 0); complete output is in `.raven/flowplan-allocation-test.log`.
The offline integrated `mise run test` was interrupted during the AI CLI stage
after it stopped producing output; the foreground wrapper exited 130 and the
suite child status was not recorded. See `.raven/flowplan-terra-allocation-suite.log`;
this is not a passing suite. Real-runner bridge, executable comparison consumer,
and independent `check.py` remain outstanding.

## Execution accessors, 2026-12-17

Added a production API test for all five nonrecoverable causes and for
rejecting each execution accessor after release. The checked Odin run passed
27 tests (exit 0, seed 80971757234708); complete output is in
`.raven/flowplan-terra-accessors.log`. The integrated `MISE_OFFLINE=1 mise
run test` was interrupted after the offline adapter consumer passed; its
terminal status was not captured. Its incomplete output is in
`.raven/flowplan-terra-suite-current-final.log` and is not passing evidence.
The real runner bridge, executable comparison consumer, and independent
`check.py` including differential, allocation-failure, and mutation controls
remain outstanding. The compiler, model, and production replay now exist;
older entries below describe earlier states.

## Malformed token ordering, 2026-12-17

Added scanner cases for missing separators, invalid object keys, mismatched
containers and trailing values, both with a full tape and with exhaustion
before the malformed token. Both checked and optimized Odin runs passed all
nine helper tests (exit 0 each). `MISE_OFFLINE=1 mise run test` progressed
through the design gates, Miko, cliargs and adapter stages, then was interrupted
after the AI CLI stage stopped producing output; terminal exit 130. The complete
captured output and statuses are in `.raven/flowplan-token-order-verification.log`.
This is not a passing integrated suite.

The first missing production dependency remains owned plan construction and
declaration collection in `odin/flowplan`; the scanner does not publish a plan.
Consequently production replay, allocation-failure testing, runner comparison
and independent differential and mutation controls cannot yet exercise the
reviewed contract. No acceptance claim is made.

## Independent verification, 2026-12-17

The eight existing scanner and binding helper tests passed in checked and
optimized modes with vet and bad-memory tracking (exit 0 each). The Quint
model check passed (exit 0). Building the production replay failed (exit 1)
because `odin/flowplan/replay` does not exist. The complete foreground log,
commands, seeds, and statuses are in `.raven/flowplan-independent-current-final.log`
(overall exit 1). The compiler, admission API, runner bridge, executable
comparison consumer, and replay remain absent; these results do not establish
the workflow contract. No full suite was run in this verification.

## Independent verification, latest handoff

The eight existing helper tests passed in checked and optimized modes, each
with vet and bad-memory tracking (exit 0); the Quint model check also exited 0.
The replay check exited 1 because `odin/flowplan/replay` is absent. Complete
foreground output, seeds and individual statuses are in
`.raven/flowplan-independent-latest-foreground.log` (overall exit 1).
These checks do not verify the missing compiler, admission, runner bridge,
consumer, or production replay. Differential, allocation-failure and mutation
controls for those production decisions remain unavailable. The integrated
suite was not rerun; the latest implementation run exited 124.

## Binding failure check, 2026-12-17

Added a check that a missing required binding leaves the pool, cursor and
output spans unchanged after an earlier binding was resolved. Eight helper
tests passed in each of the checked and optimized modes (exit 0 each); complete
output is in `.raven/flowplan-binding-failure-verification.log`.
`MISE_OFFLINE=1 mise run test` was interrupted while running the cliargs
checks (terminal exit 130); `.raven/flowplan-binding-suite.log` contains the
captured output. It is not a passing suite. The compiler, admission, bridge,
consumer and production replay remain absent, so this is not acceptance
evidence for the workflow contract.

## Parser token-range check, 2026-12-17

Added a native check for nested container subtree ranges and UTF-16 surrogate
pair decoding. The seven existing and new helper tests passed with bad-memory
tracking and vet in both `-o:none` and `-o:speed` modes (exit 0 each). The
subsequent `.raven/raven quint check odin/flowplan/model.qnt` exited 1 because
the model does not exist. Seeds, complete output and statuses are in
`.raven/flowplan-test-current.log` (overall exit 1). These parser checks do not
test the missing compiler, admission, execution bridge, or replay.
`MISE_OFFLINE=1 mise run test` was interrupted after it stopped producing
output following the offline adapter consumer; the foreground command exited
130. The incomplete output and status are in
`.raven/flowplan-test-suite-current.log`; it is not a passing suite.

Latest independent verification: the six scanner and binding helper tests
passed with `-vet`, bad-memory tracking and one thread in both `-o:none`
(seed 65397867054287, exit 0) and `-o:speed` (seed 65418438825755, exit 0).
The Raven Quint check exited 1 because `model.qnt` is absent. Exact commands,
complete output and statuses are in
`.raven/noko-flowplan-terra-verification-20261217-current.log`. These checks
do not cover the missing compiler, admission API or runner bridge. The
integrated suite was not rerun for this verification.

Fresh foreground independent verification: the six existing scanner and binding
helper tests passed with `-vet`, bad-memory tracking and one thread in both
`-o:none` (seed 64872054708459, exit 0) and `-o:speed` (seed 64895086693713,
exit 0). `.raven/raven quint check odin/flowplan/model.qnt` exited 1 because
that file is absent. Complete commands, output and individual statuses are in
`.raven/noko-flowplan-terra-foreground-20261217.log`. These helper tests do not
verify compilation, admission, runner parity or the proof-to-code boundary.
The integrated suite was not rerun: the latest implementation attempt reported
that it attempted an evaluator network fetch, which this task forbids.

Latest scanner boundary checks: six helper tests passed in both `-o:none`
(seed 63620744241344) and `-o:speed` (seed 63643736892941), with
`-vet`, bad-memory tracking and one test thread; both exited 0. They cover
nesting and token limits, syntax precedence, invalid UTF-8 and malformed
numbers, alongside existing helper tests. Complete commands and output:
`.raven/noko-flowplan-terra-boundaries.log`.

`MISE_OFFLINE=1 mise run test` was interrupted at `test:aicli` after no
further output; terminal exit 130. Complete captured output and status:
`.raven/noko-flowplan-terra-boundaries-suite.log`. This is not a passing
suite. The compiler, bridge, model, replay and independent acceptance checks
remain absent; scanner tests do not establish their behavior.

Latest foreground retry: the four existing helper tests passed in both
`-o:none` and `-o:speed` with bad-memory tracking (each exit 0). Full output
and statuses: `.raven/noko-flowplan-independent-latest.log`. These tests do
not exercise a plan compiler or runner bridge. `MISE_OFFLINE=1 mise run test`
exited 1 when the PDF CLI test's AF_UNIX socket bind was denied by the sandbox;
the complete output and final status are in
`.raven/noko-flowplan-independent-suite-latest.log`. The requested production
contract and independent acceptance checks remain incomplete.

Fresh foreground verification: the four existing helper tests passed in both
`-o:none` and `-o:speed` with bad-memory tracking (each exit 0). `mise run test`
exited 1 in the cliargs Quint tests because the evaluator attempted a release
fetch and failed. Full commands, output, seeds and statuses are recorded in
`.raven/noko-flowplan-terra-fresh.log`. These results do not verify the absent
plan compiler, runner bridge, production replay or acceptance contract.

Current independent run: the four scanner and binding helper tests passed in
both `-o:none` and `-o:speed` with bad-memory tracking (each exit 0). Complete
output and individual statuses: `.raven/noko-flowplan-independent-current.log`.
These tests cover private helpers only, not the approved workflow contract.

`mise run test` with offline settings exited 1: the PDF CLI test attempted an
AF_UNIX socket bind, which the sandbox denied. The complete foreground log and
final status are in `.raven/noko-flowplan-independent-suite-current.log`.
The production compiler, admission API, real-runner bridge, model and replay
remain absent, so independent acceptance, allocation-failure and mutation
controls cannot be performed on the requested production decisions.

Latest foreground verification: the two existing scanner tests passed in both
`-o:none` and `-o:speed` modes, each with exit 0 and bad-memory checking
enabled. The complete output and individual exit statuses are in
`.raven/noko-flowplan-terra-verification.log`. This verifies only those scanner
cases; it does not verify the absent compiler, admission API, or runner bridge.

Terra scanner-only checks: `mise exec -- odin test odin/flowplan -vet
-o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`
completed with exit 0 (two tests, seed 57747504502375); complete log:
`.raven/noko-flowplan-tape-test.log`. These cases do not test the missing
compiler, admission, or runner bridge. `mise run test` completed with exit 1;
`.raven/noko-flowplan-terra-suite.log` records the complete run. The PDF CLI
check failed when the sandbox denied an AF_UNIX socket bind. Neither result
establishes acceptance of flowplan.

Blocked: the approved flowplan design and fixed Lean proof are present, but the
production compiler, checked flowrun bridge and executable consumer are absent.
There is no production decision API to exercise in Odin tests, Quint replay,
Lean/Odin differential checks or mutation controls. No flowplan behavior or
coverage is claimed. The implementation must land before these checks can be
written and run independently.

The earlier baseline in `.raven/noko-flowplan-implementation-test.log` was
interrupted (exit 130) and is not a passing check. The independent integrated
suite is recorded in `.raven/noko-flowplan-independent-test.log`; its final
status is recorded at the end of that log. The existing suite alone cannot
verify the absent package.

Fresh independent native check: `mise exec -- odin test odin/flowplan -vet
-o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-out:$PWD/.raven/flowplan-independent-native` exited 1 because the package
contains no `.odin` files. Complete log:
`.raven/noko-flowplan-independent-native.log`. The check used an isolated
checkout-hashed temporary directory, which was removed after the command.
No production behavior, model replay, differential testing, allocation-failure
coverage, or mutation controls could be verified.

Terra retry: the same foreground native command exited 1 on the empty package.
The complete log is `.raven/noko-flowplan-terra-native.log`; the command used
checkout-hashed isolated scratch and removed that run directory afterward.
No new production behavior or test coverage is claimed.

Latest independent retry: both `-o:none` and `-o:speed` native test commands
exited 1 because `odin/flowplan` contains no Odin files. Their complete output
and individual exit statuses are in `.raven/noko-flowplan-terra-retry-check.log`.
The run used checkout-hashed scratch under `/private/tmp` and cleaned it up.
The missing implementation still blocks production decision tests, replay,
differential checks, allocation failures, and semantic mutation controls.

Current independent retry: native tests with `-o:none` and `-o:speed` each
exited 1 because the package still contains no Odin files. Complete commands,
output, and individual exit statuses are in `.raven/noko-flowplan-terra-current.log`.
Checkout-hashed temporary scratch was cleaned after the foreground run. These
failures do not establish coverage of the approved compiler or runner bridge.
Independent verification on 2026-12-17: `mise exec -- odin test odin/flowplan`
with `-vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1` passed all six existing scanner and binding helper
tests in both `-o:none` and `-o:speed` modes (each exit 0); output binaries were
`.raven/flowplan-terra-none` and `.raven/flowplan-terra-speed`. Complete output
and individual statuses are in `.raven/noko-flowplan-terra-independent-current.log`.
These are not acceptance
tests for the plan contract. The compiler, admission and runner bridge are
absent, as are `model.qnt`, `replay`, `check.py`, `local` and `consumer`;
production differential, allocation-failure, replay and mutation checks remain
blocked. No integrated suite was run in this verification attempt.


Independent verification on 2026-12-17: the six existing scanner and binding
helper tests passed in each of the checked `-o:none` and `-o:speed` modes with
`-vet`, bad-memory checking and one test thread. Both commands and the wrapper
exited 0; the complete log is `.raven/noko-flowplan-terra-verify-current.log`.
Checkout-hashed temporary scratch was cleaned. These helper checks do not verify
the missing compiler, admission, runner bridge, consumer or model. No full
suite was run in this verification attempt.

## Independent verification, 2026-12-17

Foreground commands and complete output: `.raven/flowplan-terra-verification-current.log`.
The checked and optimized Odin helper tests each passed six tests (exit 0).
`.raven/raven quint check odin/flowplan/model.qnt` failed (exit 1): the model
file is absent. `MISE_OFFLINE=1 mise run test` was terminated at the 120-second
bound during the design-gate task (exit 124); it is not a passing suite.

These helper tests do not verify compilation, admission, execution, allocation
failure behavior, or parity with the real runner. The production compiler and
bridge and the required model, replay, consumer and independent check remain
absent. No acceptance claim can be made.

## Independent verification, latest retry

The existing six scanner and binding helper tests passed in both `-o:none`
(seed 68817206759216) and `-o:speed` (seed 68852460503736), each exit 0,
with vet, bad-memory tracking and one test thread. The Raven Quint check
exited 1 because `odin/flowplan/model.qnt` does not exist. Complete foreground
output and individual statuses are in `.raven/flowplan-terra-latest-verification.log`.
Checkout-hashed scratch was cleaned. These checks do not verify the missing
compiler, admission API, runner bridge or consumer. Production replay,
differential tests, allocation-failure tests and semantic mutation controls
remain blocked. The integrated suite was not rerun in this retry.

## Independent verification, current handoff

The existing six scanner and binding helper tests passed in both `-o:none`
(seed 69697060814307) and `-o:speed` (seed 69733222763094), with vet,
bad-memory tracking and one thread; each exited 0. The Raven Quint check
exited 1 because `odin/flowplan/model.qnt` is absent. The complete foreground
log, commands and statuses are in `.raven/flowplan-terra-current-evidence.log`;
the wrapper exited 1. The run used checkout-hashed temporary scratch and
cleaned that run directory.

These tests do not exercise the missing plan compiler, admission API, real
runner bridge or executable consumer. Production replay, differential tests,
allocation-failure checks and semantic mutation controls remain blocked. No
integrated suite was run in this verification: no production changes were
made, and the prior suite attempts recorded above did not pass.

## Independent verification, current retry

The six existing helper tests passed in both `-o:none` (seed 70003296476545)
and `-o:speed` (seed 70045439031670), with vet and bad-memory checking; each
exited 0. The Raven Quint check exited 1 because `model.qnt` is absent; the
wrapper also exited 1. Complete foreground output and statuses are in
`.raven/flowplan-terra-final-check.log`. These tests cover scanner and binding
helpers only. The production compiler, admission API, runner bridge and
consumer are absent, blocking production replay, differential and allocation
failure checks and semantic mutation controls. The integrated suite was not
rerun in this retry.

## Independent verification, current model

The seven existing helper tests passed with vet, bad-memory checking and one
thread in both `-o:none` (seed 70940436267529) and `-o:speed` (seed
70975847702101); each exited 0. `.raven/raven quint check
odin/flowplan/model.qnt` also exited 0. Complete foreground output and
individual statuses are in `.raven/flowplan-terra-current-check.log`.

The model is now present, correcting the earlier status entries above. Its
successful check does not establish correspondence to production behavior:
the compiler, admission API, runner bridge, consumer, replay and independent
acceptance checks are still absent. The integrated suite was not rerun; the
latest implementation attempt recorded a timeout.

Independent verification (2026-12-17): both `odin test odin/flowplan` modes
(`-o:none` and `-o:speed`, with vet and bad-memory checking) passed seven helper
tests each, and `raven quint check odin/flowplan/model.qnt` exited 0. The replay
check exited 1 because `odin/flowplan/replay` is absent; `check.py` is also absent.
The overall verification exited 1. Full output and individual exit statuses are
in `.raven/flowplan-independent-turn.log`. These checks do not establish the
compiler, runner parity, allocation-failure behavior, or mutation controls.

## Terra execution preflight, 2026-12-17

`local/execute_test.odin` now drives the public `execute` boundary with
simultaneous invalid run identity, limits and missing authority. It asserts
run identity, deadline and step limit precedence in turn, followed by denial,
and checks zero driver starts and joins. Both `-o:none` and `-o:speed` runs
passed seven local tests with vet, memory tracking and one thread (exit 0;
seeds 87689157619690 and 87723125975503). Complete foreground output and
statuses: `.raven/flowplan-terra-preflight-check.log`.

This is package-level preflight coverage, not the full multi-fault matrix or
an independent executable comparison. RC5 still needs a fake-clock expiry
consumer with zero launches and restart/uncertain-effect tests downstream;
RC1–RC4 and RC6–RC7 consumer tests remain open. The required `check.py`,
Lean/Odin differential vectors and pristine-mutant-restored controls remain
missing. The command and review gates have not accepted this stage.

The foreground `MISE_OFFLINE=1 mise run test` retry exited 1 after 889.49
seconds. `odin/aicli/tests/check.py:37` could not create its temporary
fixture under the checkout-specific Odin build directory due to
`PermissionError`. The command's TMPDIR was private, but the checkout build
root override was used only when resolving scratch and was not exported to
the suite; a retry must export `ODIN_BUILD_ROOT=/private/tmp/flowplan-odin`
for its children. Complete output and final status are in
`.raven/flowplan-terra-preflight-suite.log`. This is not a passing suite;
the earlier complete run independently recorded the PDF CLI socket denial
in `.raven/flowplan-terra-suite-current.log`.

The foreground `MISE_OFFLINE=1 mise run test` retry exceeded its 180-second
bound and exited 124; the suite did not finish. The captured output and wrapper
status are in `.raven/flowplan-race-suite.log`. This is not passing suite evidence.

## Terra consumer ownership and rejections

The checked and optimized executable consumer each passed twelve existing
real-runner comparisons with the compiled source overwritten before execution,
and five independently expected compiler rejections. Complete commands and
statuses are in `.raven/flowplan-consumer-increment.log` (both exit 0). The
first attempted cycle fixture used an invalid pass entry and correctly received
`Invalid_Entry`; `.raven/flowplan-consumer-diagnosis.log` records that exit 1.
The corrected literal-entry cycle is rejected as `Cycle`.

The integrated `mise run test` timed out after 60 seconds, wrapper exit 124;
`.raven/flowplan-consumer-suite.log` is incomplete and is not a passing check.
The independent package gate, full differential and negative controls, and
consumer integrations remain pending as described in implementation.md.
# Independent gate retry, 2026-12-17

`mise exec -- python -B odin/flowplan/check.py` exited 0; its full log is
`.raven/flowplan-terra-independent-retry.log`. Checked and optimized local,
replay and consumer checks passed. Four isolated route-arm, same-size output,
requirement and precedence mutations each produced their predicted mismatch
between pristine and restored passes. Detailed logs are in
`.raven/flowplan-check.85m24gg8/` and `.raven/flowplan-controls.0wzfcdl_/`.
This script does not yet execute Lean/Odin boundary vectors or the full
reviewed differential matrix; these checks and stage acceptance remain open.

The foreground `mise run test` retry was interrupted after several minutes of
silence in AI CLI. Its child exit was not recorded; the incomplete output is
`.raven/flowplan-terra-independent-suite.log`, and it is not a passing suite.


## Semantic precedence control retry

The precedence mutant now changes the scanner gate for trailing input, allowing
`badTail` to reach missing-parent resolution, instead of relabeling a syntax
diagnostic. The Raven-generated witness checks the exact `syntax` versus
`missingParent` mismatch and requires pristine and restored runs to pass. All
four isolated controls exited 0; complete output and evidence paths are in
`.raven/flowplan-semantic-controls.log`. This control demonstrates sensitivity
to one phase-order regression; it does not complete the precedence matrix.

The independent `check.py` retry was interrupted during optimized local tests;
its child exit was not recorded and `.raven/flowplan-semantic-control-check.log`
is incomplete. The Lean/Odin vectors and broader consumer matrix remain open.

The foreground `MISE_OFFLINE=1 mise run test` retry was interrupted during
the repository design/proof gate. The wrapper did not record a child exit;
`.raven/flowplan-semantic-suite.log` is incomplete and is not a passing suite.
The earlier complete suite failure at the denied PDF CLI AF_UNIX bind remains
recorded in `.raven/flowplan-review-suite.log` (exit 1).
# Prefix projection vector retry

The production `project` API accepts a 4096-byte prefix with a 4096-byte
input, as required by `vector_limits_and_projection`. The checked and
optimized `odin test odin/flowplan` runs each passed 34 tests with vet and
bad-memory checking; both exited 0. Complete output and statuses are in
`.raven/flowplan-prefix-additional-retry.log`. The first wrapper stopped on
zsh's read-only `status` variable after its checked run; its partial output is
`.raven/flowplan-prefix-additional.log`. This one case is not the complete
Lean/Odin differential check or stage acceptance.


## Terra branch-vector retry

`lean_branch_public_vectors` exercises both branch declaration orders, exact
and fallback routes, and all three invalid guard pairings through the public
compiler and router. Checked and optimized runs each passed 38 tests, exit 0;
see `.raven/flowplan-terra-branch-vectors-retry.log`. This is package evidence,
not a complete Lean/Odin differential gate. The full suite was interrupted in
AI CLI, wrapper exit 130; `.raven/flowplan-terra-branch-suite.log` is incomplete.
The issue-limit vectors, zero-prefix reconciliation, consumer matrix and
independent command and review acceptance remain open.

## Session 3 independent boundary increment

`local/execute_test.odin` now checks nil, zero and released plan handles,
missing `now_ms`, and a malformed grant on a pure plan through `execute`.
The checked local run passed 19 tests (exit 0; complete log
`.raven/flowplan-session3-local.log`). `check.py` exited 0, including checked
and optimized local tests, replay, consumer and four pristine/mutant/restored
controls; complete log `.raven/flowplan-session3-check.log`, with detailed logs
under `.raven/flowplan-check.dikdzvqk/`. These are package checks, not stage
acceptance. The prior independent rejection in `review.md` remains open: the
executable comparison and adversarial matrix are incomplete. The current
issue-limit and incoming projection vector tests postdate that review and need
independent review. RC2, RC5 and RC7 require their pending consumer tests;
CLI, GraphQL and restart coverage remain pending as documented in `review.md`.

The foreground `MISE_OFFLINE=1 mise run test` attempt was interrupted after
stalling in `test:aicli`; the session ended on SIGINT without a recorded child
exit status. `.raven/flowplan-session3-suite.log` contains its captured output,
but is not a completed passing suite. The prior complete suite failure at the
sandbox-denied PDF CLI socket is recorded in `review.md`.

## Session 3 independent output-oracle increment

The real `flowrun.run` and `local.execute` consumer comparisons now check five
independent exact output and issue-count oracles, including reordered fields,
eight escaped/repeated fanout items, convergence and sequential waves. Both
checked and optimized builds and executions exited 0; complete commands and
statuses are in `.raven/flowplan-session3-oracle-final.log`. The full consumer
matrix and independent review remain open. `MISE_OFFLINE=1 mise run test`
completed with exit 1 because the AI CLI fixture could not create a directory
under the sandbox-denied build root; complete log
`.raven/flowplan-session3-oracle-suite.log`. Export a writable
`ODIN_BUILD_ROOT` on retry. This package evidence does not cover CLI, GraphQL
or restart consumers.

## Session 3 gate synchronization

Updated `check.py` to expect the expanded consumer’s 23 comparisons and five independent byte oracles. `MISE_OFFLINE=1 mise exec -- python -B odin/flowplan/check.py` exited 0 with writable checkout-hashed scratch. Both local, replay and consumer modes and four mutation controls passed. Complete output and final status: `.raven/flowplan-session3-terra-gate.log`; individual logs: `.raven/flowplan-check.257_hv2s/`. This does not resolve the pending consumer and adversarial matrix or the review rejection.

The foreground `mise run test` retry exported `ODIN_BUILD_ROOT=/private/tmp/flowplan-odin` and timed out after 300 seconds during repository design/proof checks, exit 124. Complete captured output and wrapper status: `.raven/flowplan-session3-terra-suite-retry.log`. It is not a passing suite. CLI, GraphQL and process-restart consumers and RC2, RC5 and RC7 end-to-end checks remain pending; the stage is unapproved.

## Capability preflight retry

`local/execute_test.odin` checks the 64/65 dependency boundary and the
count, invalid ID, duplicate ID and unknown-role precedence ladder through
`local.execute`, including related duplicate indices and zero clock calls on
rejection. Checked and optimized local tests each passed 22 tests (exit 0),
complete log `.raven/flowplan-capabilities-test.log`. The foreground repository
`mise run test` exited 1 at the sandbox-denied PDF CLI AF_UNIX socket fixture;
complete log `.raven/flowplan-capabilities-suite.log`. The broader consumer and
adversarial matrix, command and review gates, and CLI, GraphQL and restart
consumers remain open.

## Terra gate wiring retry

`check.py` now directly runs the production package tests in both Odin modes,
including existing compile allocation-failure and reviewed vector cases, and
checks the current consumer success marker. The foreground check completed
with exit 0; complete output and individual statuses are in
`.raven/flowplan-terra-gate-package-latest.log`, with detailed logs under
`.raven/flowplan-check._j75j91h/`. Checked and optimized package, local,
replay and consumer checks and the pristine/mutant/restored controls passed.
These reviewed vectors are not a direct Lean/Odin differential harness, which
remains required. The consumer and adversarial review matrix remains open.

The foreground `MISE_OFFLINE=1 mise run test` timed out during the design gate
with exit 124; complete captured output and status are in
`.raven/flowplan-terra-suite-latest.log`. This is not a passing suite. CLI,
GraphQL and restart consumers and RC2, RC5 and RC7 remain pending.

## Terra consumer allocation tracking

The executable consumer now checks a tracking allocator after the real runner
and bridge comparisons. `check.py` requires zero leaks and bad frees in both
Odin modes. The foreground independent package gate exited 0; complete output
and terminal status are in `.raven/flowplan-terra-memory-gate.log`, with
individual logs in `.raven/flowplan-check.yr3s18su/`. The rejected P1-1 matrix
and direct Lean/Odin differential harness remain open; this is package
verification, not CLI, GraphQL or restart coverage, and is not stage approval.

The foreground `MISE_OFFLINE=1 mise run test` completed with exit 1 at the
sandbox-denied PDF CLI AF_UNIX socket fixture; complete output and final
status are in `.raven/flowplan-terra-memory-suite.log`. This is not a passing
repository suite or stage acceptance.

## Public digest vectors, 2026-12-17

`public_digest_vectors_and_borrowed_inputs` compiles the same authored source
with an omitted default, an explicit equal default and an override. It checks
fixed SHA-256 revision and instance values calculated independently with Python
`hashlib` and big-endian length prefixes. It poisons source and binding buffers,
then checks the public summary and exported source. Checked and optimized
package runs each passed 43 tests; complete commands and terminal statuses are
in `.raven/flowplan-digest-test-final.log` (exit 0 in each mode). The initial
attempt failed at compile time due to test variable redeclarations; its log is
`.raven/flowplan-digest-test.log` (exit 1), corrected before these runs.

This is package evidence, not the two independent consumer front ends or the
full digest mutation matrix required by review P1-1. RC1, RC2, RC5, RC6 and RC7
consumer tests and CLI, GraphQL and restart coverage remain pending. Stage
acceptance remains false, subject to independent command and review gates.

The foreground `MISE_OFFLINE=1 mise run test` retry was interrupted during the
design gate; wrapper exit 130, child status unrecorded. The captured output is
`.raven/flowplan-digest-suite.log` and is not a passing check. The last complete
suite failure remains `.raven/flowplan-terra-memory-suite.log` (exit 1, sandbox
denied the PDF CLI AF_UNIX bind).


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
# Terra diagnostic redaction retry

`binding_diagnostic_redacts_caller_data` checks formatted public compile
diagnostics for invalid and unknown names and an invalid value. The existing
local grant diagnostic test additionally checks duplicate capability names.
Both checked and optimized package and local tests passed as part of
`.raven/flowplan-terra-redaction-check-retry.log` (exit 0); that independent
run also completed its replay, consumer and mutation controls. The full suite
was interrupted at the silent AI CLI gate, with attached command exit 130 and
no child status in `.raven/flowplan-terra-redaction-suite-retry.log`; it is not
a passing suite. Consumer parity, boundary, concurrency and downstream CLI,
GraphQL and restart tests remain open as detailed in the review and stage report.


The foreground `MISE_OFFLINE=1 mise run test` completed with exit 1 after 1709.37 seconds: `odin/pdfcli/tests/check.py:248` was denied an AF_UNIX socket bind. Complete output and final status are in `.raven/flowplan-terra-dynamic-suite.log`. This is not a passing suite or stage acceptance.

## Terra syntax ceilings, 2026-12-17

Public compile checks cover 1,048,576 versus 1,048,577 source bytes, and
65,536 versus 65,537 tokens with malformed-tail precedence. Checked and
optimized package runs passed 49 tests each, exit 0, in
`.raven/flowplan-terra-boundary.log` and
`.raven/flowplan-terra-boundary-speed.log`. The repository suite timed out
at 180 seconds, exit 124, in `.raven/flowplan-terra-boundary-suite.log`;
it is incomplete. The remaining review matrix and downstream CLI, GraphQL,
restart and recovery consumers remain open; this increment is not acceptance.

## P1-1 consumer matrix and hard bounds, 2026-12-17

The executable consumer now reports per-family counts and fails if any
family is short: `inspect=11 pure=29 agent=18 wave=4 reject=19 ext=6
preflight=1 conc=1`, with zero tracked leaks and bad frees in both Odin
modes. It cross-checks ten finite examples' inspection accessors against
the current runner's plan records, forces both concurrent agent wave
completion orders and either-child failure, compares agent branch
whitespace/case replies in both declaration orders, invalid and maximal
agent results, cancellation and deadline parity, the maximum 196633-byte
joined output, nineteen exact-diagnostic compiler rejections against the
legacy compiler, prefix/constant/advisory/bounded-cycle extensions against
finite equivalents, two-front-end digests against an independent SHA-256
stream, preflight parity, and concurrent shared-plan execution with
different grants.

Public-compile package tests add the remaining hard dimensions: empty
fanout items, definition chain 16/17, raw nodes/steps 512/513, raw
transitions 256/257, effective nodes/steps 128/129, parameters 64/65,
dependency occurrences 256/257, distinct dependencies 64/65, the exact
270336 external binding bytes plus one, huge/non-integer integer tokens,
deep unknown members, and the peeled graph precedence ladder. The merged
transition capacity error now carries the overflowing record's byte offset.

Evidence: package runs passed 63 compiler tests (`-o:none`,
`.raven/flowplan-terra-bounds4.log`, exit 0); the independent gate
`mise exec -- python -B odin/flowplan/check.py` exited 0 in both modes
(complete output `.raven/flowplan-terra-p1-check2.log`, individual logs
`.raven/flowplan-check.kqxi20j7/`), after an initial exit-1 attempt whose
evidence assertion wrongly applied the consumer counts line to replay
output (`.raven/flowplan-terra-p1-check.log`). This is package and
consumer evidence only: CLI, GraphQL, catalog, restart and RC1-RC7
consumer coverage remains pending downstream, and only the independent
command and review gates can accept the stage.

The integrated foreground `mise run test` completed with `mise_exit=1`
after 923.04 seconds at `odin/aicli/tests/check.py` (`pty.openpty()`:
`OSError: out of pty devices`); complete log
`.raven/flowplan-terra-p1-suite.log`. It is not a passing suite.

## Independent test verification of P1-1 increment, 2026-12-17

Fresh foreground rerun of the independent gate (checkout-hashed scratch
under `/private/tmp/flowplan-odin-builds`, because the sandbox denies
sibling `run.*` creation under the default the configured build root
root) exited 0: complete log `.raven/flowplan-test-p1-check.log`
(`check_exit=0`), individual logs in `.raven/flowplan-check.01k3jk6q/`.
Both `-o:none` and `-o:speed` passed 63 compiler tests and 25 local tests,
replayed 4 directed Quint witnesses, consumer comparisons
(`inspect=11 pure=29 agent=18 wave=4 reject=19 ext=6 preflight=1 conc=1`,
leaks=0 bad_frees=0), and 4/4 pristine/mutant/restored replay controls.
An initial attempt without the relocated build root exited 1 at scratch
creation (`PermissionError` under the default build root); the successful
rerun above overwrote that attempt's log.

Source audit of the rerun corroborates the counts: `consumer/main.odin`
enforces nonzero family minima itself, `compare_rejection` checks legacy
code, new code, phase, exact byte offset, related presence and canary-free
formatted output, and the new public-compile bounds in `plan_test.odin`
(empty fanout, 16/17 definitions, raw/effective/parameter/dependency
ceilings, exact 270336 binding bytes, huge integer tokens, deep unknown
member) plus the peeled graph ladder in `graph_test.odin` are exercised
through `compile`. One precision note: reversed-order agent-branch
comparison covers the green and Green replies; the remaining whitespace
replies are compared in declaration order, with reversed pure-branch
inspection covering order independence.

This verification does not rerun the integrated `mise run test`; the
implement-step complete suite log `.raven/flowplan-terra-p1-suite.log`
records `mise_exit=1` at the aicli pty fixture and is not a passing suite.
CLI, GraphQL, catalog/restart and RC1-RC7 consumer coverage remain pending
downstream, the excluded catalog/CLI workflow ID remains unresolved with
no exclusion inherited, and only the independent command and review gates
can accept the stage.
