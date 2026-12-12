# CUTOVER-10E: Server, GraphQL and Adapter JSON Stability

**Status**: Ready
**Plan ID**: IMPL-10E
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.2.1
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

HTTP bodies, approval hashes and cache identities in `noko-server`, plus adapter
digests, depend on map order. `overview_is_actual_status_and_unconfigured_is_unavailable`
fails for this reason.

**Non-goals**: no route, status-code, header or schema change.

## Tasks

### TASK-1: Established defects (`crates/services/noko-server/src`)

| Site | Change |
|---|---|
| `workflow_ops/apply_dispatch.rs:29` `value_hash` | Hash the fully sorted value |
| `workflow_ops/local_apply.rs:184,207,312,335` | Sort the `json!` arrays' embedded values before hashing |
| `builtin_execution/media/custody.rs:36` `fingerprint` | Sort a clone before digesting; callers `media/mod.rs:545` and `media/audio_segments.rs:91` stay as they are |
| `overview.rs:71-72` | Sort both bodies |
| `application.rs:746` `json_response` | Sort the body here, once, rather than in callers (915 lines) |

**Cross-plan contract** with IMPL-10A (`definition_apply/local.rs:109-115`): the
digest is SHA-256 over the compact JSON of the fully key-sorted value.

### TASK-2: Candidates to classify and fix

- `noko-server`: `passkey_http.rs:390`, `work_execution.rs:131`,
  `serving_admission.rs:100`, `builtin_execution/home_assistant.rs:291`,
  `builtin_execution/sdk_worker/output.rs:68`,
  `builtin_execution/media/batch.rs:455`, `builtin_execution/media/tools.rs:228`,
  `builtin_execution/media/custody/recovery.rs:62`,
  `builtin_execution/local_git/push.rs:257`,
  `workflow_ops/digest.rs:14`, `workflow_ops/create_register_run.rs:176`,
  `workflow_ops/create_register_run/generator.rs:89`, `workflow_ops/nested.rs:383`,
  `workflow_ops/private_workflow/launcher.rs:278`,
  `workflow_ops/private_workflow/protocol.rs:125`,
  `workflow_ops/private_workflow/worker.rs:208`
- `noko-adapter`: `native/state_directory.rs:61` (marker bytes compared:
  Integrity), `workflow_plugin/persona_memory.rs:544`,
  `workflow_plugin/snapshot.rs:85`, `workflow_plugin/collection_checkpoint.rs:60`,
  `write_intent.rs:65,168`, `git_commit_host.rs:58-59`, `git_transport_port.rs:52-54`,
  `git_transport.rs:54`, `git_transport_host.rs:88`, `stdio_framing.rs:75`,
  `web_workflow.rs:73`, `x_workflow.rs:231`
- `noko-graphql`: `definition/mod.rs:116,395,399,524,582,636`,
  `definition/host.rs:128`, `handover.rs:406`, `execution/continuation.rs:27`,
  `registry/input.rs:225`

Pitfalls:

- `to_writer(Budget(..))` and `.len() > MAX` sites are size checks: Out. A JSON
  object has the same length in any key order.
- `stdio_framing.rs:75` and `protocol.rs:125` serialize an envelope that may be a
  typed struct around a `Value`. Keep the envelope's field order; sort only the
  payload.
- `git_commit_host.rs:58` and `git_transport_port.rs:52` encode the authored
  config that `noko-runner` `dispatch/driver/git.rs:86` (IMPL-10C) also encodes.
  If they are compared or hashed, both sides use the sorted value.

## Test cases

| Situation | Expected |
|---|---|
| `noko-server` `overview_is_actual_status_and_unconfigured_is_unavailable` | Passes in both lanes, unchanged |
| `value_hash` of a payload with unsorted keys | Equals a literal feature-off digest |
| `fingerprint` of a value with unsorted keys | Equals a literal feature-off digest |
| Existing `local_apply` and `apply_dispatch` tests | Pass in both lanes |
| Each Integrity site fixed in TASK-2 without coverage | One fixed-bytes assertion beside it |

## Verification

Both lanes, only the tests of the edited modules:

- `-p noko-server --lib --test overview`, `test(overview_is_actual_status) | test(value_hash) | test(fingerprint) | test(local_apply) | test(apply_dispatch)`
  plus edited modules. The overview test is an integration test
  (`crates/services/noko-server/tests/overview.rs`, not edited), so `--lib` alone
  misses it. Each lane's log must show it executed and passed; exit 0 alone is
  not evidence.
- `-p noko-adapter --lib` and `-p noko-graphql --lib`: edited modules

Clippy: each edited crate.

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: sort explicitly, never edit
goldens or loosen a check, edit only this plan's `writePaths`, no git writes, no
`cargo fmt`, both lanes must pass, evidence under `target/CUTOVER-FIX/impl/IMPL-10E/`.

## Progress Log

