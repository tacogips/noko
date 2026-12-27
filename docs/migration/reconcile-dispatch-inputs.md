# Reconcile dispatch inputs after integration

## Decision and reproduction

Change only the reviewed source fingerprint in
`docs/migration/noko-p3-ledger-discrepancies.md:75` after independent review.
This design is the change record. Keep the report prose, including lines
47–51, and its findings hash byte-for-byte. The report is stale. The audit
correctly detects new bytes even when the extracted evidence stays the same.
This failure identifies no defect in product behavior or the check.

The coordinator's `remaining-results.json` records accepted and merged
work-start-custody (ed262f0d) and mixed-gather-dispatch (dc438dd4).
`successor-results.json` records work-successor-custody (3fb378bf) likewise.
All three list only verify:migration-ledger as still failing. These are
branch observations. The integrated subject is
`20832e504a8e847ecbbf4a2ec4dfa56bd926400a`, compared with approved
`47a52406c6bb77a0cc7291dc2c6d3fef307a174a`. No local prior design,
early review or open review file was present.

* `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:migration-ledger`
  exited 1. Complete log
  `/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r1-reconcile-dispatch-inputs-f15c7eadf6d8a35a/checks.j899j8jf/verify-migration-ledger.log`.
  21 tests ran with one error. The positive copy in
  `scripts/migration/test_audit_ledger.py:290` failed at
  `scripts/migration/audit_ledger.py:1852` with
  `report.stale: report differs in groups: inputs`. The task stopped before
  publishing an audit artifact.
* Independent offline comparison via `mise exec -- python -B -` exited 0.
  Complete log `.raven/completion/dispatch-comparison.log` in this checkout.
  Reproduce by unpacking `git archive 47a52406 odin docs tests scripts mise.toml`
  in a private run directory with local Git object access. Use the unchanged
  audit module's reconcile() and validate_results() on both trees with their
  own ROOT and DOCS, and compare_report on the approved tree with its report.
  Compare baseline() by group, then compare both inputs maps by path and
  full value. The log abbreviates individual hashes only. A preliminary
  comparison wrapper exited 1 assigning zsh's read-only status variable
  (`.raven/completion/dispatch-delta.log` contains only Python output).
  Only the completed independent comparison supports this decision.

## Equality required for a report edit

Sources.read at audit_ledger.py:432–441 records whole files. Selectors.definitions
at 780–791 scans package siblings, excluding test and replay stems.
Lines 1780–1783 hash these inputs even if no extracted route cites the file.
The raw checkout map grows from 740 to 753. There are 13 additions, 14
modified Odin files and one modified task file, no removals. All 4,187 Rust
inputs match. The existing projection at 1832–1839 omits only mise.toml
from checkout inputs. Its shell verdict changes (e.g. 3761–3769 and
3780–3788, checked exit and completion reader) remain in the raw artifact.
Task lookup at 1602–1628 still yields identical candidate bindings across
all 47 witnesses. No other changed path enters the input delta.

Replacing exactly the 27 entries below in the approved checkout map while
retaining its task file reproduces the **entire** integrated baseline.
Every other computed group agrees, including ordered dispatch, reverse
relations, witnesses, five ledgers and all eight parity partitions. The
unchanged report prefix also matches. Preserve the 2,315 records, 301 CLI
identities, 46 exact joins, one parent and 11 unmatched differences,
1,514 scenario occurrences and 1,585 target occurrences with their original
keys and relation hashes. No runtime verdict follows from these equalities.

Replace the inputs cell only, from
`afa55d422e39952862f207d94eb0d6e74606800df669bb15e5a415e7a8a63c2d`
to `0910e69b3f1246204d58ef51a871c3cc91b4cadc33ee4cb3ba268f5a2b6279e1`.
Recheck the reviewed source diff against the implementation parent. If
sources drift, a witness changes, another group differs or product work
is required, stop and report it. Never regenerate the table or change a
ledger, central finding, harness, expectation, dependency or fixture.

## Consumer review

Paths below are relative to the indicated Odin directory. A plus marks
an addition. Control references are source evidence, not new test results.
C denotes tests/catalog_lifecycle/check.py, T tests/task_command/process.py,
D tests/dynamic_fanout/mixed.py. Local test filenames refer to their package.

### Work admission and continuation

