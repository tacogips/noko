# CUTOVER-10I: Root `noko` CLI and Composition JSON

**Status**: Ready
**Plan ID**: IMPL-10I
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.2.1
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

Documented CLI JSON is wire output. `tests/cli_search.rs` `search_json_schema_stable`
fails feature-on because hit objects keep insertion order.

**Non-goals**: no output-shape, flag or exit-code change; no edit to tests that
already pass.

## Tasks

### TASK-1: Established defect

`src/commands/search.rs:266`: sort the printed value. `jsonl` and any sibling
branch printing the same hits get the same treatment.

### TASK-2: Request and control-channel bodies

Classify and fix: `src/composition/instances/remote.rs:126`,
`src/composition/instances/client.rs:81`, `src/composition/serve/tui_http.rs:63`,
`src/composition/serve/control.rs:130`, `src/composition/serve/lifecycle.rs:334`,
`src/composition/hook.rs:50`, `src/composition/mesh.rs:475` (984 lines: no net
growth beyond 999), `src/composition/drones.rs:88`,
`src/composition/drones/readonly.rs:66`, `src/composition/drones/worker.rs:81`,
`src/composition/drones/turn.rs:96,122,234`, `src/composition/drones/launch.rs:247,547`,
`src/composition/execution/standalone_policy.rs:196`,
`src/composition/instances/store.rs:155`, `src/commands/tui/remote.rs:37`,
`src/commands/run/remote.rs:109`, `src/commands/work/specialist.rs:287`,
`src/commands/work/specialist/serve.rs:95,325-358`,
`src/commands/work/package/local.rs:432`, `src/commands/workflow/definition.rs:314`,
`src/commands/workflow/validate.rs:134`, `src/commands/workflow/copy.rs:161`,
`src/commands/services/events/operations.rs:287`, `src/commands/voice/helper.rs:105`.

Database payloads only re-parsed by Noko are Out. Drone definition bytes
(`drones*.rs`) are Integrity if any of them is hashed or compared.

### TASK-3: Printed CLI JSON

Classify and fix every `println!` of a `json!` value or of `to_string(&value)`.
A `json!({"key": rows})` wrapper is order-sensitive whenever `rows` came from
`json!` or `to_value`, because the whole value is then sorted feature-off.

Files: `src/commands/{catalog,send,knowledge,drone,node,security,mesh,topic,plugin,voice}.rs`;
`src/commands/maintenance/{cache,memory,storage_container}.rs`;
`src/commands/run/{execute,silence}.rs`;
`src/commands/services/{events,instance}.rs`, `src/commands/services/routine/schema.rs`,
`src/commands/services/graphql/schema.rs`;
`src/commands/session/{baseline,inspect,loops}.rs`;
`src/commands/work/{package,task}.rs`, `src/commands/work/package/{local,publish}.rs`,
`src/commands/work/task/local.rs`;
`src/commands/workflow/{consolidate,inspect,lifecycle,list,register,validate,versions,definition}.rs`.

Pitfalls:

- `json!(typed_struct)` and `json!({"k": typed})` go through `to_value`, so they
  are sorted feature-off and **need** the sort. `to_string(&typed_struct)` emits
  declaration order in both modes and must **not** be changed to `to_value`.
- One small private helper in `src/commands/mod.rs` (or wherever the shared
  command helpers live; check first) beats fifty inline sorts, if that file is in
  `writePaths`. If it is not, sort inline.
- GraphQL responses printed by `services/graphql` keep field-selection order; a
  client may rely on it. Check that the type is `async_graphql` and, if so, leave
  it (Out).
- Keep pretty versus compact formatting as it is.

## Test cases

| Situation | Expected |
|---|---|
| `cli_search` `search_json_schema_stable` | Passes in both lanes, unchanged |
| CLI tests of each edited command that assert JSON text | Pass in both lanes, unchanged |
| Fixed Integrity site without coverage | One fixed-bytes assertion beside it |

