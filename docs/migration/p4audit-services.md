# Services audit design and evidence register

Base and probe commit `b9ae98de202716dfc51c36b243124bbdc256a4cc`. All six rows of
`docs/migration/noko-open-findings.md` below are open. This is a design for independent
review. There is no implementation verdict or sealed run. The failures concern
test selection, fixture custody, replay and response checks. None establishes a
defect in the shipped service.

The slice has no declared predecessor. No local early design or review report was
present. Rows 47 and 81 share one change across the documents/services labels.
Rows 70 and 71 share both replay drivers and trace producers. The base already
has shared agent custody support. Consume it read-only. No change to vendor,
shared verdicts, owned_server.py, workflow_process.py, delegate fixtures, other
workflows, task definitions, audit tables or operation probes. Definition and
GraphQL web-host checks are integration consumers. No conflicting assigned edit
identified in this checkout. Freeze and report any competing edit or external
fixed inventory before changing it. Re-anchor after upstream changes.

## Focused baseline

Paths below are checkout-relative complete logs. P is
`.raven/services-design.czd55wpp/probe.log` and M is
`.raven/services-design.xse83j7n/probe.log`. Both `mise exec -- python -B -`
diagnostic wrappers exited 0 after recording child statuses. P contains the Python
observations for rows 47, 48, 81 and 83 and the event probe for 70–71. M contains
the model probe for 70–71. P's first model compile exited 1 for a missing scratch
flowapi import. A retry in `.raven/services-design.kwekz765/probe.log` exited 1
for missing scratch examples. Neither counts. An intermediate wrapper indentation
error stopped before probing. M restored the checkout dependency layout.

For reproduction use a private run under the resolved odin_paths.py root with
HOME, TMPDIR, TMP and TEMP set to it, and mirror the checkout imports including
vendor and examples. Copy only the runner under test into scratch. P and M give
the full invocation of `odin test <scratch-replay> -o:none
-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
-define:<mutant> -out:<private-raven-binary>` using check_modes.tool().
Each executed two assertions described below, both failing, exit 1 per package.
These are callback diagnostics on existing mutant builds. They establish neither
a clean ITF result nor acceptance by a complete old gate. The Python probes
exercise existing functions or expressions directly, without starting Noko.

## REQ-services-02 — row 47

P called `listed` with a recording gate for odin/webhost, mode none. It emitted
one selection of webhost.editor_publication_failures_keep_source_and_recover,
count 1. The check cannot distinguish two independent executions.
`tests/workflow_draft/check.py:67–69,196–201,219–228` LISTED, listed and
test_mutant choose the same name even for distinct faults. The source diagnostics
at 94–111 and 209–216 already discriminate the two statements. Preserve them.
`tests/web_editor/check.py:40–42,198–208,460–470` TESTS and host_tests and
`odin/localweb/check.py:48–59,220–228,404–412` TESTS and run_suite also group
the host cases. The product paths and drafts.safe invariant are given in row 81.

Change these three files together with row 81. Add both new editor names to
each inventory, retaining every old name. For each host build and mode keep the
combined run covering the full updated list and issue two additional singleton
`-tests:webhost.<name>` runs on that same binary with distinct log labels.
Require exit 0 and one complete successful summary with the exact count for
each. Keep exact declaration checks, including localweb's entire package.
Do not alter the workflow suite count or other packages. Use the existing
qualified names, test_build/test_run and one_summary. Preserve worker bounds.

On each scratch mutant build retain the original one-name failure run and
run both singletons, with an explicit mapping from
fault to target. Require the row 81 matrix. Update scripted_tests and
check_launches (workflow check lines 773–790,848–875), web editor scripted
expectations (lines 280–304) and localweb run_suite controls (230ff). Compare
the exact sorted multiset of selections per build via workflow_process.test_launches
where used. Independently record the expected two distinct literal names.
Drop one singleton, duplicate its sibling, swap a fault target, substitute a
combined run or return a zero/incorrect count. The old combined-only schedule
satisfies the old recorder. Require the new recorder to refuse that same schedule
for the missing singleton and accept the complete schedule. Insist on the real
mutant executions as well. Gates are verify:workflow-draft, verify:web-editor
and verify:web-bootstrap.

## REQ-services-05 — row 48