Apply the invariants in work-start-custody.md and work-successor-custody.md.
Each start requires a committed ticket and confirmed delivery. Uncertainty
retains custody. A signed waiting report can settle once. Only a fresh
independent decision bound to the exact proposal can authorize one spend
and a fenced suffix. Answering, observing or reopening grants nothing.

| odin/cmd/noko | Reviewed difference | Matching control |
| --- | --- | --- |
| catalog_serve_darwin.odin:353–360,393 | Plain serve passes nil. Composed listener observes and closes its host. | C417 and catalog_work_darwin_test.odin:247 under tests/catalog_lifecycle, shutdown with held work |
| + catalog_work_darwin.odin:34–74 | Separate local invocation, synchronous result, listener and host join, signed report recovery | C528,895 and catalog_work_darwin_test.odin:221–245 |
| task_run_darwin.odin:83–109 | Foreground submits and joins. Only a successor starts at the supplied entry. | T1153–1249, C528–585 check next once and unchanged predecessor |
| + task_run_host_darwin.odin:76–148,286–445 | Two slots, close gate, admission publication, delivery and heartbeat | C417, T1296–1360, catalog_work_darwin_test.odin:128,247 |
| task_run_service_darwin.odin:178–215,283–365,420 | Renew and record under custody, enforce Compose suffix order and sign suspension | T1160,1189 and C724,895 |
| + task_run_successor_darwin.odin:86–183 | Require composed issuer, exact approval and live single-use commit gate | C547–585,647 and local successor writer tests below |

| odin/taskreconcile/local | Reviewed difference | Matching control |
| --- | --- | --- |
| answer_darwin.odin:41–74,208 | Check latest sealed local continuation against stored report before scheduling | T1160, C535–545,957 and pending run refusal |
| reconcile_darwin.odin:104–176,327–382 | Check session witness and ordinals, fence only verified eligible orphans, exclude successors | C830 orphan mutants and C815 retained custody |
| sqlite_darwin.odin:104,209–294 | Bound bindings, check path and sidecar allocation, escape immutable URI | task_run_darwin_test.odin:186,373,408 exercise store access and C587 checks rollback. No claim of exhaustive URI fault coverage |
| + task_run_custody_darwin.odin:58–157,185–226,339–402,469 | Pin credentials, inputs and registration, gate delivery, orphan release and publication | task_run_darwin_test.odin:293,373,408 and C830 |
| task_run_darwin.odin:97–204,287–373,496–573 | Registered transactional admission, checked records and fenced settlement | task_run_darwin_test.odin:186,293 and T1327 |
| + task_run_probe_darwin.odin:9 | Expose durability boundaries for controlled interruptions | C752,895 and T1250–1295 |
| + task_run_report_darwin.odin:108–189,244–419 | Sign suspended state, reconstruct and verify pending or published receipt | C895,957 and T1313 |
| + task_run_successor_darwin.odin:44–69,88–170,219–250 | Commit exact proposal, consume reservation and spend source and nonce with destination | task_run_successor_darwin_test.odin:10,44 and C647 race |
| + task_run_successor_identity_darwin.odin:18,32 | Bind local Darwin host and intent | C587 and changed-host replay |
| + task_run_successor_inputs_darwin.odin:40–211 | Recheck predecessor, answer, path and plan | C587 refusal matrix and T1189 |
| + task_run_successor_live_darwin.odin:10–126 | Match live registration, deliver, check cursor and retain unresolved claim | C724,752 and expired-publication replay |
| + task_run_successor_receipt_darwin.odin:7–85 | Save and independently observe settled receipt without resend | C577–585,752 |
| tasks_darwin.odin:94–119,230 | Check rollback and resource release, block successor orphan decision | T1327, C587 checked rollback and C752–815 |

The corresponding Lean models in odin/taskcommand/proofs are
TaskRun.lean:282 WorkCustody (capacity, closed_refuses_commit,
delivered_requires_queued, unknown_retains_identity), :452 WorkSuccessor
(second_spend_refused, entry_requires_delivery, publication_is_fenced),
TaskCommand.lean:398 SuspendedReport (report_once, invalid_evidence_is_inert)
and :450 SuccessorDecision (grant_requires_exact_owner_action).
Compare tests/task_command/RunCustody.qnt including lines 161–192 with
run_replay/custody.odin and check.py:165–180, including early send, inferred
grant, changed host, double spend, entry zero, expiry and uncertain reissue.
The models assume the evidence predicates. Native tests carry the SQLite,
identity, allocation, signature, crash and physical join obligations.

