# CUTOVER-10D: ACP, SDK and Agent Request JSON Stability

**Status**: Ready
**Plan ID**: IMPL-10D
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.2.1
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

ACP frames rely on `serde_json::Map` being sorted. With `preserve_order` on, the
test `encoded_keys_are_sorted_at_every_depth` fails. AI provider request bodies
built with `json!` have the same exposure.

**Non-goals**: no protocol, header or provider-routing change.

## Tasks

### TASK-1: ACP frame

`crates/sdk/noko-acp/src/wire.rs:230` `encode_message`: sort the frame value
before `to_vec`. Correct the doc comment near :228, which says the feature is
off: it must now say the frame is sorted explicitly. The two early returns need
no sort.

### TASK-2: Candidates to classify and fix

- `noko-ai-agents`: `routing/mcp.rs:54`, `utilities/transcription/mod.rs:235,243`,
  `utilities/typesafe/mod.rs:188`, `utilities/synthesis/mod.rs:199,218`,
  `utilities/openrouter_decisions/client.rs:104`, `driver/openai/common.rs:302`,
  `driver/pi_rpc/wire.rs:135`, `routing/provider.rs:125`, `policy/template.rs:51`,
  `cli/typesafe.rs:151`, `cli/openrouter_decisions.rs:121,136`
- `noko-google-auth`: `bootstrap.rs:514` (953 lines), `bootstrap_registration.rs:124`,
  `rs256.rs:118` (signed claims: Integrity if the claims type holds a `Value`),
  `storage/provider.rs:206`
- `noko-oauth`: `token.rs:128` (redacted diagnostic)
- `noko-tool-kit`: `builders.rs:295`

Pitfalls:

- `routing/mcp.rs:54` may be embedded in a CLI argument; sorting must not change
  escaping.
- Array order in `messages`, `contents` and `parts` is meaningful.
  `sort_all_objects` touches only object members; do not sort arrays.
- Keep zeroizing wrappers around token bytes. Do not log bodies.

## Test cases

| Situation | Expected |
|---|---|
| `noko-acp` `encoded_keys_are_sorted_at_every_depth` | Passes in both lanes, unchanged |
| Nested params built with unsorted keys | Frame text is sorted at every depth (existing test covers it) |
| Request-body tests of each edited module | Pass in both lanes, unchanged |
| Signed claims site, if fixed | Fixed-bytes assertion on the claim JSON |

## Verification

Both lanes:

- `-p noko-acp`, whole crate (small; the shared wire encoder changed)
- for each other edited crate, only the tests of the edited modules

Clippy: each edited crate.

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: sort explicitly, never edit
goldens or loosen a check, edit only this plan's `writePaths`, no git writes, no
`cargo fmt`, both lanes must pass, evidence under `target/CUTOVER-FIX/impl/IMPL-10D/`.

## Progress Log

The worker appends: one row per candidate (`file:line | Integrity, Wire or Out |
reason | action`), file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |

## Done criteria

- [x] `encoded_keys_are_sorted_at_every_depth` passes in both lanes
- [x] The `wire.rs` doc comment no longer depends on the feature being off
- [x] Every candidate has a classification row in the progress log
- [x] Every Integrity or Wire candidate is fixed
- [x] Clippy clean

### Session 2026-12-12: partial implementation; scope amendment required

Design alignment: section 5.2.1 and the shared contract require recursive ordering of dynamic wire values while retaining typed field order. Dependency list is empty. Verification runs on a shared moving tree and is not final acceptance.

| Candidate | Class | Reason and action |
|---|---|---|
| noko-acp wire.rs:230 | Wire | ACP frame; sorted recursively and corrected documentation. |
| ai-agents routing/mcp.rs:54 | Wire | MCP argument includes nested objects; sorted without changing escaping. |
| ai-agents utilities/transcription/mod.rs:235,243 | Wire | Provider requests; sorted. |
| ai-agents utilities/typesafe/mod.rs:188 | Wire | Provider request; sorted. |
| ai-agents utilities/synthesis/mod.rs:199,218 | Wire | Provider requests; sorted. |
| ai-agents utilities/openrouter_decisions/client.rs:104 | Wire | Typed requests embed arbitrary values; selective sorting remains open. |
| ai-agents driver/openai/common.rs:302 | Wire | Provider request; sorted. |
| ai-agents driver/pi_rpc/wire.rs:135 | Out | Typed scalar command, declaration order preserved. |
| ai-agents routing/provider.rs:125 | Out | Serialized value is a string. |
| ai-agents policy/template.rs:51 | Wire | CLI argument may contain dynamic JSON; sorted non-string values. |
| ai-agents cli/typesafe.rs:151 | Wire | Typed result includes dynamic legend values; sorted embedded values only. |
| ai-agents cli/openrouter_decisions.rs:121,136 | Wire | Typed results include dynamic legend and usage values; sorted embedded values only. |
| google-auth bootstrap.rs:514 | Out | Stored value is reparsed, not compared as bytes. |
| google-auth bootstrap_registration.rs:124 | Out | Stored callback is reparsed, not compared as bytes. |
| google-auth rs256.rs:118 | Out | Signed claims are fully typed scalar fields; retain declaration order. |
| google-auth storage/provider.rs:206 | Out | Stored value is reparsed, not compared as bytes. |
| oauth token.rs:128 | Out | Redacted diagnostic. |
| tool-kit builders.rs:295 | Wire | Arbitrary CLI argument JSON; sorted non-string values. |
| google-auth bootstrap.rs:821 and bootstrap_registration.rs:132 | Wire | Additional CLI JSON wrappers; sorted. |
| ai-agents openrouter_decisions/validate.rs:227,231 | Out | Size checks only. |