`tests/workflow_draft/journey.py:138–154` Agent.records learns PIDs only from
complete observations. Server.__init__, __exit__, shut_down and prove_gone
(198–271) release the direct host and probe known PIDs. An exception in release
can skip proof. stalled and abandoned (547–570,757–773) normally wait for the
child record. P called _leave(_Host(code=-9), _Evidence(), always_alive).
It returned no cleanup exception with closed host pipes. Supplying PID 111
instead produced the expected incomplete-cleanup assertion. This simulates
incomplete knowledge, without proving a live orphan. `tests/owned_server.py:22–51`
Owned.release owns only the host. `odin/cmd/noko/draft_agent_darwin.odin:226–246`
draft_agent_cancel/stop/close stop and join workers on ordinary shutdown.
A killed host cannot run that path. `odin/webeditor/drafts.qnt:145–154` safe
bounds live slots but cannot prove OS process exit.

Change journey.py and `tests/workflow_draft/draft_controls.py` only. Use the
existing protocol in `tests/delegate_agents/fake.py:27–54,104–112`. Each fake
takes a shared fixture.lock before checking closed. Its stalled child inherits
ALIVE and watches closed even if the parent dies before note. Precreate a private
stable lock file per agent, retain its identity and use a separately opened fd
for nonblocking exclusive probes. Never replace/unlink it. Require observed
contention before injecting death in a started fixture. Use monotonic deadlines
and retry interrupted calls within the bound. A missing/replaced lock, unexpected
lock error or expired deadline fails proof. No signals to observed PIDs.

Keep ordinary cancellation, folder, timing and liveness checks before rescue.
Record any failure even if rescue works. In nested finally blocks on startup
failure, exceptional exit and normal exit, request graceful shutdown where
applicable, guarantee idempotent Owned.release and independently guarantee
fixture closure. On failed shutdown or drain publish closed immediately before
further draining. On every path publish it by final cleanup, keep it present
through teardown, wait boundedly for exclusive lock after host termination,
release and close the fd, and independently recheck every known PID, terminal
host record, pipes and applicable folder assertions. Late entrants must see
closed before work. Preserve retained's intentional folder and the two agentless
mounts in without_grants. Preserve the primary error and chain cleanup failures.
Do not let rescue convert a broken graceful shutdown to success.

Under verify:workflow-draft add bounded controls to check_exit/check_drafts
and a real forced-death subcase within abandoned, retaining the original
scenario sequence. Use a fresh private fixture, handshake for a live inherited
lock, force only the owned host down and withhold/truncate the child observation.
Also exercise die_before_note with a witnessed inherited holder, unreadable
final evidence, a throwing drain and an interrupted release. Use an outer
independent rescue finally even on the old version. Capture whether the
lock is still busy at the old return before rescue. Require new closure well
inside the 40 s stall, exclusive acquisition, known processes gone, EOF on a
fixture-held witness pipe where instrumented, and closed host streams with one
reap. Fault the marker write or skip the wait while a controlled holder remains.
The old PID-only check can miss the holder, the strengthened control must fail
specifically on custody. Release the controlled holder in all cases. Never count
an observation error, retained directory or drain failure as that rejection.

## A2-025 — row 70

`odin/eventquery/graphql_events.qnt:95–99,121–132` and
`odin/modelquery/graphql_models.qnt:108–112,139–150` define finish and the
finished arm of step. It retains inp and every observable. Both replay/main.odin
apply_step Finish guards (eventquery:198–202, modelquery:230–236) reject any
second finish. P (EVENTS_MUTANT=confirm) and M (MODELS_MUTANT=publishfail)
each initialized State, applied the canonical finish and repeated it. Only the
repeat failed in terminal, with “terminal stutter rejected”. Neither mutant
changes finish. This is a false refusal in replay. The abstract inv at lines
140/158 and the model wrapper rs_invariant remain binding.

In each of those two QNT files add directed runs ending in finish.then(step)
and repeated step, covering skipped, published and failed sessions. Preserve
the original step relation, inv and every witness. In both replay/main.odin
files validate the entire first Finish action against its model literal
(events after=limit=0, principal true, both result bits false, models first
four flags true and last two false). Keep the granted guard. For an already
finished state accept only that identical typed action as a no-op. Do not
call rs_finish again, read, settle or bypass compare. Keep rs_invariant,
strict field decoding, derived readEnabled and wrapper comparisons. Action
has value fields only. Never retain borrowed rows or copy expected outputs
into State.

