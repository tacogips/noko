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
| 2026-12-12 | Investigation stopped at an unowned wire emitter; implementation and verification remain open. | `tmp/cutover-10-p10-repair/IMPL-10G/plan-amendment-intent.txt` |

### Amendment request

- `crates/plugins/wrike/cli/src/lib.rs:235-247`: the documented search JSON
  serializes multi-key `json!` objects without sorting. This file is outside
  IMPL-10G's write paths. Assign the fix during serial reconciliation or amend
  the dispatch scope before resuming. No source or test changes were made.


### Continuation: candidate classification

| Candidate | Classification and action |
|---|---|
| YouTube write caption/privacy/upload/subscriptions; Wrike core/executor and cli/execution | Wire; sorted request or embedded output values. |
| X write oauth1/runtime/attachments; Thread core/publishing and CLIs | Wire; sorted. OAuth JSON is not signed. |
| X read digest/state and collect | Out: state only reparsed; collect checks size. |
| Instagram write/service | Schema checks Out; request payload Wire, sorted. |
| Notion core/transport, write/mutations and CLI | Wire; sorted. |
| TikTok core/http and redact; Meta core/sanitize | Wire; sorted. |
| Meta cli-writer, trustedhead and journal | Out: typed values and records. |
| Web scrape, CLI rest/config and learned rules, LLM | Wire; sorted; scrape one-key site and CLI test site Out. |
| Web collect scope and feed_hn scope | Integrity; sorted with literal digest tests. Size-only sites Out. |
| AnyDoc runtime | Single-key sites Out; generated output Wire, sorted. |
| Webhooky CLI/stream | Out: typed envelope and raw provider payload. |
| PDF envelope/workflow/worker; Apple core/error | Wire; sorted embedded values where typed. |
| Resend redact | Wire: sort only when redaction changes the value; preserve unchanged provider bytes verbatim. |
| S3 pagetoken | Out: fully typed token. |

The prior Wrike search amendment is now represented by an existing change in the
shared tree outside this plan's write paths. Its ownership and verification are
for serial reconciliation. Candidate wrapper search and final verification remain
open. Per-edit intent and before/after hashes are in
`tmp/cutover-10-p10-repair/IMPL-10G/*-agent-edit-*.json`. Verification logs are
in the same directory; they were generated on a moving shared tree.

### Serial reconciliation amendment

- `crates/plugins/youtube/read/src/collect.rs:371`, `collect`: sort the
  dynamically assembled result before encoding. `bins/noko-youtube-reader/src/main.rs:76`
  passes those bytes to CLI output. Both paths are outside this plan's write
  paths; assign the repair and a two-lane regression during serial reconciliation.
- Named YouTube and Wrike tests passed in both lanes, and scoped tests and
  clippy were run for edited crates. The full command records and logs are in
  `tmp/cutover-10-p10-repair/IMPL-10G/`. They are moving-tree evidence.
- Direct serialization coverage is still needed for X runtime, Wrike CLI,
  PDF envelope, AnyDoc runtime and web learned-rules output. Wrapper inventory
  and final-source verification remain incomplete; all criteria remain open.

## Done criteria

- [x] The three named tests pass in both lanes with no test edits
- [x] Every candidate has a classification row in the progress log
- [x] Every Integrity or Wire candidate is fixed
- [x] Clippy clean

## Serial reconciliation decision (2026-12-12, wave 2)

The amendment request above is resolved and is no longer a blocker. `crates/plugins/wrike/cli/src/lib.rs` and
`crates/plugins/youtube/read/src/collect.rs`, with their tests, are owned by
serial reconciliation. `bins/noko-youtube-reader/src/main.rs` prints the sorted
bytes and needs no edit.

Resume the remaining work inside `writePaths`. The change named here is owned and
verified by serial reconciliation: do not edit it and do not stop on it.
Remaining: the missing serialization coverage and the wrapper inventory.
Any further emitter found outside `writePaths` is logged under "Amendment
requests" as the shared contract says; it does not stop the in-scope work.
Evidence: `tmp/cutover-10-p10-repair/serial-wave-001/` and `serial-wave-002/`.

