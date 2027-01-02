# Standalone companion launch model

The [reviewed launch contract](../../docs/migration/standalone-companions.md#runtime-and-authority)
and its pre-resume amendment are specified in
[launch.qnt](../../odin/companion/launch.qnt). The model has its own decisions,
input records, observed events, and assertions. It imports no runtime or
publication model. Formal verdicts and native replay evidence are pending.

## Domains and observation boundaries

Each trace covers one operation, from routing through settlement. Retrying
that operation cannot reopen its decision, recreate a grant, or repeat a
possible commit. A fresh explicit invocation starts at `init`. The owner
performs selection, withdrawal and reenrollment outside the invocation.

| Domain | Representation |
| --- | --- |
| Routes | Storage get and put, voice inventory and listen, Apple list, settings, dismiss and post |
| Host and guest | Two distinct builds A and B with their own manifest and role pins. The pinned role comes from the selected build. A substituted image has the other build's identity, even when its path spelling matches. Path rebinding after a matching live check has its own input. |
| Discovery | Current, absent, damaged or alternate candidate, with separate failures for the running host, manifest, reserved scratch root and required storage pair. Routing can stop first for help, invalid arguments or unsupported platform. |
| Policy | Two generation representatives and two selectors. The admission snapshot has the selected build's enrolled role pin, operation and selector. Each Apple checkpoint records the observed pin, generation, operation, selector and grant bit. Generation slots represent equality and difference relative to admission. The owner must still use a strictly higher real generation for replacement. |
| Resources | One leader token 41 and its group -41, a different wait result token 42, and no target 0. These are fixture symbols. A second stop can be challenged with reuse of the leader number after settlement. |
| Peer and result | Exact, wrong, foreign, ambiguous and malformed prepare observations. Request and commit transfers, possible effects after incomplete transfer, complete or incomplete response, final authorization and output publication are separate observations. |
| Cleanup | Separate attempt and result for each signal, successful resume, close-batch result, and matching terminal wait. An interrupted wait retains ownership. Definitive loss invalidates ownership. A foreign result or exhausted wait leaves cleanup unconfirmed and keeps the outstanding ownership obligation without an armed signal target. |

`inp` records the operation and every modeled input. Its `arg` is the
fixture observation or operation argument. `detail` supplies the second
input when required, such as signal result or transfer outcome. Other fields
are populated at selection, Apple policy checkpoints, or the post script
fixture. `event` records an independent observable kind, requested target,
result and returned PID. Compare `s` separately for counters, ownership,
confirmation and final outcome. A missing event uses the empty kind. A failed
signal still has its signal kind and target.

The model chooses representative failures at the point where they are
observed. A compound failure that refuses before the same protected action
projects to its first failing observation. New path or policy observations
can occur at each gate. Once a gate refuses, later changes cannot reopen it.
A to B to A across invocations is represented at an in-flight check by a
matching A pin and a different generation. Earlier selections that never
affected the invocation add no state. Repeated EINTR takes the same edge, with
a separate input for exhaustion of the existing cleanup budget. Repeated stop
and refused retry also converge. This keeps full reachability over the finite
observation classes without enumerating numeric PIDs, real clock values,
descriptor numbers, policy histories, or unrelated optional trees. Ordinary
unsuspended storage and voice keep their separate runtime paths. The Apple
suspended sequence applies to both ordinary and standalone Apple launches.

The model tracks one result publication boundary. Voice inventory and a
completed WAV have distinct production observations. Repeated voice frames,
multiple completed WAVs across a listen session, exact bytes, durable storage,
signatures, and real OS permission remain covered by their existing or later
gates. A model publication is the release of a complete checked result.
Output refusal emits nothing at that boundary, preserving earlier output.

## Invariants and omitted-operation controls

| Invariant | Required observation |
| --- | --- |
| `verifiedBeforeResume` | A PID SIGCONT attempt comes from the verified, current launch owner. It occurs at most once. Only success permits entry. |
| `currentAtDispatch` | Successful resume, owned child and current authority at grant, request and commit transfer. Storage sends its grant separately. Inventory uses only the inventory request. |
| `currentAtDisclosure` | Complete, successfully closed and reaped exchange, followed by a current check before release. |
| `atMostOneCommit` | Apple exact prepare precedes commit. Storage put crosses its possible-dispatch boundary at request transfer. Read and inventory routes issue no commit. A possible dispatch remains unknown through loss or failure and cannot be retried. |
| `noFallback` | One discovery of the selected role. Refusal never chooses another candidate. Valid post takes the existing script path even if the optional helper is absent or damaged. |
| `ownedUntilReaped` | No signaling without owned, armed targets. Matching reap and ownership loss are separate. Repeated stop and refused retry do no work. |
| `deniedStaysSuspended` | No TERM, grace, entry, transfer, effect or disclosure after suspended denial. A failed SIGCONT may be observed once at the verified resume site. |
| `orderedCleanup` | Denied owned child receives group SIGKILL then leader SIGKILL, both attempted regardless of errors. Remaining ends are closed once and an exact wait follows even after a close failure. Failed spawn with no child closes only. |
| `matchingReap` | A matching returned leader PID with terminal status is required to claim reap. EINTR, an unrelated PID, lost wait and budget exhaustion cannot confirm cleanup. |

Run each refutation against the named property with the original init. Each
alternate relation adds one faulty production edge to the nominal relation.
The check requires a violation with the indicated observation.

| Alternate step | Property | Required counterexample |
| --- | --- | --- |
| `guestSwapStep` | `verifiedBeforeResume` | Check accepts a spawned guest of the other build. |
| `staleCommitStep` | `currentAtDispatch` | Transfer after withdrawal at prepared commit. |
| `cleanupContinueStep` | `deniedStaysSuspended` | Cleanup SIGCONT after live mismatch, with zero requests. This is the old Apple teardown defect. |
| `skipRebindStep` | `verifiedBeforeResume` | SIGCONT after the suspended path binding changed. |
| `staleReadStep` | `currentAtDisclosure` | Release of a complete reply with a changed generation. |
| `duplicateCommitStep` | `atMostOneCommit` | Second commit transfer for the same prepared request. |
| `fallbackStep` | `noFallback` | Alternate selected after absence or damage. |
| `deniedGraceStep` | `deniedStaysSuspended` | TERM enters the grace path after denial. |
| `skipGroupKillStep` | `orderedCleanup` | Leader SIGKILL without the group attempt. |
| `skipLeaderKillStep` | `orderedCleanup` | Closing remaining ends before attempting leader SIGKILL. |
| `skipWaitAfterCloseStep` | `orderedCleanup` | Settling a failed close without attempting the matching wait. |
| `falseReapStep` | `matchingReap` | Foreign PID credited as the matching terminal wait. |
| `suspendTransferStep` | `currentAtDispatch` | Request transfer when the verified child remains suspended. |
| `reusedSignalStep` | `ownedUntilReaped` | Repeated stop attempts to signal a reaped leader number. |

## Nominal directed inventory

Each listed name must produce one regular, nonempty `<name>.itf.json`.
The nominal directory must contain exactly these 56 products.

### Live substitution and suspended path rebinding

- `storage_guest_swap_run`
- `inventory_guest_swap_run`
- `listen_guest_swap_run`
- `apple_guest_swap_run`
- `storage_binding_swap_run`
- `inventory_binding_swap_run`
- `listen_binding_swap_run`
- `apple_binding_swap_run`

### Setup, pre-spawn refusal, expiry, cancellation and failed resume

- `storage_setup_close_run`
- `voice_setup_nonblocking_run`
- `inventory_setup_close_run`
- `apple_setup_close_run`
- `spawn_failure_run`
- `pre_spawn_binding_run`
- `cancel_after_live_run`
- `storage_cancel_run`
- `storage_expiry_run`
- `inventory_cancel_run`
- `expire_before_resume_run`
- `listen_cancel_run`
- `listen_expiry_run`
- `apple_expiry_run`
- `failed_resume_run`

### Cleanup faults, wait interruption and loss

- `cleanup_failures_and_eintr_run`
- `lost_wait_run`
- `wrong_wait_pid_run`
- `wait_budget_run`

### Successful role launches and read/output refusal

- `apple_verified_success_run`
- `inventory_verified_success_run`
- `listen_verified_success_run`
- `storage_verified_success_run`
- `inventory_partial_run`
- `voice_output_refused_run`
- `delayed_read_revoked_run`
- `request_revoked_run`

### Prepared authority, single commit and uncertain dispatch

- `wrong_prepared_selector_run`
- `stale_commit_run`
- `restored_pin_new_generation_run`
- `native_permission_run`
- `commit_once_run`
- `lost_commit_reply_run`
- `partial_commit_run`
- `partial_storage_put_run`

### Admission, front door and post routing

- `absent_role_run`
- `bad_role_run`
- `alternate_role_run`
- `scratch_host_run`
- `bad_manifest_run`
- `missing_grant_run`
- `help_run`
- `usage_run`
- `platform_run`
- `post_absent_run`
- `post_bad_run`
- `post_present_run`
- `post_script_refusal_run`

## Coordinator commands and evidence

From the checked revision, run the following in the foreground in the
coordinator's owned heavy-check slots. Create fresh private output folders for
the random and directed products on each execution. Veil readiness should be
checked against the same Raven used by the wrapper.

```sh
model=odin/companion/launch.qnt
trace_dir=$(mktemp -d .raven/companion-launch.XXXXXXXX)
mkdir "$trace_dir/random" "$trace_dir/directed"
raven veil install --check
python3 -B scripts/migration/formal.py raven quint check "$model"
python3 -B scripts/migration/formal.py quint run "$model" --backend rust --invariant safe --max-samples 1000 --max-steps 60 --seed 12345 --n-traces 1000 --out-itf "$trace_dir/random/{seq}.itf.json"
python3 -B scripts/migration/formal.py quint test "$model" --backend rust --match '_run$' --seed 12345 --out-itf "$trace_dir/directed/{test}.itf.json"
python3 -B scripts/migration/formal.py --seconds 180 raven quint verify "$model" --main launch --invariant safe
```

The search uses the whole nominal reachable abstraction. Only the Rust
simulation and Rust-first refutations use the stated sample and step limits.
Require all 1000 simulation products and the exact directed inventory.
Execute each refutation using the same wrapper and unchanged reviewed source.

```sh
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" verifiedBeforeResume --main launch --step guestSwapStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" currentAtDispatch --main launch --step staleCommitStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" deniedStaysSuspended --main launch --step cleanupContinueStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" verifiedBeforeResume --main launch --step skipRebindStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" currentAtDisclosure --main launch --step staleReadStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" atMostOneCommit --main launch --step duplicateCommitStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" noFallback --main launch --step fallbackStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" deniedStaysSuspended --main launch --step deniedGraceStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" orderedCleanup --main launch --step skipGroupKillStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" orderedCleanup --main launch --step skipLeaderKillStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" orderedCleanup --main launch --step skipWaitAfterCloseStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" matchingReap --main launch --step falseReapStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" currentAtDispatch --main launch --step suspendTransferStep --seed 42 --sim-samples 20000 --sim-steps 60
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" ownedUntilReaped --main launch --step reusedSignalStep --seed 42 --sim-samples 20000 --sim-steps 60
```

Record the checked commit, exact invocation, options, model/import inputs,
engine, tool versions and Raven revision, bounds, seeds, state count,
evidence key, terminal status, full log path and relevant trace paths. Reuse
intact matching passes. An unavailable engine, incomplete log or timeout
leaves the corresponding obligation open. Apply the approved no-verdict,
single isolated system-kill retry and single-model Java exception rules.
Formal checks precede dependent Odin edits. The existing Apple teardown
repair can proceed against the existing Apple fixture after the launch gate.

## Mapping to the external native observer

Drive the fixture from decoded `inp` only. Compare snapshots and measured
events at initialization and every step. Use the production descriptor sets,
a recorder outside the child at the actual call sites, and an independent
child-entry marker. Any missing or extra observation must fail. The native
recorder retains individual descriptor identities, syscall arguments and
return values. It projects an ordered close batch to the model's batch
outcome after checking consumed owners and all applicable close results.
An EINTR retry can repeat, with the actual native limit still enforced.

| Model input or observable | Production boundary and fixture observation |
| --- | --- |
| `choose`, `admit`, `probes`, `fallback` | Front-door routes before companion discovery. Resolve the real running image and inspect the selected signed prefix and pinned role. Inject absent, damaged and alternate candidates separately and count all lookups. Preserve ordinary absence and the voice ordinary discovery contract. |
| `spawn`, `guest`, `setup`, `live`, `resume` | Observe storage `spawn_worker_with`, voice `spawn_helper` for both callers, and Apple `helper_start`. Record the group-creation and suspension flags, PID acquisition before fallible setup, live path/signature and static-role comparisons, and a separate final binding/authority check. Place one barrier between static check and spawn for the distinct signed guest and a separate barrier before rebinding the already spawned child. Count PID SIGCONT attempts even when the result is failure and the marker stays silent. |
| `entry`, `grant`, `request` | Record child entry independent of protocol. Observe storage grant descriptor transfer and `exchange_reply` separately, with the existing slots 0–4, empty argv payload and environment. Check inventory and listen choices at the voice helper interface. In Apple `run_effect`, check the current policy, signed parent and private pipes around request transfer. A denied suspended run has zero of these observations. |
| `prepare`, `commit`, `reply`, `effects` | Use the exact owned-item selector and prepared reply in `run_effect` and the Swift peer. Inject competing or foreign targets, revocation, permission loss, incomplete transfer and lost acknowledgments with an independently counted effect. For storage put observe possible dispatch at request transfer. Never use host success output to infer an effect. |
| `release`, `disclosures`, `result` | Observe Apple post-`helper_finish` reauthorization before rendering list/settings, storage completion before emitting bytes, and voice complete inventory/WAV output boundaries. Verify discarded incomplete data and preservation of prior output. Keep role-specific response codes. |
| `term`, `grace`, `killGroup`, `killLeader`, closes, `waitLeader` | Record ordered calls in storage stop/settle, voice failed-start cleanup/close, and Apple `helper_stop`/`helper_finish`. A denied child gets group kill then leader kill, remaining closes and matching reap, with no TERM, grace or drain. Resumed storage retains cooperative channel close and bounded grace, voice retains its drain and escalation, and Apple retains TERM grace where applicable. Successful finish can collect without a graceful stop. Assert exact wait target, returned PID and terminal status. Track close success independently of reap. After lost confirmation, require explicit failure and no signaling of reused IDs. |
| `post`, `scripts` | Use `change.odin`'s `NOTIFICATIONS_POST` and the independent script double. Count one valid dispatch under each helper condition and zero on bad input. Keep the helper center unchanged. |

Preserve the existing Apple before-launch swap and `APP_UNAVAILABLE` exit 5.
Run the old teardown SIGCONT native mutant against the signal recorder even
if the guest never reaches its endpoint. Existing Apple A1–A10, W1–W8,
effects and post expectations, Voice Quint and Lean checks, frozen
Homebrew/desktop inventories, and installer, publication, signing and
distribution obligations all retain their own evidence. The native
consumers, OS permission, physical capture and visible delivery require
separate evidence.
