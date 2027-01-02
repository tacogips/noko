# Plugin 1162 · Array Gather after committed child output

## Historical comparison

Source key `impl-plans/active/p6-plugin-host-catalog.md:1162` at Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340`. Lines 1162–74 distinguish owned wave reads, generation fencing, trusted settlement and lineage before another claimed transition. Missing output proves no stop. The gate reconciliation at 1221–23 explicitly leaves parity unresolved. All Rust test names and line numbers below refer to that revision of `crates/services/noko-server/tests/integration/phase6_domains_http/inline_builtin/array_gather_test.rs`. These are source assertions, not new Rust runs. The operator was GraphQL `executeWorkflow` / `resumeSession` on fixture, with origin/workflow caller ceiling `noko/array-gather` or empty (212–225), local routes and direct driver `fixture-branches-v1`. Responses are GraphQL data/errors, not shell streams.

| Test | Historical assertion | Current decision |
|---|---|---|
| `graphql_catalog_gather_without_grant_does_not_claim`, `an_ungranted_gather_run_with_a_tail_step_is_not_launched` | 95–97, 121–126, 455–466. Deny before source (zero source required), diagnostic names join, missing host grant and durable claim. Only work=0 is explicitly counted here. | No corresponding caller ceiling in this local data plan. No claim of observed zero source under missing grant. |
| `graphql_catalog_rejects_unsupported_fanout_before_source_step` | 110–112, 425–454. Even granted, unsupported fanout errors with measured source=work=0 and zero rows in all six snapshot, execution, claim, wave, join and admission tables. | Separate admission control. A forged item reaches Gather and cannot establish preflight denial. |
| `graphql_catalog_gather_publishes_authenticated_local_join` | 90–92, 611–658. Completed, ordered a,b, source once, work twice, two terminal digests, matching child direct-route histories, same receipts after SQLite reopen. | Compare ordered output and durable child receipts locally. No direct-route or call-count equivalence. |
| `graphql_catalog_gather_denies_uncertain_child_stop` | 105–107, 530–562. Direct child resume refused without git misclassification, parent refused, child unchanged, work remains one. | Separate ambiguity controls below. A committed pass child is not an uncertain worker. |
| `graphql_catalog_gather_reopens_settled_child` | 100–102, 487–503, 564–608. Explicit settlement for owner, generation and execution. Success with ordered a,b, source once, **three** work calls for two terminal digests. Second open preserves snapshot including recovery lineage, receipts and counts. | Compare persistence independently of replacement. No synthesized settlement, generation or Rust lineage field. |
| `a_granted_gather_run_resumes_after_the_gather_step_completed` | 117–119, 323–380, 400–422. After join, resume adds only tail, preserves first two executions, counts 1/2/1. | Check terminal idempotence separately. This slice cuts before join and has no tail. |

**Blocked mixed case.** The static declaration at `tests/data_steps/check.py:212–219` has one pass target and one local join. The separate agent case at 345–355 is sequential. Neither exposes two independently authorized routes in one wave. Keep this obligation open pending an actual consumer with both grants and route evidence. Do not compose runs, emulate a route or change admission.

## Offline baseline and diagnosis

Clean Odin SHA `f85d52008fa24ac6eb88e95b4a3caf3a0096fa8c`. Commands below share the prefix `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/` (concatenate the report filename directly). All paths below are relative to this checkout. No installed client, provider, credential or display was used.

| Report and task arguments | Finished runner / task exits and complete logs |
|---|---|
| `gather-base.json build:hako-sqlite verify:migration-ledger` | 0 / build 0, audit 0. `.raven/checks.dsosidqe/builds.log`, `.raven/checks.dsosidqe/verify-migration-ledger.log`. All 2,315 records remain open. |
| `probe.json verify:gather-probe` | 1 / 1. `.raven/checks.lgu2j32i/verify-gather-probe.log`. Driver compilation lacked generated TLS import at `vendor/odin-http-client/odin/http/tls_gate.odin:5`. Probe setup omitted the normal prerequisite of build:noko-check (mise.toml:313–314). No dependency defect or pin change. |
| `gather-tls.json build:http-tls` | 0 / build 0, no check selected. `.raven/checks.m3yzs3zd/builds.log`. |
| `probe2.json verify:gather-probe` | 0 / 0. `.raven/checks.cpdiw0b5/verify-gather-probe.log`. Linker warned about duplicate SQLite library. This diagnostic records observations only. |

The temporary probe task existed only in a private scratch mirror of the runner, with the same git work tree, linked tests and .raven, pinned Python and Odin, and `cd` back to this checkout for `python -B -u PROBE` (source retained as `.raven/completion/probe.py`). An earlier scratch invocation exited 1 before runner startup because the mirror lacked the Python tool selection. No report or check log resulted. The probe built the real runhost driver with check_modes.plain() and RUNHOST_DRIVER, then used cs.Home per scenario. Exact operator `gather-driver run --store STORE --run-id 7 PLAN`, then `status` or `resume` with the same store/id and no plan. No launch, command, window or plugin grants. Only the cut run gets RH_CRASH_POINT.

* Fresh c returned 0, succeeded JSON, five success receipts and the ordered sink below. Forged d returned 1, failed JSON, both pass receipts but failed join with reason receipt and null sink. Both had empty stderr.
* Occurrences 2, 3 and 4 of after_receipt_commit exited 42 with both streams empty. Status showed respectively batch only after seed, first child committed, both children committed. Choose **3**. At revision 10 the sealed journal ended in successful completion (serial, step, wave, item, attempt) = (3,2,2,0,3), size 23, SHA-256 `e0c44d4eca74e0d274e4064584afa4cb07bafe23a6e9485328e765d9747e3c22`. Only the batch result blob existed. Status returned 0 without changing the snapshot.
* Resume returned 0, succeeded at revision 16, retaining that receipt, adding (4,2,2,1,4) and (5,3,0,0,5). The store held batch and Gather blobs. Subsequent status and terminal resume both returned 0 with identical JSON and unchanged snapshots. All these calls had empty stderr. Keys are local receipt evidence. No pass start was independently measured.

**Failure is missing test coverage.** The observer around case_gather recorded only run/run/run, exits 0/1/1, no crash environment, no resume, no failed expectations. At tests/data_steps/check.py:222–241 membership cannot detect duplicate publication. Lines 337–342 and 358–364 cover crashes on compose only. A regression confined to reopening Gather escapes both. No observed product failure justifies changing Odin.

## Consumer change and invariant

Commit preserves the accepted prefix. Every source index must contribute exactly one successful receipt in its wave. Only the complete, digest-validated sequence can publish a single ordered result. See odin/runhost/coordinator.odin:208–237 (barrier after publication), data_host_darwin.odin:81–109 (load the preceding successful source by key), odin/datastep/gather.odin:161–217 (index, digest, identity and counts). Batch.lean:141 plan_flatten supports partition order only. Persistence needs process evidence.

1. Add case_gather_reopen and any local helpers after case_crash, register its tuple inside process's driver-only branch beside case_crash. Keep lines 212–241 byte-for-byte in place, especially audit_ledger.py:1001–1004 witness 222–235. Keep the existing forged and invalid seed cases and mutation selectors intact.
2. Use a new cs.Home and gather_plan with second batch `[{"id":"c"}]`, default seed, concurrency two. Use run_plan with the calibrated cut and assert the observed exit and streams. Avoid cs.crashed's serial-only oracle (tests/command_steps/check.py:660–721). Read the sealed cs.RUN_JOURNAL with cs.journal_decoder().decode, then fresh h.call("status"). Require unchanged h.snapshot(), JSON id 7, no terminal or active work, exactly seed, batch and first child successes as above, no join issue, sink or Gather blob. Require the last completion's full key and its sole successful closure (ticket, attempt, revision, output size and digest) to agree with the status receipt. Save the decoded prefix and receipt. Stop the case with a recorded failure on a wrong cut.
3. Fresh h.call("resume") must match the observed success. Require identical prefix records, same identity and prior receipts, no active or uncertain work. Compare the full list of five keys and successful closures with the expected sequence, including exactly two step-2 wave-2 indices 0 and 1 and one step-3 join. Check cardinality before indexing by item. Compare size and SHA-256 for each compact batch array against both its child output and the source batchDigests in the single stored batch with batchCount 2 and itemCount 3. Pass outputs need no separate files. Match join receipt, decisive key and sink to exactly one copy of the following 91 bytes among exactly two result blobs, binding batch and join files via cs.result_name with their journal keys.

   `{"context":null,"itemCount":3,"items":[{"id":"a"},{"id":"b"},{"id":"c"}],"selectedCount":3}`

4. Snapshot after resume. Reopen with status then resume again in separate calls. Require 0, empty stderr and equal full JSON after each, with identical snapshot bytes including journal and results (cs.Home excludes owner.lock). This catches extra commits even if a blob is deduplicated.
5. Before/after discriminator in private scratch only. Observe process's driver case list for the new case and require the cut, status and two resumes on one Gather store. Absent before, required after. Exercise the new prefix assertion with occurrence 2 instead of 3 in scratch. It must reject the observed batch-only prefix despite exit 42 and eventual successful output. Restore 3 for the positive case. Do not add a second passing path or modify existing controls.

## Boundaries of the evidence

Read-only controls (expected behavior from source, no new run claimed here):

* `tests/durable_window/fault_check.py:233–270`, `case_dispatch_freezes_ambiguous`, distinguishes dispatch with zero starts from one held start beside another dispatch. Authorized resume exits 1, JSON ambiguous, uncertain [0] or [0,1], no sink or new starts. Reserve-only replacement is different. `tests/durable_window/cli_check.py:512–580`, `case_restart_ambiguity`, uses kept, changed and removed plans. After two measured starts, wrong grants cannot advance the head. Correct `noko workflow resume --store STORE --run-id ID --durable-window --authorize-launch --claude FAKE --workdir WD --home HOME --model CONFIGURED` returns 1, empty stderr, ambiguous JSON, neither duplicate starts nor join. See `cli_common.py:240–254`. These are offline agent controls, not Gather grants.
* `tests/dynamic_fanout/check.py:354–409,534–554`, `dependency_wave_reopen` and `case_dependency_cuts`, use `--commands WORK --authorize-launch`. The fourth completion there is a failed b before fresh retry, followed by ordered d,b,c,a. Unresolved dispatch instead freezes ambiguous without new starts. Neither the cut number nor a command start count transfers to this plan.

## Verification after review

Preserve every old assertion, proof, mutation and gate. No product, dependency, authority, route, retry, dynamic fanout, observation, ledger, digest or central report edits. Keep the design here and change only `tests/data_steps/check.py` in implementation. With inherited internal roots, private scratch and HOME, offline synthetic inputs, and ODIN_CHECK_RELEASE unset, collect focused before/after evidence for the added case. Run the following once in sealed verification, not as a duplicate pre-commit suite.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/gather-sealed.json verify:data-steps verify:durable-window verify:fanout-window verify:check-modes verify:migration-ledger
```

Record the sealed SHA, command, final runner and individual exits and complete build/task log paths under .raven. Require a finished clean report for that SHA, all named checks present and passing, and complete logs. Only integration runs the full suite. This comparison leaves the ledger open.