### Mixed Gather

Apply mixed-gather-dispatch.md to the bounded durable file workflow.
Require independent grants before launch, one accepted result per original
index, no reissue on uncertainty, a fresh key only for a proven retryable
local failure, and ordered join only after both verified acceptances.

| odin/runhost | Reviewed difference | Matching control |
| --- | --- | --- |
| call_host_darwin.odin:104,163,375,456 | Bind index 1 to the exact dispatch and call record, narrow child to Plugin and refuse reuse | D281–312,438 |
| call_tree_darwin.odin:223–231,503–504 | Pin callee bytes and leaf shape, validate reopened tree | D159 and tests/workflow_calls/check.py:700 |
| coordinator.odin:231,375–387,789,1180,1279 | Validate start and successful delivery against key, input and child, observe after acknowledgment | D202–272,438,473 |
| data_host_darwin.odin:79 | Gate data preparation on verified mixed join inputs | D244–272 ordered and empty selections |
| driver_darwin.odin:220,346–429 | Checked evidence writes, record accepted bytes and inject stale envelopes in driver | D252–272 checks generation, order, digest and silent reopen |
| execute.odin:829,1498,1615 | Bind child fingerprint and validate history before view and live recovery | D313,389 |
| + mixed_call_darwin.odin:14–155 | Verify claim, tree, record and acknowledged child output | mixed_darwin_test.odin:11,42 and tests/workflow_calls/mutations.py:100 M14 transplant |
| + mixed_gather_darwin.odin:12–107 | Recompute Batch, indexed results, join and terminal Gather from history | D202,292,313 and second reopen |

See odin/stepgrant/proofs/StepGrant.lean:276 onward for exact grants,
safety and confinement, odin/flowrun/proofs/DynamicWave.lean:249 onward
for route_preserved, uncertain_no_restart, replacement_fenced,
accepted_sibling_survives, join_requires_both and mixed_join_order.
Track the plan projection through flowplan and flowcore mixed.odin into
runstate/mixed.odin, dynamic_wave.qnt:72,214–224 and dynamic_replay/mixed.odin
under odin. Keep tests/dynamic_fanout/mixed-route.itf.json, mutations.py:134–146
M11–13 (wrong route, uncertain repeat, duplicate acceptance) and
tests/step_combinations/mutations.py:122 U15 (missing grant). The process
journey observes plugin 1 before command 0, three starts on retry, two
deliveries and one ordered Gather. The proofs alone establish no process or
storage result.

## Open comparisons and acceptance

Keep server 903 and plugin 1162 separate from later notes, as specified in
service.md:3–9,73–85 and parity-service.md:315–369. The production embedding
interface exists. The affirmative decider and composed invocation are supplied
by tests/catalog_lifecycle/catalog_work_darwin_test.odin:167,221–242.
No standalone production owner here installs that authority. Foreground
Start, ordinary serve, HTTP, board mutations, a reservation and a signed
report cannot supply it. Leave real host composition, original server
takeover, late publication, joined shutdown and separate repeat permission
open against work_lifecycle_test.rs. The two-index file journey does not
settle the original catalog/service route and grant comparison against
array_gather_test.rs. Preserve all original installed-client and runtime
comparisons, including CLI discovery versus behavior. No closure credit
from this report repair.

After review, inspect the one-cell report diff. The same positive copy at
test_audit_ledger.py:290 must now pass while missing report, omitted service,
changed findings and all other mutation controls still reject. Require
the independent repeat read and keyed audit artifact with digest and sealed
commit (audit_ledger.py:1898–1926). Run the complete slice once at sealed
verification in the inherited internal environment with ODIN_CHECK_RELEASE
unset and runner-managed private HOME and scratch.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  --report .raven/completion/reconcile-dispatch-inputs-verify.json \
  verify:migration-ledger verify:operation-check verify:check-modes
```

Require finished evidence, zero exits and complete log paths for every task,
including 12 passed, zero failed and zero unrun offline journeys
(tests/operation_check/check.py:828–842). Keep offscreen rendering, signed-out
fixtures and loopback isolation. No duplicate full precommit run. The
coordinator owns --all at integration. No post-repair result is claimed here.
