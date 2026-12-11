# CUTOVER-10G: Non-Google-Workspace Plugin Request JSON

**Status**: Ready
**Plan ID**: IMPL-10G
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.2.1
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

Plugin request bodies built with `json!` or from user arguments change order when
`preserve_order` is on. YouTube and Wrike tests fail today for this reason.

**Non-goals**: no endpoint, header, form-field or scope change. Google Workspace
plugins are IMPL-10H; YouTube is here.

## Tasks

### TASK-1: Established defects

| Site | Change |
|---|---|
| `crates/plugins/youtube/write/src/caption.rs:43`, `privacy.rs:19`, `upload.rs:34`, `subscriptions.rs:39` | Sort each request body. One private crate helper (for example in `lib.rs`) is allowed |
| `crates/plugins/wrike/core/src/executor.rs:448,496,579` (914 lines) | Sort the JSON placed in form fields (`project=` and other object values) |

### TASK-2: Candidates to classify and fix

- `x`: `write/src/oauth1.rs:202` (body may be part of a signature: sort before
  signing), `write/src/runtime.rs:648` (898 lines), `write/src/attachments.rs:153`,
  `read/src/digest/state.rs:318,336`, `read/src/collect.rs:444`
- `thread`: `core/src/publishing.rs:94,128,138`, `cli-reader/src/lib.rs:100`,
  `cli/src/lib.rs:147`
- `instagram`: `write/src/service.rs:241,278,320,330,367,373`
- `notion`: `core/src/transport.rs:49` (shared request body: preferred fix point),
  `write/src/mutations.rs:67`, `cli/src/lib.rs:381`
- `tiktok-business`: `core/src/http.rs:155,331`, `core/src/redact.rs:39`
- `meta-marketing`: `cli-writer/src/lib.rs:104`, `core/src/sanitize.rs:9`,
  `trustedhead/src/lib.rs:92`, `trustedhead/src/server.rs:212`,
  `journal/src/brokered.rs:117,268`, `journal/src/durable.rs:116,159,197,362,464`
  (journals are Integrity: check each record for embedded `Value`)
- `web`: `scrape/src/lib.rs:76,117`, `cli/src/lib.rs:529` (915 lines),
  `cli/src/rest_cli.rs:168`, `cli/src/config_output.rs:24,77`, `llm/src/lib.rs:191,209`,
  `collect/src/lib.rs:129,136,310,658`, `collect/src/feed_hn.rs:74,79,167`
- `anydoc`: `cli/src/runtime.rs:267,324`
- `wrike` CLI: `cli/src/execution.rs:57,59`
- `webhooky`: `cli/src/lib.rs:135`, `stream/src/lib.rs:358`
- `pdf`: `cli/src/envelope.rs:36,38`, `cli/src/workflow.rs:115`, `cli/src/worker.rs:297`
- `apple`: `core/src/error.rs:99,101,119,121`
- `resend`: `core/src/redact.rs:159`
- `s3`: `pagetoken/src/lib.rs:60`
- `google-marketing` is IMPL-10H

Pitfalls:

- `noko_redact`'s `scrub_json_response` returns its **input** text unless it had
  to redact, so it does not make output order stable. Sort before calling it. Do
  not edit `noko-redact`.
- Provider **response** bodies passed through verbatim are not Noko's encoding;
  leave them.
- Sort after the final insertion, immediately before serializing.
- Form-field order and array order are meaningful and are not sorted.

## Test cases

| Situation | Expected |
|---|---|
| `noko-plugin-youtube-write` `wire_tests::privacy_and_caption_wire` | Passes in both lanes, unchanged |
| `noko-plugin-youtube-write` `cli_dispatch_tests::dispatches_delete_privacy_and_caption` | Passes in both lanes, unchanged |
| `noko-plugin-wrike-write` `mutations` `test_updateproject_with_details` | Passes in both lanes, unchanged |
| X `oauth1` body site, if signed | Fixed-bytes assertion |
| Other fixed sites | Existing wire tests of the edited module pass in both lanes |

## Verification

Both lanes: the named tests, then only the tests of edited modules. Clippy: each
edited crate (package names are `noko-plugin-<name>-<part>`).

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: sort explicitly, never edit
goldens or loosen a check, edit only this plan's `writePaths`, no git writes, no
`cargo fmt`, both lanes must pass, evidence under `target/CUTOVER-FIX/impl/IMPL-10G/`.

## Progress Log

The worker appends: one row per candidate (`file:line | Integrity, Wire or Out |
reason | action`), file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |

## Done criteria

- [ ] The three named tests pass in both lanes with no test edits
- [ ] Every candidate has a classification row in the progress log
- [ ] Every Integrity or Wire candidate is fixed
- [ ] Clippy clean
