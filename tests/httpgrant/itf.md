# httpgrant ITF contract

Model: `odin/httpgrant/grant.qnt`, module `Grant`. Production: `odin/httpgrant` with `agentpolicy`. This note names the keys a replay reads. It holds no expected result. The model and the production calls produce those.

## State per ITF step

Two variables, `led` and `obs`. Every step records both. The first state is `kind == "init"`.

Initial projection from `init`:

* `led.epoch` 1, `led.last_ms` 0, `led.closed` false, `led.run_end` 1000000, `led.serials` empty.
* `led.entries[1]` and `led.entries[2]` equal `E0`. `st` is `empty`, every count is 0, `pending` and `cause` are `none`, every flag is false.
* `wide_run` starts from `init_with(U64 - 1)`, so `led.run_end` is 18446744073709551615.

Ints above 2^53 arrive as `{"#bigint": "..."}`.

## Action input

`obs.kind` names the action. The replay reads only the input keys and builds the production call from them.

* `issue` and `dispatch`. `obs.inp` is the full `Inp` record, with `obs.inp.label` as the step label. Keys: `key`, `provider`, `serial`, `epoch`, `gen`, `lease_gen`, `now`, `lease_end`, `deadline`, `result_bytes`, `stream_bytes`, `policy`, `launcher`, `workspace`, `permission`, `broker`, `probe`, `clock`, `handle_ok`, `lease_ok`, `model_ok`, `endpoint_ok`, `route_same`, `revoked`, `revoke_pre`, `preflight_ok`, `later`, `stop_post`, `usage`, `branch`.
* `revoke`, `cancel`. `obs.key` and `obs.label`.
* `terminate`. `obs.label`.
* `adopt`. `obs.arg` is the new epoch.
* `fence`. `obs.key` and `obs.arg` is the serial of the recovered Dispatch.
* `reopen`. `obs.arg` is the new epoch. The replay builds a fresh ledger, fences every key that was not empty and keeps its own cumulative POST, result and usage counters.

Mapping of inputs to the production call. `serial`, `gen`, `epoch` and `key` become the `Identity` and its `Key`. `lease_gen`, `lease_end`, `lease_ok`, `model_ok`, `endpoint_ok` shape the broker lease. `probe`, `broker`, `clock`, `handle_ok` choose which authority is absent or malformed. `revoked` and `revoke_pre` are the first and second answers of the revocation probe. `later` is the second clock reading. `route_same` false presents a different route at dispatch. `preflight_ok` false makes the private preflight hook refuse. `branch` and `stop_post` choose the private run hook result: the ten `BRANCHES` names, with `crash_*` stopping the harness at that point and `stop_post` revoking before publication. `usage` chooses a present or absent usage sample. Provider IDs are `cursor-api`, `openai`, `anthropic`, `gemini` and `openrouter`, each with its exact public base. Any other `provider` is a local vendor.

## Projection after each step

Compare these keys and nothing derived from them.

* `obs.res` is the `httpgrant.Result` name, lowercase, or `crashed` for a dispatch that never returned, or `false` for a refused `revoke`, `cancel` or `adopt`.
* `obs.why` is `unsupported_transport` or `denied` when the production `policy.Reason` is that value, else `none`. `obs.deny` is the model's own branch class. The replay checks it by the input that was changed, never by the production text.
* `led.epoch`, `led.last_ms`, `led.closed`, `led.run_end`, `led.serials`.
* For each key in `led.entries`: `st` (`Entry_State`, lowercase), `owner`, `gen`, `serial`, `start`, `end_ms`, `issues`, `holds`, `charges`, `redeems`, `posts`, `results`, `usage`, `pending`, `cause`, `stopped_seen`, `unresolved`, `uncertain`, `published`.

Production mapping. `issues` is grant issue. `holds` is `controlled_begin`. `charges` is `lifecycle_dispatch`. `redeems` is `Outcome.redeems`. `posts` is the connections that wrote a request, counted by the harness transport. `results` counts accepted result records. `usage` counts accepted usage samples. `unresolved`, `uncertain`, `published` are the `Outcome` flags. `usage > 0` needs `published`, except after reopen where counts stay cumulative and `published` is false.

## Per key count bounds

At every step, for every key: `posts <= charges <= holds <= issues <= 1`, `redeems <= charges <= 1`, `posts <= redeems`, `results <= posts`, `usage <= results <= 1`. A key with `issues == 0` has `st == "empty"` and every count 0. The replay fails on any production count above its bound before it compares the model.

