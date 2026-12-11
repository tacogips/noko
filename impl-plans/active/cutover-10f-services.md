# CUTOVER-10F: Remaining Service Encoders

**Status**: Ready
**Plan ID**: IMPL-10F
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.2.1
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

The services not covered by IMPL-10E contain encoders that may hash or send a
`Value` whose key order follows `preserve_order`. None has a known failing test;
the design requires every one to be classified and the order-sensitive ones
fixed.

**Non-goals**: no edit to a crate whose candidates are all Out.

## Tasks

### TASK-1: Classify and fix

| Crate | Candidates |
|---|---|
| `noko-mesh` | `bundle.rs:90,344`, `framing.rs:175`, `transport.rs:499,545,620,872`, `delegate_main.rs:877`, `delegate_sub.rs:357,670,773,981` (987 lines: no net growth), `delegate_sub/answer_delivery.rs:106`, `delegate_sub/prepare_failure.rs:71`, `telemetry.rs:274` |
| `noko-orchestrator` | `resolver.rs:27,45`, `archetypes.rs:238`, `approval.rs:229,254,440`, `distill.rs:154,168`, `inbox.rs:132,209,307`, `receipt.rs:45`, `state.rs:225,434`, `send.rs:836` |
| `noko-events` | `dedupe.rs:129,149`, `validate.rs:158`, `receipts.rs:34`, `sources/webhooky.rs:143,156`, `sources/registry.rs:370,396` |
| `noko-chat` | `http.rs:90` (provider request body) |
| `noko-plugin` | `approval.rs:151`, `registry.rs:126`, `registry/record.rs:74`, `registry/suppression.rs:58`, `launcher/environment.rs:129,183`, `lifecycle/installed/journal.rs:65` |
| `noko-publicweb` | `discovery.rs:69` (request body), `browser/confined.rs:696` |
| `noko-sandbox` | `mount_broker/executor.rs:526` (engine request body), `mount_broker/helper.rs:468`, `mount_broker/custody.rs:839`, `mount_broker/custody/engine.rs:124,282,325`, `mount_broker/custody/podman_init.rs:136,208`, `mount_broker/custody/stage_records.rs:116`, `container_run/apple/custody.rs:323,353,371`, `worker.rs:383`, `plugin_launch/stream.rs:140` |
| `noko-tasks` | `autonomous.rs:14`, `autonomous_model.rs:148` |
| `noko-bot` | `activity.rs:171,201`, `memory.rs:109,221,244`, `requests.rs:94` |
| `noko-modelcatalog` | `merge.rs:52` (sort key), `registry.rs:49` |
| `noko-app-core` | `sandbox_policy.rs:141`, `supervisor.rs:57` |

Guidance:

- First question per site: can the payload hold a `Value` or `Map` at any depth?
  If it is fully typed, it is Out. Record that and move on.
- For `noko-orchestrator` `resolver`, `archetypes` and `approval`, and
  `noko-mesh` `bundle.rs:344`, the bytes of a workflow definition are written or
  hashed. Check the definition type for embedded `Value` config before ruling it
  Out. Where one is hashed and also re-read, both sides use the same sorted
  bytes.
- Fix at the shared emitter where several sites reach it (for example
  `framing.rs:175` or the `transport.rs` frame writer).
- `caps.rs:79` and `bundle.rs:90` already use a canonicalizer: Out.

## Test cases

| Situation | Expected |
|---|---|
| Each fixed Integrity site | One assertion: input with unsorted keys -> literal feature-off bytes or digest, in both lanes |
| Each fixed Wire site | Existing tests pass in both lanes; add one sorted-body assertion only if no test reads the body |
| No fixable site in a crate | No edit; no test run needed |

## Verification

Both lanes, only the tests of edited modules. Clippy: each edited crate.

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: sort explicitly, never edit
goldens or loosen a check, edit only this plan's `writePaths`, no git writes, no
`cargo fmt`, both lanes must pass, evidence under `target/CUTOVER-FIX/impl/IMPL-10F/`.

## Progress Log

The worker appends: one row per candidate (`file:line | Integrity, Wire or Out |
reason | action`), file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |
| 2026-12-12 | Partial classification and workflow-definition digest fix; remaining candidates and both verification lanes open. | `tmp/cutover-10-p10-repair/IMPL-10F/` |