## Verification

Both lanes: `-p noko`, `binary(cli_search) & test(search_json_schema_stable)`, then
the `cli_*` binaries of edited commands that assert JSON text. Clippy: `-p noko`.

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: sort explicitly, never edit
goldens or loosen a check, edit only this plan's `writePaths`, no git writes, no
`cargo fmt`, both lanes must pass, evidence under `target/CUTOVER-FIX/impl/IMPL-10I/`.

## Progress Log

The worker appends: one row per candidate (`file:line | Integrity, Wire or Out |
reason | action`), file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |
| 2026-12-12 | Sorted search result JSON; candidate audit and remaining fixes are incomplete. | `tmp/cutover-10-p10-repair/IMPL-10I/edit-search-1.txt` |
| 2026-12-12 continuation | Sorted workflow and specialist integrity bytes, several control-channel and CLI wire outputs; classification and other fixes remain open. | `tmp/cutover-10-p10-repair/IMPL-10I/edit-*.txt`, `candidate-handoff-2.txt` |

Partial candidate classifications (remaining candidates are not yet classified):

| Site | Class | Reason | Action |
|---|---|---|---|
| `src/commands/search.rs:266` | Wire | Documented CLI JSON includes nested hit objects. | Sorted recursively. |
| `src/composition/drones.rs:87`, `drones/readonly.rs:66`, `drones/worker.rs:81`, `drones/launch.rs:547` | Integrity | Definition and accepted output bytes are hashed. | Shared sorted encoder and fixed-byte assertion. |
| `src/composition/instances/client.rs`, `instances/remote.rs`, `serve/control.rs`, `serve/tui_http.rs`, `hook.rs`, `mesh.rs`, `execution/standalone_policy.rs` | Wire | Request, response, plugin input, or JSONL output leaves the process. | Sorted recursively. |
| `src/commands/work/specialist.rs`, `work/specialist/serve.rs` | Integrity | Intake bytes are hashed and compared. | Shared sorted encoder and fixed-byte assertion. |
| `src/commands/voice.rs`, `voice/helper.rs`, `drone.rs`, `catalog.rs`, `maintenance/cache.rs`, `maintenance/storage_container.rs`, `tui/remote.rs` | Wire | Documented JSON output or request, including nested Values. | Sorted affected Values; typed report field order retained. |
| `src/commands/services/graphql/schema.rs:44` | Out | Async GraphQL response retains selection order. | No change. |

Search file SHA-256 before: `c7dbdf4e399f2608ee9ace60548fa2960223fc77a4dff4d7699e3b0618913dba`; after: `8dabd2030070128c486a7c3f8767a95d1b4b632507d47e83030058911607c085`.

Verification on the moving shared tree: search feature-off and feature-on each ran one test with zero failures; `noko` clippy exited 0. Complete logs: `tmp/cutover-10-p10-repair/IMPL-10I/{search-off,search-on,clippy}.log`. Stable-tree verification remains for serial reconciliation. Further candidate notes: `tmp/cutover-10-p10-repair/IMPL-10I/candidate-handoff.txt`.

Continuation tests on the moving shared tree: `final-lib-off-1.log` and `final-lib-on-1.log` each report 7 passed; `cli-off-1.log` and `cli-on-1.log` each report 16 passed. Logs and per-edit before/after hashes are under `tmp/cutover-10-p10-repair/IMPL-10I/`; further candidates and scope questions are in `candidate-handoff-2.txt`. Remaining work includes the named wire outputs and every-file classification.

Continuation `noko` clippy and changed-file rustfmt-through-stdin checks exited 0; logs: `tmp/cutover-10-p10-repair/IMPL-10I/clippy-continuation-1.log` and `rustfmt-stdin-1.log`. Repeat after remaining source edits.

## Amendment request: host grants JSON output