## Safety invariants

`safe` is the conjunction of these named invariants. Quint checks all of them on every state.

* `inv_counts`, `inv_unissued`. One issue, hold, charge and POST per key.
* `inv_admitted`. An issued key holds a sample with all five authorities, the exact binding, a live probe, strict expiry, `result_bytes <= 4096`, `2 * result_bytes <= stream_bytes` and `stream_bytes <= 1048576`.
* `inv_budget`. One absolute end. `start < end_ms <= min(run_end, lease_end)` and `end_ms - start <= min(300000, deadline)`. `end_ms < 2^64`.
* `inv_unresolved`. A charged key not settled, and every fenced key, is unresolved. Uncertain implies unresolved. Unresolved is never published.
* `inv_publish`. Published implies settled, one result, one charge, resolved and no stop seen. Usage needs a result.
* `inv_serials`, `inv_owner`, `inv_width`. Serials name one key. Owners never exceed the epoch. Fixed width.
* `inv_denied_unchanged`. A refused issue or dispatch leaves state, counts and pending stop of its key unchanged.
* `inv_step_authority`. A successful issue or dispatch ran under the current epoch, with `now` below the run end and the lease end and not below the previous mark. A successful issue needs a key that was empty.
* `inv_stop_before_charge`. A stop latched before dispatch spends the grant uncharged, with no POST and no publication.
* `inv_clock`. The ledger mark never runs backward, except after `reopen`.

## Witnesses

Each directed run is replayed from its recorded input. The replay fails if any run below is missing from the run list or is not a valid trace. Equality and time checks use the declared limits, with the name of the limit in the model.

* Providers. `success_cursor_api_run`, `success_openai_run`, `success_anthropic_run`, `success_gemini_run`, `success_openrouter_run`. Also `success_no_usage_run` (absent Cursor usage, then retry refused), `two_keys_run`.
* Competing issue. `competing_issue_run`, `serial_reuse_run`, `competing_after_charge_run`.
* Uncertain restart. `uncertain_restart_run` (two reopens), `restart_before_send_run`, `restart_after_issue_run`, `restart_after_settle_run`, `commit_loss_run`.
* Failure. `failure_status_run`, `failure_lost_response_run`, `failure_redeem_run`, `failure_invalid_usage_run`, `failure_malformed_result_run`, `failure_cancel_before_send_run`, `failure_cancel_mid_stream_run`, `failure_stop_after_result_run`. Each ends with a refused retry.
* Stop and time. `revoke_before_dispatch_run`, `cancel_before_dispatch_run`, `terminate_run`, `revoke_probe_run`, `expire_equal_run` (equality expires), `expire_before_run` (one before passes), `preflight_refused_run`, `stop_no_effect_run`, `adopt_run`.
* Budget. `clamp_run`, `clamp_cap_run`, `wide_run` (end at 2^64 - 1, equality with the run end).
* Issue denials with a passing control on the same key: `deny_issue_*_run` for workspace, policy, launcher, permission, broker, probe, clock, handle, lease, model, endpoint, generation, revoked, lease_end_equal, run_end_equal, clock_max, result_cap (4097), result_raw (65536 with stream 65536), stream_ratio, stream_cap, deadline_zero, deadline_cap, local_provider, bad_serial, bad_generation, clock_back. The run_end_equal and clock_max runs put the control first, because those samples move the clock mark.
* Dispatch denials with a passing control: `deny_dispatch_*_run` for workspace, policy, launcher, permission, broker, probe, clock, handle, lease, model, endpoint, generation, revoked, lease_end_equal, route_changed, local_provider, bad_serial, clock_back, old_owner, missing, budget.

## Seeded runs

`step` is the seeded random action. Run it with `quint run odin/httpgrant/grant.qnt --main Grant --invariant safe --max-steps 30 --max-samples 100 --seed S --out-itf OUT` for each seed in the replay list, at least two fixed seeds. Record the seed, the ITF path and the per key coverage of `st`, `res` and `branch` values. The replay fails if a seed run reaches no `published` key and no `fenced` key, or if any `step` result differs from production after any step.

A replay mismatch is a defect to shrink and keep as a minimized trace under `tests/httpgrant`. Neither side is edited to match the other without review.

## Limits of this model

Two keys stand for the run. The 64 entry bound and `ledger_full` are checked natively. The model has no credential, prompt, text or event bytes. Wire framing, adapter facts and durable commit order belong to the native and host tests.