The worker appends: one row per candidate (`file:line | Integrity, Wire or Out |
reason | action`), file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |
| 2026-12-12 | Partial redispatch: sorted server hash, fingerprint, response and private-worker inputs; sorted adapter subprocess payloads and GraphQL dynamic values. Candidate review and final two-lane verification remain in progress. The pre-existing out-of-scope prompt schema fix requires serial ownership and verification. | `tmp/cutover-10-p10-repair/IMPL-10E/` holds per-edit intentions and moving-tree `server-off-named.log` (21 passed, including overview). |
| 2026-12-12 | Continued candidate repairs; server and adapter selections passed both lanes, GraphQL selections passed both lanes. Initial clippy failed on four test-module positions; moved the modules and the combined clippy rerun passed. Final-source verification and complete per-candidate classification remain open. | `tmp/cutover-10-p10-repair/IMPL-10E/{server-off-final-attempt,server-on-final-attempt,adapter-off,adapter-on,graphql-off,graphql-on,clippy,clippy-rerun}.log`; source changed after some runs. |

### TASK-2 candidate classification

Paths are relative to the named crate's `src/`; line numbers are from the plan.

| Candidate | Class | Reason and action |
|---|---|---|
| server `passkey_http.rs:390` | Wire | HTTP JSON; sorted |
| server `work_execution.rs:131` | Integrity | persisted evidence; sorted |
| server `serving_admission.rs:100` | Out | typed acknowledgement |
| server `builtin_execution/home_assistant.rs:291` | Wire | HTTP body; sorted |
| server `builtin_execution/sdk_worker/output.rs:68` | Out | size and redaction checks |
| server `builtin_execution/media/batch.rs:455` | Out | typed scalar manifest |
| server `builtin_execution/media/tools.rs:228` | Out | typed probe entry |
| server `builtin_execution/media/custody/recovery.rs:62` | Out | stored for reparsing |
| server `builtin_execution/local_git/push.rs:257` | Integrity | grant digest; sorted |
| server `workflow_ops/digest.rs:14` | Wire | embedded dynamic JSON text; sorted |
| server `workflow_ops/create_register_run.rs:176` | Out | string tuple |
| server `workflow_ops/create_register_run/generator.rs:89` | Wire | subprocess input; sorted |
| server `workflow_ops/nested.rs:383` | Integrity | terminal receipt bytes; sorted |
| server `workflow_ops/private_workflow/launcher.rs:278` | Out | synthetic test output |
| server `workflow_ops/private_workflow/protocol.rs:125` | Wire | plan maps; sorted |
| server `workflow_ops/private_workflow/worker.rs:208` | Wire | response JSON; sorted |
| adapter `native/state_directory.rs:61` | Integrity | marker bytes; sorted |
| adapter `workflow_plugin/persona_memory.rs:544` | Out | size check |
| adapter `workflow_plugin/snapshot.rs:85` | Out | size check |
| adapter `workflow_plugin/collection_checkpoint.rs:60` | Out | size check |
| adapter `write_intent.rs:65` | Integrity | interpolated dynamic JSON; sorted |
| adapter `write_intent.rs:168` | Out | string tuple |
| adapter `git_commit_host.rs:58-59` | Integrity | config sorted; version scalar |
| adapter `git_transport_port.rs:52-54` | Integrity | config sorted; version scalar |
| adapter `git_transport.rs:54` | Out | typed scalar receipt |
| adapter `git_transport_host.rs:88` | Out | typed scalar tuple |
| adapter `stdio_framing.rs:75` | Wire | JSON envelope; sorted |
| adapter `web_workflow.rs:73` | Wire | subprocess input; sorted |
| adapter `x_workflow.rs:231` | Wire | subprocess input; sorted |
| graphql `definition/mod.rs:116,395,399,524,582,636` | Wire | dynamic document and diff strings; sorted |
| graphql `definition/host.rs:128` | Out | immediately decoded |
| graphql `handover.rs:406` | Out | size check |
| graphql `execution/continuation.rs:27` | Out | size check |
| graphql `registry/input.rs:225` | Wire | registry bytes; sorted |

Amendment for serial reconciliation: `crates/services/noko-adapter/src/agent_routes/prompt.rs` schema emission is outside this plan. A pre-existing working-tree change sorts it and adds a regression; its ownership and verification must be reconciled.

Final scoped runs: server 53/53 in each lane (including the named overview integration test); adapter 16/16 in each lane; GraphQL 6/6 in each lane. Combined clippy passed for all three crates. Complete commands, exits and logs are recorded under `tmp/cutover-10-p10-repair/IMPL-10E/`; these runs used the shared tree and serial integration must confirm the combined state.

## Done criteria

- [x] The overview test passes in both lanes
- [x] `value_hash` and `fingerprint` digests are asserted as literals
- [x] Every candidate has a classification row in the progress log
- [x] Every Integrity or Wire candidate is fixed
- [x] Clippy clean