| Candidate | Classification and payload | Action |
|---|---|---|
| orchestrator `resolver.rs:27` | Integrity; dynamic workflow `Value` | Sort recursively before hashing. |
| orchestrator `resolver.rs:45` | Out; dynamic `Value` used only for validation | No change. |
| orchestrator `approval.rs:440` | Integrity; dynamic workflow `Value` | Reuse sorted definition bytes for verification. |
| events `dedupe.rs:129,149` | Out; string keys | No change. |
| events `validate.rs:158` | Out; size check | No change. |
| events `sources/webhooky.rs:143,156` | Out; existing recursive canonicalizer | No change. |
| events `receipts.rs:34` | Out; receipt with dynamic payload is re-parsed | No change. |
| events `sources/registry.rs:370,396` | Out; persisted dynamic payload is re-parsed | No change. |
| bot `activity.rs:171,201` | Out; typed activity and session state | No change. |
| bot `memory.rs:109,221,244` | Out; typed memory entries and authority | No change. |
| bot `requests.rs:94` | Out; typed request kind | No change. |
| modelcatalog `merge.rs:52` | Out; typed model entries and ordered collections | No change. |
| modelcatalog `registry.rs:49` | Out; typed state and ordered collections | No change. |
| tasks `autonomous.rs:14` | Out; typed fingerprint inputs | No change. |
| publicweb `discovery.rs:69` | Wire; provider request `Value` | Sort recursively and assert sorted body; lane tests pending. |
| publicweb `browser/confined.rs:696` | Out; typed configuration and reply | No change. |
| sandbox `mount_broker/executor.rs:526` | Wire; dynamic container create request body | Fix and verification pending. |
| sandbox `worker.rs:383` | Wire; typed frames containing dynamic maps and values | Amendment request below; fix pending. |
| mesh `transport.rs:499,545,872` | Wire; typed RPC with dynamic parameters or results | Fix and verification pending. |

Resolver SHA-256 after edit: `dd99055463eb099aa3e7ead185ed60f231720ec6810fb6f9cf183b101e28745b`.
Approval SHA-256 after edit: `417e6a732ed69a27da6f1dd60b7616d9d6130748d70aa7877ff62c0b2df1c599`.
Pre-edit snapshots, hashes, and edit intentions are preserved under the evidence directory.
Discovery SHA-256 after edit: `d4f748cd0296d68d891b87346210a4e634bff88c61eb05b74c8237004fc51afc`.

Focused orchestrator and publicweb tests each passed once in each feature lane;
both crate clippy checks exited zero. Commands and complete logs are under
`tmp/cutover-10-p10-repair/IMPL-10F/`; these checks ran on the moving shared tree.

### Amendment requests

- `crates/services/noko-sandbox/src/worker/wire.rs`: worker protocol types contain
  nested `Value` and `Map` fields, including flattened maps. Sorting the entire
  typed frame would change declaration order; authorize field-level serialization
  changes and their tests or assign an equivalent in-scope solution at reconciliation.

## Done criteria

- [x] Every candidate has a classification in the progress log with its payload type
- [x] Every in-scope Integrity or Wire candidate is fixed and covered in both lanes, with the worker protocol assigned to serial reconciliation
- [x] No touched file reaches 1,000 lines
- [x] Clippy clean for each edited crate on the host; Linux-only module excluded

## Serial reconciliation decision (2026-12-12, wave 2)

The amendment request above is resolved and is no longer a blocker. `crates/services/noko-sandbox/src/worker/wire.rs` and the test
`embedded_json_is_sorted_and_typed_fields_keep_their_order` are owned by serial
reconciliation.

Resume the remaining work inside `writePaths`. The change named here is owned and
verified by serial reconciliation: do not edit it and do not stop on it.
Remaining: mesh `transport.rs`, the sandbox container requests and the open
candidate rows, in both lanes.
Any further emitter found outside `writePaths` is logged under "Amendment
requests" as the shared contract says; it does not stop the in-scope work.
Evidence: `tmp/cutover-10-p10-repair/serial-wave-001/` and `serial-wave-002/`.


### Redispatch progress (2026-12-12)

