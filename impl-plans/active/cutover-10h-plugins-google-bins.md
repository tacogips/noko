# CUTOVER-10H: Google Workspace Plugins and Plugin Binaries

**Status**: Ready
**Plan ID**: IMPL-10H
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.2.1
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

Google plugin request bodies are often caller-supplied `Value`s. Feature-off they
reach the provider sorted; feature-on they keep caller order. The same applies to
JSON printed by the plugin binaries. No test fails today; the design requires
classification and a fix for the order-sensitive sites.

**Non-goals**: no scope, tier, endpoint or auth-flow change. YouTube is IMPL-10G.

## Tasks

### TASK-1: Plugins (`crates/plugins`)

- `google-analytics`: `write/src/lib.rs:170`, `read/src/reports.rs:159`, `cli/src/lib.rs:205`
- `google-documents`: `read/src/lib.rs:236`, `write/src/operations.rs:291`,
  `cli/src/lib.rs:281`, `cli/src/auth_flow.rs:240`
- `google-calendar`: `read/src/lib.rs:190,216`, `write/src/lib.rs:224,248,267`,
  `cli/src/auth.rs:220`
- `google-marketing`: `read/src/requests.rs:328`, `core/src/ads.rs:87`,
  `cli/src/lib.rs:155`, `cli/src/auth.rs:231`
- `google-service`: `read/src/lib.rs:210`, `write/src/lib.rs:204,214`,
  `admin/src/http.rs:87,127`, `admin/src/lib.rs:60` (`http.rs:87` is named
  `canonical`: Integrity unless shown otherwise), `core/src/credentials.rs:359`,
  `cli/src/lib.rs:141,252`, `cli/src/operation_poll.rs:149`,
  `cli/src/formal_hooks.rs:8`
- `gmail`: `core/src/context.rs:266`, `core/src/upload.rs:19`, `cli/src/lib.rs:313`,
  `ingest/src/lib.rs:177`, `core/src/token_store.rs:120`
- `google-document-ocr`: `core/src/diagnostic.rs:90`, `cli/src/lib.rs:156`

### TASK-2: Binaries (`bins`)

- `noko-google-document-ocr/src/common.rs:260,278,389,612,952` (964 lines: keep
  under 1,000)
- `noko-google-service-auth/src/auth.rs:108,231`
- `noko-google-service-admin/src/main.rs:88`
- `noko-x-writer/src/main.rs:223,282`

Pitfalls:

- Token files (`auth_flow.rs:240`, the three `auth.rs` sites, `common.rs:952`) are
  re-parsed only, so normally Out. Check that nothing compares their bytes. If a
  fix is needed, keep the `Zeroizing` wrapper and create no unzeroized copy of a
  token.
- `scrub_json_response` returns its input text unless it redacted something, so
  sort before calling it.
- Sort the body, not the provider's response.

## Test cases

| Situation | Expected |
|---|---|
| Caller-supplied body with keys in unsorted order, one per fixed crate that has a request-recording test | Recorded body is sorted at every depth |
| Existing wire tests of edited modules | Pass in both lanes, unchanged |
| `google-service` admin `http.rs:87`, if Integrity | Fixed-digest assertion |

## Verification

Both lanes, only the tests of edited modules. Clippy: each edited package (names
such as `noko-plugin-gservice-cli`, `noko-plugin-gcal-write`,
`noko-google-document-ocr`; read them from each `Cargo.toml`).

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: sort explicitly, never edit
goldens or loosen a check, edit only this plan's `writePaths`, no git writes, no
`cargo fmt`, both lanes must pass, evidence under `target/CUTOVER-FIX/impl/IMPL-10H/`.

## Progress Log

The worker appends: one row per candidate (`file:line | Integrity, Wire or Out |
reason | action`), file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |

## Done criteria

- [ ] Every candidate has a classification row in the progress log
- [ ] Every Integrity or Wire candidate is fixed
- [ ] No touched file reaches 1,000 lines
- [ ] Clippy clean
