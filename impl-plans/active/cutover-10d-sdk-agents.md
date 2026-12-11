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

- [ ] `encoded_keys_are_sorted_at_every_depth` passes in both lanes
- [ ] The `wire.rs` doc comment no longer depends on the feature being off
- [ ] Every candidate has a classification row in the progress log
- [ ] Every Integrity or Wire candidate is fixed
- [ ] Clippy clean