In each package's tests/replay_mutants.py generate the additional ITFs
inside work via `quint test <qnt> --main=<module> --match='<anchored new runs>'
--backend rust --seed=12345 --out-itf <work>/{test}.itf.json`. Include row 71
in the same call. Check exit, fresh nonempty named files, exact action paths
and expected terminal repeats. Keep the six and seven original directed sets
in mise.toml:468–469,1480–1481 and all prior controls. Require the old clean
runner to exit 1 ACTION_REJECTED at the first repeat and the corrected one
to exit 0 on that identical trace. Mutate one repeated output at a time,
including reads within range and identified for models. Require exit 1
STATE_MISMATCH at that row naming the field. Alter each finish input, change
both finish rows alike, or append a validly encoded dispatch/check. Require
ACTION_REJECTED on the first illegal row. A runner that skips comparison on
stutter evades the old directed set and must fail the changed-output control.
Use driver.odin:294–301 exact step, action, kind and field diagnostics.
Gates are verify:graphql-events and verify:graphql-models.

## A2-026 — row 71

The same QNT files' failedConfirmationTest:158 and failedReadTest:172 drive
settle(false,true). In `odin/cmd/noko/runtime_events_darwin.odin:181–199`
events_resolve skips projection on failure. In runtime_models_darwin.odin:250–260
models_resolve passes read_ok twice. The reachable pair is false,false.
In replay/main.odin apply_step (events:181–190, models:205–218) confirm and
publishfail flip only the first bit. P and M applied a valid check (models
identify first), dispatch and false,false settle. The assertion demanding
mutant publication failed with “old mutant leaves false/false unpublished”.
This is a mutation coverage gap. GraphqlEvents.lean:91,98
failed_confirmation_no_page and failed_projection_no_page and
GraphqlModels.lean:119,125 failed_read_no_publication and
failed_projection_no_publication prohibit publication independently.

Add a reachableFailedReadTest per QNT with the original successful admission
prefix, dispatch and settle(false,false), expecting one read, failed, no grant
and no publication. Add the generated trace to clean and mutant checks under
the same two gates as row 70. Keep the synthetic false,true and true,false
tests. Retain the original mutant behavior and add a branch under the same
compile flag that forces published=true only for false,false after may_publish,
before deriving failed and calling rs_settle. Require clean exit 0, then mutant
exit 1 at settle (events step 3, models 4) with field published expected false
actual true. Keep original field checks and final clean controls. For the
before/after experiment inject this false,false-only publication into a scratch
clean runner. The old directed sets should accept it, the extended sets must
reject it on published. Separately show the old first-bit-only mutant survives
this input. Do not count an rs failure or an unrelated field.

Counterevidence already exists in runtime_events_darwin_test.odin:133–143
unconfirmed_page_is_a_resolver_error_with_null_data and
runtime_models_darwin_test.odin:176–186 failed_read_is_a_resolver_error_with_null_data.
Both assert RESOLVER, null data, one call and Unavailable. Preserve them.
Within these two selected tests add fresh admitted server subcases invoking
the real resolver with a failed reader and a nonempty sentinel value where
possible. Require .Failed, empty returned gql.Value, one dispatch/read,
Unavailable and no event projection (count attempts with the existing refusing
allocator). Keep the transport assertions and successful/projection controls.
Exercise a scratch resolver returning a nonempty value alongside .Failed while
transport still nulls data. Record whether the old gate already catches it.
Do not claim a runtime gap if caught. Keep both nine-test inventories and
loopback checks unchanged. No new provider or model literals.

## REQ-documents-05 — row 81

`odin/webhost/editor_test.odin:226–273` editor_publication_failures_keep_source_and_recover
owns copy recovery and calls drafts_test.odin:169 check_drafts. P invoked
scripted_tests for source_replaced and launch_before_check with the old name.
Both emitted simulated exit 1 with that same failed row, respectively
check_saves:416 and check_refused_starts:252. The existing mutants already
detect the product faults together. Independent attribution is unproven.

