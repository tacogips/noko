# Server 903 — first Start, shutdown and successor custody

**Decision at f85d52008fa24ac6eb88e95b4a3caf3a0096fa8c.** Keep the end-to-end comparison open. Three local consumers cover parts of the history. No traced caller carries the same task, attempt, session, placement and claim from a reserved catalog slot through shutdown and a resumed execution. Repair one missing observation in the packet consumer after review. The authority for that observation is [One owner](noko-task-claim-and-settlement.md#one-owner). [Dispatch](service.md#dispatch), lines 73–79, additionally requires commit before delivery, ownership at settlement, exclusion of late results and custody until reconciliation. A signal and a known reap cannot establish what happens on an unverified stop.

## Historical evidence

All S keys refer to `impl-plans/active/p6-server-http-graphql.md` at Rust **a5e62e1aa6e2420f1a24de437dcba95ebf516340**. Paths below are relative to `crates/services/noko-server/` at that pin. L denotes `tests/integration/phase6_domains_http/inline_builtin/work_lifecycle_test.rs`. These are source assertions. No historical command, exit file or wire response is counted as a current run.

| Key | Pinned test and assertion | Current disposition |
| --- | --- | --- |
| S903 | Earlier open item for owned admission, credentials, join and uncertain publication. L90–103 `production_composed_work_handover` calls `graphql_request_during_step(false,false)`. L249–280 starts one task through a capacity-one trusted channel with expected version 1, placement, owner, generation, launch token and lease. L443–448 passes ingress to `serve_catalog_with_work`. | Local task admission below covers placement and credentials. No catalog capacity reservation or connected recovery witness. |
| S905–909 | In the same test L601–624 the driver signals entry, actor requests handover with empty transport and domain errors, shutdown starts, the serving task must still be live before release, then both finish within the bounded flow. L637–647 requires suspended at `next`, rejected stale save, one start and equal reopened snapshot after dropping handles. L626–635 is a separate immediate branch. | Specialist signal test below proves a different shutdown policy. L611 alone checks join, not a second enqueue refusal. The plan attributes ingress closure to the adapter run. |
| S905–909 continued | L662–685 reports the reopened snapshot to waiting, obtains a handover ID, changes the admission host and requires conflict, restores it and takes over at `next`. L687–745 binds the returned successor and token to the direct claimed publisher. Completed, successor generation released, exactly one execution of `next`, original start count still 1. | Packet consumer below validates a report **from** the successor. Rust reports the suspended **predecessor** before takeover. No equivalence of order, execution or authority. |
| S911–915 | L99–103 `human_repeat_uses_catalog_serving` takes the repeat branch. L467–570 tests decision and predecessor restrictions, budget and rollback with unchanged version and zero decision rows. L571–585 requires completion and generation 2 with `rerunFromStep`. S914 retains custody on unverified teardown. | Separate human decision only. No automatic repeat, no new grant, no current runtime verdict on that branch. |
| S969–971 | Citation corrections to other checkpoints only. No additional lifecycle test or assertion. The operative tests remain L90 and L99 above. | No additional operator, status, stream or durable effect. No inherited pass. |

At that pin `src/work_execution.rs:283–292,320–364` reserves before preflight and the immediate admission transaction, sends only after commit and returns unavailable on failed reservation. The driver at 373–408 closes the receiver, awaits active work and continues receiving admitted items. The publisher uses the attempt binding, owner, generation and credential (78–184). S907–908 requires custody on error. The success assertions alone do not exercise that error. A handover mutation is distinct from authority to Start.

## Current production paths and consumer oracles

Paths here are in Odin HEAD. Runtime evidence is recorded separately below. A stream omitted by an oracle remains unmeasured.

### Catalog listener and local first execution

`odin/cmd/noko/catalog_serve_darwin.odin:45–66,314–332,352–397` builds a granted catalog server, announces loopback, serves bounded requests and closes the listener. The bound counts HTTP attempts. There is no owned Work receiver beside it. Even `--read --run-store ROOT --allow-run-read` leads to snapshot read (`catalog_mutations_darwin.odin:225–227`). The separate catalog run command calls runhost.catalog_main (`catalog_run_darwin.odin:180–195`). Neither calls the local Work admission below. Closing this socket cannot demonstrate refusal on a trusted launcher while a publisher joins.

`odin/cmd/noko/task_commands_darwin.odin:161–177` admits a planned ready or scheduled task for local `noko task run ID` after the dry-run branch. `task_run_darwin.odin:91–142,165–180` preflights the workflow, generates separate lease and launch secrets and fresh identifiers, watches signals, calls `run_admit`, executes synchronously from entry zero and settles. `task_run_service_darwin.odin:98–145,297–320` checks the workflow tree and can record a suspended session.

`odin/taskreconcile/local/task_run_darwin.odin:93–169` rereads version, busy work, reservations, cancellation, dependencies, guard and local placement under the writer. The first generation is 1. The transaction binds a started attempt, launch digest, active lease and fence, placement and workflow evidence, session claim and runner start decision. An outstanding reservation blocks admission. There is no queue permit before that commit. `local/answer_darwin.odin:225–235` records a pending takeover reservation, without dispatch. Neither this record nor the start decision feeds the specialist receiver or the packet successor. Source inspection only, no CLI exit or streams claimed for this path.

### Specialist service

Under `odin/cmd/noko/`, `main.odin:496` and `specialist_jobs_darwin.odin:606–634,737–744` route submit and serve. `odin/specialisthost/store_darwin.odin:376–400` queues a bound job before service selection. `specialist_exec_darwin.odin:868–915,973` acquires the service lease with holder and generation, recovers orphans, arms signals, runs the continuous loop and closes lanes before lease release. `specialist_service_darwin.odin:28–78,95–120` checks signal and lease, selects a queued job, preflights and renews before running. `specialist_exec_darwin.odin:317–405,453–517` checks launch authority, holds a dispatch lock, calls start_dispatch and gives flowrun start, join and cancellation callbacks. `odin/specialisthost/lifecycle_darwin.odin:220–287` rechecks lease and claims in the transaction. This generation belongs to the service. It is not a Work attempt number.

After join, `specialisthost/settle_darwin.odin:30–49` leaves unreadable state running for orphan recovery. `lifecycle_darwin.odin:289–322,483–496` checks owner/version and marks failed dispatches or unlocked orphans for recovery. This protects against blind relaunch but does not demonstrate retained catalog publisher registration.

The process oracle is `tests/specialist_serve/check.py:64–109,230–299`, using `tests/specialist_lifecycle/check.py:242–245,488,533–534`. Submit with `noko specialist submit ID --workflow agent|flow --specialist-config specialist.json`. Continuous `noko specialist serve` has no launch grant unless explicitly given `--authorize-launch --claude SCRIPT --home PRIVATE` for the offline fixture.

* `held_without_grant` expects exactly `specialist: job "h" waits: specialist workflow requires --authorize-launch\n` on stderr. The held job has no dispatch, i and j complete, then h is cancelled.
* `signal_during_a_job` waits for the u child marker, queues v and sends SIGTERM. Require the child gone, one launch, failed u with (recovery_required, launch_phase 3), queued v without dispatch. A fresh service completes v before idle SIGINT. Both normal stops require exit 0, stdout `{"mode":"durable_supervised_lanes"}\n` and cleared lease holder. This case does not compare stderr. The sibling survives for restart. It does not drain during shutdown, and the test never tries admission during join.
* `lost_lease` and `lease_lost_in_preflight` expect exit 1, empty stdout, unchanged replacement lease. The former pins `specialist: specialist service lease is held\n` on stderr. The latter holds the catalog lock, then requires q queued without dispatch. Preserve these fixtures exactly.

### Sealed task and successor

In `tests/task_handover_packets/check.py:230–261,278–314,856–880`, World runs a private workflow with `--store ROOT --run-id 1 --authorize-launch --claude SCRIPT --workdir WD --home PRIVATE` and parks at a screen question. Claim binds t-a to that run, question and revision, requests manual handover and seals the returned request. The three `noko task` writes use `--store ROOT --topic topic:demo --profile local --target local --operation noko.task.LEAF --write --expected N` with bind/0, handover/1 and seal/1. The last two expected values are source generations. `odin/runhost/task_handover_darwin.odin:276–290,342,410,503` requires live pause evidence and creates or advances the packet head. This is downstream of an existing workflow run. Local task run instead writes work_handovers from workflow_runtime_snapshots (`odin/taskreconcile/local/task_run_darwin.odin:375–385`).

Claim.serve/post (882–928) uses an announced one-shot loopback process for each operation.

```
noko task serve --attempts --store ROOT --topic topic:demo --task t-a --revision R --profile local --target local --operation OP --write --expected V --principal alice --host host-1 --once
```

Supply the private binding on FD 3, synthetic bearer plus LF on stdin and matching Authorization on POST /graphql. Bind device, inode, current revision R and version V. For takeoverTask bind the sealed handover, source attempt/session, generation, fence, digest and screen placement. For heartbeatAttempt and reportAttempt bind winner attempt/session, successor generation and lease fence, with the token in the request. Settle also pins the canonical snapshot digest and empty deliverables. Receipt mode cannot settle. The host announces a port on stdout. The helper checks exit and cleanup, returns decoded data and stderr, and discards HTTP status and top-level errors. Do not infer HTTP 200 or empty stderr from a domain check.

Production `odin/cmd/noko/task_attempts_darwin.odin:32–86` decodes the binding. `task_server_darwin.odin:201–213,425–444,460,537,557–559` routes packet operations through `task_packet_attempt_darwin.odin:50–92`. `odin/runhost/task_claim_darwin.odin:93–146` reloads head, seal, spent state and live evidence, checks placement and source, calls `odin/taskattempt/decide.odin:44–60` and commits a single successor before returning a lease. Lines 193–245 and 256–327 of task_claim recheck authority and expiry, rebuild the contract from the source and commit or replay a verified receipt. The historical lookup at `task_handover_darwin.odin:555–586` still verifies spent packets.

| Existing consumer | Observable contract |
| --- | --- |
| claim_cases 1006–1044,1095–1112 and placement_cases 1115–1135 | Named and historical packet reads give HTTP 200 and the sealed digest. Missing trait or contrary placement gives unauthorized, changed digest or unresolved input gives conflict, rows unchanged. Matching placement wins even without selecting the token. One held competitor conflicts at live fence 2. Winner returns host-1, heartbeat interval 15000 and resume step each. Only the verifier persists. Separate `noko task takeover t-a --handover-id HID --endpoint URL` exits 0 with host exit 0, 43-character token on FD 3 absent from stdout/stderr. |
| claim_cases 1046–1093 and settlement_cases 1138–1172 | Wrong credential or lease identity denied, stale counters conflict, live renewal succeeds. Invalid evidence refused. One done receipt at phase 2/fence 3, stale heartbeat and changed report conflict. Exact retry, including a second preauthorized report, returns the same result without writes. Expired beat, report and replay conflict with unchanged rows. Preserve the existing expiry fixture. |
| crash_cases 1187–1240 | Driver exits 42 on each before_commit, after_commit and before_reply cut. Bind/request/seal also require empty stdout. Zero effects before commit, one after, one after retry. A committed claim cannot issue another token. Heartbeat uses the expiry change and settlement the phase-2 count. |

## Missing check and exact implementation

The test gap is the order of delivery. Lines 1025–1036 consume the held takeover **before** settlement at 1066–1070. Lines 1160–1169 hold a report instead. A regression returning a new grant or rewriting a receipt only for an old authorized takeover after settlement can escape both. No existing assertion is wrong. No product defect is established by this missing schedule.

Use `odin/taskattempt/proofs/TaskTransfer.lean:26–43` (claim_compares, claim_advances_fence, spent_seal_refused) and `TaskAttempt.lean:106–117,145–155` (claim_sound, claim_unique, settle_sound, single_settlement). These constrain decisions. The process test must establish the actual store, projection and reopen behavior.

Change only `tests/task_handover_packets/check.py` after independent design approval. Add a final call after deletion_cases at original line 1400 in run_suite and define the helper below that suite before the main guard. Preserve all earlier bytes, line witnesses, assertions, faults, proofs and mutants. This document is the only design edit.

1. Create one fresh World below base and one Claim. Save the named lookup, verify digest_ok and both projected and contract resumeStepId equal each. Save source attempts rows, journals and launch count. Read head via Claim.head. For this fresh case (generation, revision, version, fence) as decimal strings must progress (1,3,3,1) → (2,4,4,2) → (2,5,5,3) with no beat. See task_handover:160–196 and task_claim:140,322.
2. Freeze one take_grant and the matching TAKEOVER input before any winner. Call Claim.serve with that binding and wait for its port announcement. Hold the request unsent. Use the same binding for Claim.take in a second process. Require clean exit 0, empty errors, winner IDs and nonempty token, host-1, fence 2 and the exact packet projection from the original seal. Verify the single phase-1 row matches those identities. Do not log secrets.
3. While the first host is still waiting, construct Claim.evidence once, settle_grant from the current head and winner lease, and Claim.report with that exact evidence and token. Require exit 0 and exactly done, original handoverId and empty errors. Snapshot the entire settled head, rows_of and separately SELECT * FROM meta (rows_of at 833–838 excludes it). Require exactly one successor total, same attempt, session, handover, generation 2, lease_fence 2, phase 2, fence 3, empty verifier, receipt_verifier equal to the original token hash, receipt_revision 5 and one nonempty settlement decision. Verify original attempts bytes and packet unchanged.
4. Only now call Claim.post on the held host with the original TAKEOVER and task input. No fresh grant. Require exit 0 and exact data containing only takeoverTask with errors equal to `[{"code":"conflict"}]` and explicit null attemptId, sessionId, fence, hostId, expiresAt, heartbeatToken, heartbeatMs and packet. A missing key, timeout, unauthorized or generic failure must fail. Check returned stderr for credential leakage on all three exchanges. Use existing announce, HTTP and drain deadlines, retire and main's finally/release on failure. No sleep, new seam, direct writes or unowned child.
5. After hosts exit, reopen through fresh task head and named handovers processes against the same root and independent SQL reads. Compare the entire head, non-meta and meta rows, full original packet, digest and each resume step. Require a single unchanged settled successor and no new journal or fixture launch. This proves no second durable publication within this store. Claim.evidence (985–992) constructs a synthetic completed step. It never runs each. No claim about external delivery, execution of next, or one original Start follows.

Before review the combined schedule is absent, not a failing product run. For negative evidence during implementation, in disposable scratch only, exercise the new comparison against a changed conflict projection and a changed saved head or receipt. Record that each mismatch is rejected and the unaltered real schedule succeeds. Do not substitute simulated responses for the real case or add a permanent fault path. Leave any unreachable requirement open. No specialist edits, public Start, takeover queue, new authority, repeat policy, product, submodule, ledger or gate changes.

## Offline baseline and verification boundary

Clean startup SHA `f85d52008fa24ac6eb88e95b4a3caf3a0096fa8c`. Resolved the internal root with `mise exec -- python -B scripts/odin_paths.py` before changing HOME. Used a private run.XXXXXXXX below it for TMPDIR, TMP and TEMP and a fresh home beneath that run. Kept inherited recovery tool and slot roots, ODIN_CHECK_RELEASE unset, unoptimized modes from the repository, offline fixtures only.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/custody-baseline.json verify:specialist-serve verify:task-handover-packets
```

Foreground exit 0. `.raven/custody-baseline.json` records finished true, runnerExit 0, four results and no failures. Complete checkout-relative logs follow.

| Check | Exit | Log |
| --- | --- | --- |
| Shared builds including verify:packages | 0 | `.raven/checks.7bpy503n/builds.log` |
| verify:verdicts | 0 | `.raven/checks.7bpy503n/verify-verdicts.log` |
| verify:specialist-serve | 0 | `.raven/checks.7bpy503n/verify-specialist-serve.log` |
| verify:task-handover-packets | 0 | `.raven/checks.7bpy503n/verify-task-handover-packets.log` |

Specialist log lines 549–552 confirm the four named cases above, including the stated exit, stream and durable assertions. During the run I also read `signals/serve.stderr` in the temporary fixture. It contained `specialist: job "u" failed: specialist workflow did not complete: cancelled` and `signals/again.stderr` was empty at inspection. These transient observations are outside the retained gate assertions. Lines 557–559 confirm rejection of settle_started, ignore_change and same_job_again.

Packet log lines 435 and 596 record 10 replay witnesses, seven mutants, proof control and successful implemented process cases. The negative placement, digest, expired lease, replay and cut observations above are backed by those executed assertions, without separate HTTP transcripts. No failing baseline command or dependency repair. The absent post-settlement schedule and the disconnected first-Start history remain unverified. Neither a single-shot ownership transfer record nor a signed work handover supplies that missing runtime link.

After implementation, verify once on the reviewed sealed commit with the same isolation and record its SHA, final exits and complete logs separately.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/custody-sealed.json verify:specialist-serve verify:task-handover-packets verify:task-attempts verify:claim-transfer verify:work-handover verify:check-modes verify:migration-ledger
```

Keep every dependency, proof, mutation control, expectation and audit_ledger.py LineWitness at its original bytes and line numbers. Require finished reports and successful exits. The coordinator owns full integration. This record does not change any ledger disposition.
