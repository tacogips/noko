# httpgrant replay and mutation gate

Run `python -B tests/httpgrant/model_check.py`. It re-executes itself through `.raven/raven builds run`, keeps scratch in `RAVEN_RUN_DIR` and writes complete logs, ITF traces, replay results and `summary.json` under `.raven/httpgrant-check/run.*`. The key contract is [itf.md](itf.md). The model is `odin/httpgrant/grant.qnt`.

## What is replayed

* `odin/httpgrant/replay_test.odin`, test `httpgrant.replay_itf_traces`. It is internal because the positive dispatch path exists only behind the package private `Hooks` and `dispatch_with`. It reads `HTTPGRANT_REPLAY_LIST` (one trace path per line) and writes `HTTPGRANT_REPLAY_OUT`. Without the list it logs that replay is not configured and passes. The gate always sets both and fails when the `SUMMARY` line is absent or does not cover the listed traces.
* Every step is rebuilt from the recorded action input and sent to the real `issue`, reservation, `agentpolicy.resolve`, lifecycle and `grant_finish` through `dispatch_with`. The expected projection is decoded separately and only compared. Decoding is strict: every record has exactly the schema keys.
* Only the broker, clock, revocation probe and transport are synthetic. The fixtures of `httpgrant_test.odin` are file private, so the same shapes are rebuilt in the replay file.
* Seeded traces: `quint run ... --invariant safe --max-steps 30 --max-samples 100 --n-traces 20 --seed S` for seeds 12345, 20260101 and 7. The gate fails when a seed reaches neither a published nor a fenced key in production, and records per key `st`, `res` and `branch` coverage in `seeded-coverage.json`.
* `tests/httpgrant/consumer` is the public API consumer. It issues for all five profiles, settles through the closed public transport without any redemption, and checks denials, fence, copy detection, adopt and terminate. It does not replay ITF, because the public dispatch cannot reach a positive path.

## Input mapping

One false flag changes one production field: `policy` is `authority.consent`, `launcher` is `launcher.restricted_profile`, `workspace` is `workspace.isolated`, `permission` is the workspace HTTP permit. `broker`, `probe`, `clock`, `handle_ok` remove the lease proc, the probe, the clock reading or the handle id. `lease_ok` presents another handle, `model_ok` and `endpoint_ok` change the lease, `lease_gen` changes the lease identity. `revoked` and `revoke_pre` are the first and second probe answers. `now` and `later` are the first and later clock readings. `route_same` false presents another prompt at dispatch. `preflight_ok` false refuses the private preflight. `branch` and `stop_post` choose the synthetic transport. Requested limits are the recorded values under the widest valid ceilings.

## Harness rules where itf.md is silent

* A crash is a snapshot of the production entry, the ledger marks and the harness counters at the crash point, restored after the call returns. The durable record of the crashed attempt is unresolved. It is uncertain exactly when a request was written. The count of crashed entries that `existing_result` did not report as fenced is printed as `dispatched_not_fenced` in each passing trace line.
* After `reopen` the fresh ledger fences every key from its own identity. The harness carries what a fresh ledger cannot hold: the counts already reached, the start and end of the old budget, the old cause and stop flag. Cumulative redeem, POST, result and usage counters never reset.
* `fence` stands for a durable Dispatch, so the harness carries one issue, hold and charge.
* `why` is `unsupported_transport` for that production reason and `denied` for every other `Denied` result, because the model names every policy denial `denied`. The literal wording of itf.md names only the two production reasons.
* `pending` is the latched stop of a key that has not charged. A charged settlement reports it as `cause`. `stopped_seen` is a settled cause of revoked, cancelled or timeout. When both stops are latched production reports revoked first.
* The model class `deny` is checked against the changed input and the production state before the step.

## Mutants

Ten mutants, each applied to a private copy of the package tree and one at a time: workspace permission dropped, endpoint check removed, generation check removed, lease expiry equality allowed, run end equality allowed, budget equality allowed, double issue, uncertainty cleared, fence forgotten on reopen (retry after restart) and publication after a stop. For each the pristine copy equals the baseline, the mutant must fail the named witness at the named step label, and the restored copy must be byte identical and equal the baseline again. An anchor that is not present exactly once fails the gate.

## Mismatches found by reading, not yet observed by a run

These are reported, not repaired. The first replay run decides whether they are real.

1. `ledger_fence` accepts serial 0, the model answers invalid (`commit_loss_run`, step `bad`).
2. `dispatch_with` answers `Invalid` for a request that is no HTTP profile, the model answers `denied` with `unsupported_transport` (`deny_dispatch_local_provider_run`).
3. A revoked probe on a key that is already used: production answers fenced or duplicate, the model answers revoked. The comment in `check_authority` states the production intent.
4. `existing_result` answers `Duplicate` for a live `Dispatched` entry, the model treats the key as fenced.
5. A cancel followed by a revoke on one key: production reports revoked, the model keeps the first stop.

## Divergences resolved after the first runs

Directed traces: 82 agreed and 6 witnesses were added. Seeded failures were 19 of 142.

1. Overflow in `decode.obs` (seed-12345-3 step 26): the derived samples of `expire_later`, `deadline_cap` and the step defaults now saturate at `U64 - 1` through `sat_u64`. The decoder still rejects out of range values, and `clock_max` stays.
2. Item 5 above: production samples revoked before cancelled (`control_sample_flags`), so the model now keeps revoked once latched, and terminate revokes every live key. Witnesses `cancel_then_revoke_run`, `cancel_then_terminate_run` (seeds 12345-7, -10, -12).
3. Item 3 above: a revoked probe on a key that is not empty and not merely issued answers fenced or duplicate, as in `check_authority`. Witnesses `revoked_probe_used_key_run`, `revoked_probe_fenced_key_run`, `revoked_probe_issued_key_run` (seeds 12345-13, -2).
4. Stale versus expired (seed-12345-17 step 12): `Identity` has no provider, so production only notices a changed provider as a route change after the budget check. The model moved the provider from identity to route. Witness `provider_changed_run`.
5. Review P1: `dispatch_core` kept a latched cancel over a pre-charge revoke probe. Production `live_ok` latches control_revoke first, so the settled pending is revoked. The model now gives revoked for `revoke_pre`. Witness `cancel_then_revoke_pre_run`. The expected list now has 89 witnesses.

## Not covered here

Host replay needs the later stage: `flowrun.run_with_turns` and `runhost.execute_with_turns`, the durable Dispatch commit, `BINDING_MAGIC_V4`, usage handoff and reopen from stored records. This replay drives `ledger_fence` and a fresh ledger as the reopen stand-in. A check-in of a minimized failing trace under `tests/httpgrant` waits for a reviewed divergence. The gate prints the prefix path and the replay result before repair, and the coordinator reruns the gate after repair.