Amendment request: authorize `crates/ai-agents/noko-ai-agents/src/utilities/openrouter_decisions/extractions.rs` to normalize dynamic values in `ExtractionRequest` before `client::post`. The generic sender serves both typed DecisionsRequest and ExtractionRequest; whole-value sorting would change typed declaration order and the shared contract prohibits a new trait. Also normalize DecisionsRequest at the authorized client caller. Add appropriate tests and run both feature lanes and per-crate clippy after the scope amendment. No success or completion is claimed.

Per-edit intentions, exact hunks and before/after hashes: `tmp/cutover-10-p10-repair/IMPL-10D/` (individual intent files). Review, serial reconciliation, final stable verification and commit remain downstream.

Verification completed on the moving shared tree (ACP source SHA-256 `ce0719994033e4271a7643af0e6a012a2641ff8b90f99deb8d3306fc15f8b56f`):

- `CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --profile low-mem --locked --offline -p noko-acp`: exit 0, 56 passed; `tmp/cutover-10-p10-repair/IMPL-10D/acp-off-verification-2.log`.
- `CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --profile low-mem --locked --offline -p noko-acp -p noko-desktop -E 'package(noko-acp)'`: exit 0, 56 passed; `tmp/cutover-10-p10-repair/IMPL-10D/acp-on-verification-1.log`.
- Other changed-module tests in both lanes and per-crate clippy remain unrun. Scope amendment must be resolved before proceeding.

## Serial reconciliation decision (2026-12-12, wave 2)

The amendment request above is resolved and is no longer a blocker. `openrouter_decisions/extractions.rs` and the test
`embedded_instructions_are_sent_with_sorted_keys` are owned by serial
reconciliation.

Resume the remaining work inside `writePaths`. The change named here is owned and
verified by serial reconciliation: do not edit it and do not stop on it.
Remaining: sort the embedded values of `DecisionsRequest` in `client.rs`, then
test the changed non-ACP modules in both lanes and run clippy.
Any further emitter found outside `writePaths` is logged under "Amendment
requests" as the shared contract says; it does not stop the in-scope work.
Evidence: `tmp/cutover-10-p10-repair/serial-wave-001/` and `serial-wave-002/`.

## Session 2026-12-12: DecisionsRequest continuation

`client.rs` now recursively sorts embedded dynamic request values while retaining typed field and array order. The fixed-byte regression passes in both feature lanes (one test each), and `noko-ai-agents` clippy passes. Logs: `tmp/cutover-10-p10-repair/IMPL-10D/decisions-{off,on}-wave2-check.log` and `ai-clippy-wave2-check.log`. ACP passed 56 tests in each lane (`acp-{off,on}-wave2-check.log`). Remaining edited-module checks and per-crate clippy are being verified; completion remains open.

Wave 3 verification: AI focused modules 62 passed in each lane; Google authentication 17 passed in each lane; tool-kit nested argument regression one passed in each lane. The initial tool-kit filter selected no tests and was superseded by the focused regression. Clippy passed for ACP, Google authentication, tool-kit and AI agents. Complete logs are in `tmp/cutover-10-p10-repair/IMPL-10D/`. Source was shared during runs. Listed candidate classification and fixes, ACP two-lane acceptance, and per-crate clippy are complete; formal review and settled-tree reconciliation remain downstream.

## Session 2026-12-12: wrapper inventory and amendment requests

SDK inventory: ACP permission outcomes pass through the sorted wire encoder; Google authentication oauth_client errors and tool-kit envelope error paths are diagnostics; tool-kit dynamic Envelope data is sorted by its Wrike CLI consumer. No additional SDK wire repair identified.

AI wrapper inventory found additional Wire sites outside this plan writePaths: `crates/ai-agents/noko-ai-agents/src/cli/commands.rs:134` emits multi-key subscription and model JSON; `crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs:107` sends control JSON to child stdin; `crates/ai-agents/noko-ai-agents/src/driver/acp_external/opencode.rs:32` sends configuration JSON in a child environment. Serial reconciliation must assign these sites, normalize them while preserving semantics, and test both lanes. `routing/mcp.rs` string escaping and OpenAI history and decisions validation size checks are Out. ACP appserver wrappers use the sorted ACP encoder.

## Serial reconciliation decision (2026-12-12, wave 3)

`cli/commands.rs`, `utilities/usage/mod.rs` and
`driver/acp_external/opencode.rs` are now sorted, tested and owned by serial
reconciliation. No blocker remains: confirm both lanes and clippy, then close
the criteria.

## Session 2026-12-12: redispatch verification

Serial reconciliation owns the three additional emitters and reports them fixed. ACP ran 56 tests in each lane; focused edited-module runs passed 35 tests in each lane; clippy for ACP, Google authentication, tool-kit and AI agents exited 0. Complete logs: `tmp/cutover-10-p10-repair/IMPL-10D/redispatch-{acp-off,acp-on,all-off,all-on,clippy}.log`. Verification ran on the shared tree; final integration review and settled-tree verification remain downstream.