- Mesh `transport.rs`: Wire; typed RPC frames contain dynamic parameters, results and error data. Sort embedded values and retain typed field order; literal-byte test added.
- Sandbox `mount_broker/executor.rs`: Wire; dynamic container create request. Sort the body; literal-byte test added. The mount broker is Linux-only and its test selects zero tests on the Darwin host. Both Linux feature lanes remain required.
- Mesh `delegate_sub.rs:357`: Integrity; arbitrary answer `Value` is serialized and compared byte-for-byte on retry. Matching rollback serialization is in `delegate_sub/answer_delivery.rs:106`. Fix and regression remain open.
- Mesh `delegate_sub.rs:670`: Wire; typed escalation parameters embed dynamic `kind`. Fix and verification remain open.
- Further candidate classifications and per-crate verification remain open. Redispatch edit intentions and verification logs are in `tmp/cutover-10-p10-repair/IMPL-10F/`.

## Serial reconciliation decision (2026-12-12, wave 3)

Linux-only behavior is out of scope for this run (dispatch
`outOfScopeEdgeCases`, design section 5.2), so the `mount_broker` test that
selects zero tests on this host is recorded as unverified and does not block.
A cross-target compile was tried and failed only because the host has no Linux C
compiler (`serial-wave-003/linux-check.log`). Remaining, all in `writePaths`:
`delegate_sub.rs` answer retry and escalation `kind`,
`delegate_sub/answer_delivery.rs` rollback, and the open candidate rows.

### Continuation 4 (2026-12-12)

- Mesh answer storage and rollback share recursively sorted answer bytes; the
  escalation outbox sorts only its embedded `kind`. Added literal storage,
  retry and outbox tests. An injected-failure test verifies rollback and retry;
  it passed once per lane and final mesh clippy exited 0.
- Chat `http.rs:90`: Wire, arbitrary provider request `Value`; sort recursively.
- Plugin `launcher/environment.rs:183`: Wire, arbitrary child-process event
  `Value`; sort recursively. `:129`: Out, typed string list.
- Plugin `registry.rs:126`, `registry/record.rs:74`,
  `registry/suppression.rs:58`, `approval.rs:151`, and
  `lifecycle/installed/journal.rs:65`: Out, typed records, ordered sets or
  fixed digest formatting.
- Tasks `autonomous_model.rs:148`: Out, generic message re-parsed before use.
- Orchestrator `distill.rs:154,168`: Out, typed proposals and proposal digest;
  `archetypes.rs:238`: Out, dynamic definition re-parsed for validation.
- Focused mesh/chat unit tests: 4 passed in each lane; plugin event test: 1
  passed in each lane; mesh integration tests: 3 passed in each lane. Clippy
  for mesh, chat and plugin exited 0. Complete commands and logs are under
  `tmp/cutover-10-p10-repair/IMPL-10F/continuation4-*`.
- Remaining candidate and wrapper inventory and their associated verification
  remain open; no completion criteria closed.
  Tests ran on the shared tree and need settled-tree integration verification.

### Continuation 5 inventory (2026-12-12)

Original plan line numbers identify each site.

| Candidate | Classification and payload | Action |
|---|---|---|
| mesh `bundle.rs:90` | Integrity; workflow Value and bundle map | Existing recursive canonicalizer. |
| mesh `bundle.rs:344` | Out; workflow Value serialized only for validation and parsing | None. |
| mesh `framing.rs:175` | Out; typed ArtifactHeader | None. |
| mesh `transport.rs:499,545,620,872` | Wire; RPC typed envelope with dynamic params, result or error data | Embedded values sorted by frame encoder. |
| mesh `delegate_main.rs:877` | Out; single-key typed EscalationAnswer | None. |
| mesh `delegate_sub.rs:357` and `answer_delivery.rs:106` | Integrity; arbitrary answer Value compared with stored bytes | Shared canonical answer encoding. |
| mesh `delegate_sub.rs:670` | Wire; typed escalation containing dynamic kind | Sort kind before persisting outbox. |
| mesh `delegate_sub.rs:773,981`, `prepare_failure.rs:71` | Out; typed ResultParams with typed receipts and artifact headers | None. |
| mesh `telemetry.rs:274` | Out; typed NodeTelemetry cached and re-parsed | None. |
| orchestrator `inbox.rs:132,209` | Out; typed InboxCommand, including its byte comparison | None. |
| orchestrator `inbox.rs:307` | Out; dynamic result stored then re-parsed | None. |
| orchestrator `approval.rs:229,254` | Out; dynamic preview or typed launch with embedded values stored then re-parsed | None. |
| orchestrator `state.rs:225,434` | Out; typed drone or escalation records stored and re-parsed | None. |
| orchestrator `receipt.rs:45`, `send.rs:836` | Out; typed DroneCompletionReceipt | None. |
| app-core `sandbox_policy.rs:141` | Out; typed binary policy stored and re-parsed | None. |
| app-core `supervisor.rs:57` | Out; scalar diagnostic fields | None. |
| sandbox `container_run/apple/custody.rs:323,353,371` | Out; typed recovery records re-parsed | None. |
| sandbox `plugin_launch/stream.rs:140` | Out; string conversion, not JSON | None. |
| sandbox `worker.rs:383` | Wire; typed frame with embedded dynamic values | Serial reconciliation owns `worker/wire.rs` per wave 2. |
| sandbox Linux mount broker candidate sites | Outside this run; Linux-only behavior | Existing executor fix retained, verification not claimed. |