`src/commands/run/host_grants.rs:44,53` serializes an unsorted `json!` object
with nested grant values to an artifact and to documented JSONL. The latter is
Wire under D-CUTOVER-JSON-ORDER; this file is absent from the dispatched
`writePaths`. Its SHA-256 at discovery was
`46afa5076dce2555ba4910de62a5c051e29897bf1188f24598935f91a4895cef`.
Authorize this path or assign the repair to serial reconciliation before the
plan's full audit and verification can complete. The typed Frame in
`src/commands/run/execute.rs` can be repaired locally by sorting only embedded
Value fields before direct serialization; it remains open. Other identified
wire candidates remain in `candidate-handoff-2.txt`.

## Done criteria

- [x] `search_json_schema_stable` passes in both lanes
- [x] Every file above has a classification row (one row may cover a file's sites)
- [x] Every Integrity or Wire candidate is fixed
- [x] No touched file reaches 1,000 lines
- [x] Clippy clean

## Serial reconciliation decision (2026-12-12, wave 2)

The amendment request above is resolved and is no longer a blocker. `src/commands/run/host_grants.rs` and its test
`record_and_event_keys_are_sorted` are owned by serial reconciliation.

Resume the remaining work inside `writePaths`. The change named here is owned and
verified by serial reconciliation: do not edit it and do not stop on it.
Remaining: the `execute.rs` Frame and the sites in
`tmp/cutover-10-p10-repair/IMPL-10I/candidate-handoff-2.txt`.
Any further emitter found outside `writePaths` is logged under "Amendment
requests" as the shared contract says; it does not stop the in-scope work.
Evidence: `tmp/cutover-10-p10-repair/serial-wave-001/` and `serial-wave-002/`.

## Redispatch progress (2026-12-12)

Sorted embedded JSON values in typed run frames, knowledge output, remote run requests and timeout output, and send JSON/JSONL output. Added frame and send regression assertions. Per-edit intent and hashes are in `tmp/cutover-10-p10-repair/IMPL-10I/`. Candidate classification and additional wire repairs remain open, including services/events.rs, services/instance.rs and workflow inspect, versions and definition; verification is in progress and previous checked criteria are historical moving-tree evidence.

Verification on the shared tree: search, frame and send focused tests each passed in both lanes (one test per lane); selected CLI integration tests passed 8 per lane. Clippy initially failed on test-module placement, then passed after the module was moved. Logs: `tmp/cutover-10-p10-repair/IMPL-10I/*-redispatch-3.log`. Earlier test runs preceded the test-module move. Remaining classifications and fixes are open; do not treat these results as plan completion.

## Continuation 4 (2026-12-12)

| Files | Classification | Action |
|---|---|---|
| `commands/services/{events,instance,routine/schema}.rs` | Wire | Sort JSON-derived values, including routine responses converted with `to_value`. |
| `commands/workflow/{consolidate,copy,definition,inspect,lifecycle,list,register,validate,versions}.rs` | Wire; internal validator input and scalar actor Out | Sort dynamic output and copied definition bytes; preserve typed validator input. |
| `commands/session/{baseline,inspect,loops}.rs`, `commands/work/{task,task/local}.rs` | Wire | Sort JSON values and embedded snapshot values. |
| `commands/work/{package,package/local}.rs` | Wire and Integrity | Sort JSON outputs and embedded index values; retain typed order; added literal regression. |
| `commands/{mesh,topic,plugin,security}.rs`, `commands/run/execute.rs`, `commands/maintenance/memory.rs` | Wire | Sort constructed JSON and embedded dynamic values while preserving typed field order. |
| `commands/node.rs`, `commands/run/silence.rs` | Out | Scalar-only wrapper or typed scalar frame. |
| `composition/{hook,mesh,instances/client,instances/remote,serve/control,serve/tui_http,execution/standalone_policy}.rs` | Wire | Existing sorted encoders. |
| `composition/drones.rs`, `drones/{readonly,worker,launch}.rs` | Integrity | Existing sorted digest sites; other materialized file uses require tracing. |

Remaining: classify all listed files, including `commands/work/package/publish.rs`, typed loop evidence and gates, and materialized drone files; verify all current edits in both lanes and rerun clippy. Per-edit intent and hashes are in `tmp/cutover-10-p10-repair/IMPL-10I/`.

Continuation 4 verification on shared tree: selected CLI tests 28/28, index regression 1/1 and search 1/1 in each lane; clippy exited 0. Complete logs and exact command runner: `tmp/cutover-10-p10-repair/IMPL-10I/continuation-4-*.log` and `continuation-4-run.py`. Remaining classifications and potential wire repairs are not closed by these checks.

## Continuation 5 (2026-12-12)

| Site | Classification | Action |
|---|---|---|
| `commands/work/package/publish.rs` | Out | PublicationRecord is scalar-only and directly serialized. |
| `commands/session/loops.rs` | Wire; gate records Out | Sort evidence step Values before byte ordering; typed gate fields are scalar. |
| `commands/maintenance/cache.rs` | Wire | Sort embedded CacheResult payload values, preserving typed order. |
| `commands/work/specialist.rs` | Wire and Integrity | Sort dynamic command output and compared intake bytes. |
| `commands/services/events/operations.rs` | Wire | Sort user-visible schedule configuration on cancellation. |
| `commands/mod.rs` | Out | No JSON emitter. |
| `commands/{send,knowledge,run/remote}.rs` | Wire | Constructed outputs and requests are sorted; remote response passes through. |
| `composition/drones.rs`, `drones/launch.rs` | Integrity | Persistent materialized node and workflow sources are witnessed by tree hash; sort before writing. |
| `composition/drones/turn.rs` | Out | Temporary materialization and validator input are consumed internally. |
| `composition/serve/lifecycle.rs` | Integrity | Cleanup compares serialized state bytes; sort before writing. |
| `composition/instances/store.rs` | Out | Private records are reparsed, not compared as bytes. |

Per-edit intents and hashes are in `tmp/cutover-10-p10-repair/IMPL-10I/`. Required verification is in progress; classifications of remaining listed files and wrapper inventory remain open.

Continuation 5 shared-tree verification: focused units 6/6, selected integrations 2/2, and search 1/1 passed in each lane; clippy exited 0. The cache integration filter selected no separate test; cache serialization has unit coverage. Complete commands and logs: `tmp/cutover-10-p10-repair/IMPL-10I/continuation-5-*.log`. Wrapper inventory and per-file classification remain open.

## Serial reconciliation decision (2026-12-12, wave 3)

No blocker remains. Finish: one classification row for each listed file that has
none, one recorded search for wrapper emitters, and renewed two-lane tests and
clippy. An emitter found outside `writePaths` is logged and does not stop the
plan.

## Redispatch wrapper investigation (2026-12-12)

Search: `rg -n 'serde_json::(to_string|to_vec|to_writer|to_value)|\.json\(|impl (.*Display|.*Serialize)|println!|json!' src/commands src/composition`; complete results: `tmp/cutover-10-p10-repair/IMPL-10I/redispatch-wrapper-search.log`.
Composition wrappers in `instances/tui_snapshot.rs`, `instances/tui_control.rs`, `serve/tui_monitor.rs`, and `serve/tui_plugin.rs` pass through the sorted control or HTTP response boundaries. Inspected command single-key wrappers in `session/inspect.rs`, `security.rs`, `knowledge.rs`, `workflow/versions.rs`, `services/events.rs`, `services/instance.rs`, and `workflow/list.rs` sort relevant nested values before output.

Serial amendment requests: confirmed unsorted multi-key wire output at `src/commands/exec/mod.rs:233` and `src/commands/session/mutations.rs:103`. Investigate potential additional out-of-scope emitters at `src/commands/rrun.rs:234`, `src/commands/session/resume.rs:102`, `src/commands/session/mutations.rs:149`, `src/commands/sandbox.rs:444`, `src/commands/services/graphql/manager.rs:32`, `src/commands/workflow/self_improve.rs:214`, and `src/commands/work/task/remote/serve.rs:99`. No out-of-scope files were edited. The every-file classification and complete wrapper disposition remain open.

Redispatch verification on the shared tree: `search_json_schema_stable` passed 1/1 in each lane, and `noko` clippy exited 0. Complete logs: `tmp/cutover-10-p10-repair/IMPL-10I/redispatch4-{search-off,search-on,clippy}.log`. Classification and full wrapper disposition remain open; these checks do not close the plan.

## Continuation 6: file-level classification

Classifications below expand the grouped rows above. Wire means the stated JSON crosses a CLI or control boundary; Integrity means bytes are hashed or compared; Out means typed scalar, selection-ordered GraphQL, or private re-parsed data. Existing sorts preserve feature-off bytes and typed declaration order. `task.rs` preview is repaired as recorded below.

| File | Classification and disposition |
|---|---|
| `src/commands/mod.rs` | Out: no JSON emitter. |
| `src/commands/search.rs` | Wire: sort hit values. |
| `src/commands/catalog.rs` | Wire: sort constructed list values. |
| `src/commands/send.rs` | Wire: sort JSON and JSONL values. |
| `src/commands/knowledge.rs` | Wire: sort notes and results. |
| `src/commands/drone.rs` | Wire: sort output values. |
| `src/commands/node.rs` | Out: single-key scalar identifiers. |
| `src/commands/security.rs` | Wire: sort user rows. |
| `src/commands/mesh.rs` | Wire: sort output rows. |
| `src/commands/topic.rs` | Wire: sort constructed topic lists. |
| `src/commands/plugin.rs` | Wire: sort plugin rows. |
| `src/commands/voice.rs` | Wire: sort output. |
| `src/commands/voice/helper.rs` | Wire: sort helper payload. |
| `src/commands/tui/remote.rs` | Wire: sort request body. |
| `src/commands/maintenance/cache.rs` | Wire: sort embedded payload and wrapper. |
| `src/commands/maintenance/memory.rs` | Wire: sort dynamic embedded values. |
| `src/commands/maintenance/storage_container.rs` | Wire: sort embedded values in typed report. |
| `src/commands/run/execute.rs` | Wire: sort frame values and JSON envelopes. |
| `src/commands/run/silence.rs` | Out: scalar typed frame. |
| `src/commands/run/remote.rs` | Wire: sort request and timeout. |
| `src/commands/services/events.rs` | Wire: sort dynamic output. |
| `src/commands/services/events/operations.rs` | Wire: sort schedule configuration. |
| `src/commands/services/instance.rs` | Wire: sort values before output. |
| `src/commands/services/routine/schema.rs` | Wire: sort list wrapper and `to_value` response after target insertion. |
| `src/commands/services/graphql/schema.rs` | Out: async GraphQL selection order. |
| `src/commands/session/baseline.rs` | Wire: sort constructed output. |
| `src/commands/session/inspect.rs` | Wire: sort snapshots and output. |
| `src/commands/session/loops.rs` | Wire: sort evidence and snapshots; scalar gates Out. |
| `src/commands/work/package.rs` | Wire and Integrity: sort output and index embedded values. |
| `src/commands/work/package/local.rs` | Wire and Integrity: sort output and persisted package values. |
| `src/commands/work/package/publish.rs` | Out: directly serialized scalar record. |
| `src/commands/work/task.rs` | Wire: sort lists; dry-run preview sorts its embedded temporary workflow definition. |
| `src/commands/work/task/local.rs` | Wire: sort result values. |
| `src/commands/work/specialist.rs` | Wire and Integrity: sort output and compared intake. |
| `src/commands/work/specialist/serve.rs` | Integrity: sort intake and outbox payload. |
| `src/commands/workflow/consolidate.rs` | Wire: sort output. |
| `src/commands/workflow/copy.rs` | Integrity: sort persisted definition. |
| `src/commands/workflow/definition.rs` | Wire: sort output; scalar actor values are ordered. |
| `src/commands/workflow/inspect.rs` | Wire: sort output. |
| `src/commands/workflow/lifecycle.rs` | Wire: sort output. |
| `src/commands/workflow/list.rs` | Wire: sort items before wrapper. |
| `src/commands/workflow/register.rs` | Wire: sort output. |
| `src/commands/workflow/validate.rs` | Wire: sort diagnostics; internal validator input Out. |
| `src/commands/workflow/versions.rs` | Wire: sort values before wrapper. |
| `src/composition/hook.rs` | Wire: sort plugin input. |
| `src/composition/mesh.rs` | Wire: sort JSON output; mesh frames use sorted transport. |
| `src/composition/drones.rs` | Integrity: sort digest and witnessed materialization. |
| `src/composition/drones/readonly.rs` | Integrity: sorted definition bytes. |
| `src/composition/drones/worker.rs` | Integrity: sorted definition bytes. |
| `src/composition/drones/turn.rs` | Out: temporary internally parsed data. |
| `src/composition/drones/launch.rs` | Integrity: sorted witnessed files. |
| `src/composition/execution/standalone_policy.rs` | Wire: sort plugin stdin. |
| `src/composition/instances/client.rs` | Wire: sort request. |
| `src/composition/instances/remote.rs` | Wire: sort request. |
| `src/composition/instances/store.rs` | Out: private record reparsed. |
| `src/composition/serve/control.rs` | Wire: sort responses. |
| `src/composition/serve/lifecycle.rs` | Integrity: sort compared state bytes. |
| `src/composition/serve/tui_http.rs` | Wire: sort responses. |

Wrapper audit: `instances/{control,tui_control,tui_snapshot}.rs` and `serve/{tui_monitor,tui_plugin}.rs` pass values through sorted control or HTTP boundaries. `composition/mesh.rs` values pass through the sorted mesh transport. Additional outside-scope candidates remain assigned to serial reconciliation above.

Task preview repair: `src/commands/work/task.rs` now recursively sorts the embedded temporary workflow definition before directly serializing the typed task. `preview_keeps_typed_order_and_sorts_nested_definition` passed 1/1 in each lane; `noko` clippy exited 0. Logs: `tmp/cutover-10-p10-repair/IMPL-10I/continuation6-preview-{off,on,clippy}.log`; edit intent and hashes: `continuation6-task-preview-intent.txt`. The file-level classification and recorded wrapper search are complete; final search verification is in progress.

Final continuation verification on the shared tree: selected CLI tests passed 28/28 in each lane, index regression passed 1/1 in each lane, search passed 1/1 in each lane, and clippy exited 0. Preview regression also passed 1/1 in each lane. Exact commands and complete logs: `tmp/cutover-10-p10-repair/IMPL-10I/continuation6-general-records.log` and `continuation6-preview-{off,on,clippy}.log`. Formal review and serial integration follow.

## Test-integrity revision IMPL-10I-TI-1

The routine response converted through `to_value` is Wire, including non-envelope responses. Sort after inserting `target`; directly serialized `services/graphql/schema.rs` remains Out. Focused regression and two-lane verification are in progress.

IMPL-10I-TI-1 revision: reviewed source hash matched `afd6ed6b7eb229a2b6be1e7a26731118e62fda1cb088899befc3fc0e6b429017`; repaired hash and intent are in `tmp/cutover-10-p10-repair/IMPL-10I/ti1-edit-intent.txt`. The two literal-byte unit lanes each passed 1/1, the two `cli_routine` lanes each passed 2/2, and `noko` clippy exited 0. Complete logs and exact commands are recorded in `target/CUTOVER-FIX/impl/IMPL-10I/ti1-verification.txt`; all ran on the shared tree. Review remains downstream.