In these two Odin test files keep the original named copy case, all staged
close, ownership, read-back and retry checks and the combined check_drafts
call. Add two top-level @(test) procedures editor_draft_launch_recovery and
editor_draft_save_recovery in drafts_test.odin calling check_refused_starts
and check_saves respectively with their own existing fresh fixtures. Keep
check_answers and check_edit_judgment in the combined path. In the launch
helper after refused starts assert original source unchanged, clear fake
refusal and successfully start a fresh missing source, then discard, drain
and verify slot release before closing once. Use a separate fresh Fake for
the subsequent read-only editor so nothing_started still checks zero starts
(lines 151–156). Keep all original stop counts and denial checks. Save keeps stale, staged, uncertain, exclusive rename,
retry, exact bytes and check_stage_closes cases. Preserve defer ordering
and close each partially opened owner exactly once.

drafts.qnt:145–154 safe requires savedGood, no late change and bounded live
turns. The filesystem contract additionally requires an occupied name to
survive both launch and save. In odin/webhost/drafts_darwin.odin:183–190
draft_start must refuse before starting, and draft_save:286 uses
publish_source:260–271 with DRAFT_RENAME_EXCL. Run row 47's gates and require
the following actual singleton outcomes on the same build per row.

| Input | Launch | Save |
| --- | --- | --- |
| Clean | 0, one success | 0, one success |
| launch_before_check, bypass nonmissing guard | 1, POST drafts 202 instead of 409 at check_refused_starts | 0, one success |
| source_replaced, rename flags zero | 0, one success | 1, POST draft save 200 instead of 409 at check_saves |

Require failed_row, dynamically anchored source_line and exact route/status,
no memory fault. As the escaping fault make both selectors target the combined
test. Old scheduling permits it, new matrix must reject cross-failure or
missing execution. For each mutant the original combined editor test and its target singleton
must fail independently at the same statement. The sibling must pass.

## SVC-D183 — row 83

`tests/routine/check.py:804–819` reuses the same set-status request after
fail-close, fail-cleanup and fail-roots. The require expression at 818 checks
HTTP 200, absence of errors and unchanged rows only. P evaluated that exact AST
with equal row snapshots, status 200, accepted true and nested routine objects
containing a wrong ID or no ID. Both returned True. Product line 746 is
routine_probe_view's sizing placeholder. The actual Answer path is
`odin/cmd/noko/routine_serve_darwin.odin:894,906–913` routine_resolve,
routine_value:696 and routine_mutation_payload:734. It projects the committed
record and accepted=true. `odin/routine/model.qnt:107–117,305–314` write and
retryTest preserve receipts on matching replay. Wire identity needs an
additional assertion.

Change only tests/routine/check.py under verify:routines. Keep the original
committed-unreleased extension and revision 3 assertion. Bind expected ID from
paused["id"] and the identical wanted input, tail and request key. Inspect
the same active routine at revision "3" before and after replay and retain
rows:120 equality for both routines and receipts. Parse the replay once,
require 200, no errors key, object data.setRoutineStatus, accepted is True
and object routine with exact string routineId equal to that ID. Preserve
document:443's diagnostics and selection. Reject wrong types without coercion.
Use the same predicate on deep copies of each successful reply changing
only routineId to a different existing ID or deleting it. Require rejection
specifically on identity. Also refuse missing/null routine, false or numeric
accepted, errors, wrong status and changed rows. Demonstrate the identical
wrong-ID response at the old and new assertion boundary and recheck the
untouched response. Never modify the stored result for this experiment.

## Verification and evidence to append

Use the inherited recovery environment, unset ODIN_CHECK_RELEASE and use
scripts/check_modes.py. Resolve the build root before HOME changes. Use private
scratch and HOME, offline fixtures and configured names only. No UI, alerts,
credentials or live providers. Keep binaries, traces and full logs under
.raven and minimized regression inputs under tests within scope. Use odin
check for vetting alone. Keep fatal bad-memory checks. No dependency edits.

During implementation batch only affected probes with the following runner
prefix and --jobs 1. The verify step runs this complete command once on the
sealed commit. Integration owns --all.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  verify:safety verify:check-modes verify:workflow-draft verify:web-editor \
  verify:web-bootstrap verify:graphql-web-host verify:graphql-events \
  verify:graphql-models verify:routines verify:definition-edits verify:definition-history
```

For each ID append base and sealed hashes, exact commands, fixture or mutation
diff and trace/seed, expected and observed old, strengthened and restored
outcomes, final child and runner exits and complete log paths. Keep all Lean
proofs, Quint runs, inventory checks, runtime cases and mutations. Missing
evidence, timeouts, unrelated failures, already caught faults and uncertain
results stay open. No self-acceptance.
