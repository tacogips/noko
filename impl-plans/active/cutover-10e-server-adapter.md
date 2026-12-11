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

## Done criteria

- [ ] The overview test passes in both lanes
- [ ] `value_hash` and `fingerprint` digests are asserted as literals
- [ ] Every candidate has a classification row in the progress log
- [ ] Every Integrity or Wire candidate is fixed
- [ ] Clippy clean
