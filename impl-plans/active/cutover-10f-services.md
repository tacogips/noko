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

## Done criteria

- [ ] Every candidate has a classification row in the progress log with its payload type
- [ ] Every Integrity or Wire candidate is fixed and covered in both lanes
- [ ] No touched file reaches 1,000 lines
- [ ] Clippy clean for each edited crate