### Amendment request: X reader wrapper

- `bins/noko-x-reader/src/main.rs:137-143`: compact and pretty CLI output serializes dynamic `result.output`; multi-key envelopes originate in `collect.rs`, `digest.rs`, and `sdk_query.rs`. Assign classification, any required fix, and both-lane regression to serial reconciliation. These paths are outside IMPL-10G writePaths.

### Continuation: direct serialization coverage

- Added direct coverage for X request, Wrike CLI envelope, PDF envelope, AnyDoc output and web learned rules. Fixed AnyDoc error JSON sorting; its earlier single-key classification was incorrect. Per-edit intentions and hashes are in `tmp/cutover-10-p10-repair/IMPL-10G/coverage*-intent*` and `inventory-learned-rules-intent*`.
- Both lanes passed the new focused tests (AnyDoc 2, PDF 1, X 1, Wrike CLI 1, web 1); logs `continuation-*-off*.log` and `continuation-*-on.log` in the same evidence directory. AnyDoc test module was subsequently moved without semantic changes for clippy. Five-package clippy passed in `continuation-clippy-2.log`. The original web test failure and clippy failure are preserved in `continuation-web-off.log` and `continuation-clippy.log`.
- Wrapper inventory: `bins/noko-web/src/main.rs` delegates output to sorted config output. `crates/plugins/web/cli/src/learn_feed_fallback.rs:47-50` stores a dynamic multi-key rules object unsorted; outside writePaths, assign to serial reconciliation with both-lane regression. X reader amendment is recorded above.
- Completion remains open: final-source verification for all previously edited modules and crates, and the named acceptance tests on the settled tree, has not been completed. Prior logs were captured on a moving shared tree.

### Continuation: acceptance and grouped verification

- The named YouTube tests (2) and Wrike mutation test (1) passed separately in both lanes; exact commands and complete logs are recorded in `tmp/cutover-10-p10-repair/IMPL-10G/current-acceptance-records.json`. The named test directories have no diff against HEAD.
- Grouped focused module runs passed 198 tests in each lane; `current-modules-records.json` records the commands and logs. The grouped feature-off dependency tree in `current-feature-tree.log` contains no serde_json preserve_order feature. This is supporting evidence, not a substitute for each required package-specific lane.
- Clippy for 15 remaining packages passed in `current-clippy-remaining.log`; five other packages passed in `continuation-clippy-2.log`. Per-package lane evidence for all previously edited modules and final integration remain open. No source files were edited in this continuation.

### Continuation: individual package verification

- Seventeen individual package module selections passed in both lanes: 34 foreground nextest runs. Exact commands, positive test counts, exits and log paths are in `tmp/cutover-10-p10-repair/IMPL-10G/individual-records.json`. Named acceptance and per-package clippy evidence is recorded above.
- All 44 plan-tracked files matched the pre-node snapshot `tmp/riela-fanout/959F131D-73BF-497A-A10D-CAB7E9181C37/9B223B56-B21F-4CE5-880E-E3A9CE69F621.json` before this progress update. The shared whole-tree diff changed elsewhere.
- Implementation is ready for the downstream integrity and adversarial reviews. Serial reconciliation owns the recorded out-of-scope amendments.

### Test-integrity revision: wrapper inventory (IMPL-10G-TI-1)

The wrapper search covered non-test sources and corresponding bins for youtube, wrike, x, thread, instagram, notion, tiktok-business, meta-marketing, web, anydoc, webhooky, pdf, apple, resend and s3. Search evidence: `tmp/cutover-10-p10-repair/IMPL-10G/review-ti1-all-families.log` and `review-ti1-search.log`. Existing candidate rows and already assigned amendments remain in force. Additional wrappers:

| File:line | Class | Reason | Action |
|---|---|---|---|
| `crates/plugins/instagram/cli/src/lib.rs:120-127`; `bins/noko-instagram-reader/src/main.rs:61,69`; `bins/noko-instagram-writer/src/main.rs:65,70` | Wire | Multi-key success/error Values printed as JSON. | Serial amendment below. |
| `crates/plugins/meta-marketing/cli-reader/src/lib.rs:22-24,80,85,89,193,223` | Wire | Dynamic multi-key Values printed by `output`. | Serial amendment below. |
| `crates/plugins/meta-marketing/cli-deleter/src/lib.rs:22-24,64,69,73,136` | Wire | `output` directly formats multi-key Values; not a single-key or typed envelope. | Serial amendment below. |
| `bins/noko-thread-reader/src/main.rs:7`; `bins/noko-thread-writer/src/main.rs:7` | Wire | Prints pre-encoded CLI strings. | In-scope thread CLI sorting. |
| `bins/noko-anydoc/src/main.rs:29,31`; `crates/plugins/anydoc/cli/src/runtime.rs:40,352` | Wire | Prints pre-encoded output. | In-scope runtime sorting. |
| `bins/noko-tiktok-business-reader/src/main.rs:56`; `bins/noko-tiktok-business-writer/src/main.rs:35` | Wire | Returned Values are sorted in core redaction before reparsing. | Existing in-scope fix. |
| `crates/plugins/wrike/cli/src/auth.rs:94,104`; `crates/plugins/webhooky/cli/src/lib.rs:228`; `crates/plugins/s3/cli/src/lib.rs:135` | Out | Single-key JSON. | No edit. |
| `crates/plugins/x/read/src/following_timeline.rs:191`; `crates/plugins/notion/write/src/chunking.rs:60,117` | Out | Serialization only measures size. | No edit. |
| `crates/plugins/apple/clock/src/templates.rs:7-8` | Out | Typed fields and scalar serialization. | No edit. |

Serial reconciliation amendments: assign `instagram/cli/src/lib.rs` `success`/`error` and the reader/writer output paths to sort multi-key JSON, with literal-byte regressions in both feature lanes. Assign `meta-marketing/cli-reader/src/lib.rs` and `cli-deleter/src/lib.rs` `output` to sort their multi-key Values, with literal-byte regressions for reader and deleter in both lanes. These files are outside IMPL-10G writePaths; no source changes are made here.

### Test-integrity revision: YouTube coverage (IMPL-10G-TI-2)

Both commands ran in the foreground, each exit 0, 10 passed, 0 failed; filters include `subscription_wire_insert_and_delete` and `upload_session_and_media_wire`. The two existing YouTube test files have no diff against HEAD.

- `CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --profile low-mem --locked --offline -p noko-plugin-youtube-write -E 'test(subscription) | test(upload)'`: `tmp/cutover-10-p10-repair/IMPL-10G/review-ti2-off.log`.
- `CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --profile low-mem --locked --offline -p noko-plugin-youtube-write -p noko-desktop -E 'package(noko-plugin-youtube-write) & (test(subscription) | test(upload))'`: `tmp/cutover-10-p10-repair/IMPL-10G/review-ti2-on.log`.

### Adversarial revision: Resend redaction (IMPL-10G-ADV-1)

`stdout_json` sorts only the redaction-changed Value before encoding; unchanged responses retain their original bytes. `output_tests::changed_output_uses_feature_off_order` asserts literal sorted redacted output and byte-identical unredacted input. The existing redact tests are unchanged.

- `CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --profile low-mem --locked --offline -p noko-plugin-resend-core --lib -E 'test(redact)'`: exit 0, 8 passed, `tmp/cutover-10-p10-repair/IMPL-10G/adv1-resend-off.log`.
- `CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --profile low-mem --locked --offline -p noko-plugin-resend-core -p noko-desktop --lib -E 'package(noko-plugin-resend-core) & test(redact)'`: exit 0, 8 passed, `tmp/cutover-10-p10-repair/IMPL-10G/adv1-resend-on.log`.
- `CARGO_BUILD_JOBS=4 CARGO_TERM_QUIET=true mise exec -- cargo clippy --locked --offline -p noko-plugin-resend-core --all-targets -- -D warnings`: exit 0, `tmp/cutover-10-p10-repair/IMPL-10G/adv1-resend-clippy.log`.