Mesh wrapper inventory: `node_main_session`, `delegate_sub/executor`,
`delegate_sub/outbox_transport`, `node_sub_events`, `bundle`, and `node` feed
requests, notifications or responses through the transport frame encoder,
which sorts embedded dynamic values. `delegate_sub/executor.rs:332` reparses
its Value as policy. Orchestrator `caps.rs:79` recursively canonicalizes its
dynamic input before hashing. Chat provider adapters pass their dynamic bodies
through `http.rs`'s sorted encoder; plugin event stream payloads pass through
`launcher/environment.rs`'s sorted encoder.

Additional wrapper classifications: `noko-events/src/plugin_hooks.rs:78`
passes dynamic event payloads through the sorted plugin event encoder. Task
topic, tree and board serializers store typed values; autonomous messages are
re-parsed. Bot `epochs.rs:90` stores dynamic receipt text which inspected
consumers parse or copy; no byte comparison or raw external emitter was found.
Sandbox `container_storage.rs` exposes a typed report with dynamic usage;
the `src/commands/maintenance/storage_container.rs` CLI encoder sorts its
embedded values and is owned by IMPL-10I. `worker/privacy.rs:32` serializes a
string for secret scanning. `WorkerNode.sandbox` is an optional Value without a
sort attribute, but `WorkerRequest::validate` rejects any present value before
`encode_worker_request` serializes it, so it is Out for accepted requests.

The chat Slack, Discord and Telegram adapters all route request Values through
`http.rs`; publicweb discovery sorts its Value before its byte transport, while
the confined browser's JSON writer handles typed Config and Reply values.
Plugin child output is parsed, and catalog schema Values are not emitted by
that crate.

Continuation 5 focused unit tests ran 9/9 in each lane, exit 0. Clippy for
mesh, chat, plugin, orchestrator, publicweb and sandbox exited 0 on this host;
the Linux-only sandbox module was not compiled. Logs are
`tmp/cutover-10-p10-repair/IMPL-10F/continuation5-focused-{off,on}.log` and
`continuation5-clippy.log`. Shared-tree verification is not a settled-tree
integration run.

Linux-only candidate payload classification (runtime behavior remains outside
this run):

| Candidate | Payload and sink |
|---|---|
| `helper.rs:468` | Typed HelperReply of booleans, integers and bytes, sent on a Unix socket; order-independent. |
| `custody.rs:839` | Typed Record and RecordSlot, journaled and re-parsed. |
| `custody/engine.rs:124` | Typed Marker of strings and integers, journaled and re-parsed. |
| `custody/engine.rs:282` | Test-only v1 CreateRequest with dynamic body, written and re-parsed. |
| `custody/engine.rs:325` | Production v2 CreateRequest with null body and typed engine profile, create spec and workload, written and re-parsed. |
| `custody/podman_init.rs:136` | Typed ColdCleanup identity and string tuples, journaled and re-parsed. |
| `custody/podman_init.rs:208` | Typed Witness and cleanup paths, journaled and re-parsed. |
| `custody/stage_records.rs:116` | Typed StageRecord with ObjectEvidence and scalars, journaled and re-parsed. |

The current in-scope implementation is ready for independent review. Serial
reconciliation retains ownership of the worker protocol, Linux-only execution
is excluded, and final combined-tree verification remains downstream.
