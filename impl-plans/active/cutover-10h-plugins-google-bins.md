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
| 2026-12-12 | Partial implementation: admin fingerprint and analytics report request recursively sorted; remaining candidates and tests are pending. | `tmp/cutover-10-p10-repair/IMPL-10H/` |

Partial classifications (remaining candidate rows and wrapper inventory are pending):

| Candidate | Classification | Reason and action |
|---|---|---|
| `google-service/admin/src/http.rs:87` | Integrity | Fingerprint hashes parsed JSON; recursively sorted and fixed-digest regression added. |
| `google-analytics/read/src/reports.rs:159` | Wire | Caller request is sent to provider; recursively sorted and nested byte regression added. |
| `noko-x-writer/src/main.rs:431` | Wire | CLI result emits a Value; sorting remains pending. |

Pre/post hashes and edit intentions are in `admin-http-intent-1.txt` and `reports-intent-1.txt` in the evidence directory. Admin fingerprint test passed in both lanes and package clippy passed on a moving shared tree; reports verification and all remaining candidate work are pending. Formal review, reconciliation and commit belong to downstream steps.


### 2026-12-12 candidate inventory

This inventory updates the partial status above: the x-writer CLI result is now
sorted. Paths below are relative to `crates/plugins/` unless prefixed `bins/`;
line numbers identify the original plan candidates.

| Candidate | Classification | Reason and action |
|---|---|---|
| `google-analytics/write/src/lib.rs:170` | Wire | Caller request body; sorted recursively, exact-byte regression added. |
| `google-analytics/read/src/reports.rs:159` | Wire | Caller report body; sorted recursively, exact-byte regression added. |
| `google-analytics/cli/src/lib.rs:205` | Wire | Typed envelope contains dynamic data; sort data only. |
| `google-documents/read/src/lib.rs:236` | Wire | Caller request body; sorted recursively, exact-byte regression added. |
| `google-documents/write/src/operations.rs:291` | Wire | Caller request body; sorted recursively, exact-byte regression added. |
| `google-documents/cli/src/lib.rs:281` | Wire | Dry-run JSON output; sorted before output. |
| `google-documents/cli/src/auth_flow.rs:240` | Out | Token file is re-parsed; zeroizing storage unchanged. |
| `google-calendar/read/src/lib.rs:190` | Wire | Free-busy request; sorted recursively, exact-byte regression added. |
| `google-calendar/read/src/lib.rs:216` | Wire | Raw request body; sorted recursively. |
| `google-calendar/write/src/lib.rs:224` | Wire | Raw request body; sorted recursively. |
| `google-calendar/write/src/lib.rs:248` | Wire | Event creation body; sorted after request ID insertion. |
| `google-calendar/write/src/lib.rs:267` | Wire | Event update body; sorted recursively, exact-byte regression added. |
| `google-calendar/cli/src/auth.rs:220` | Out | Token file re-parsed, not compared as bytes. |
| `google-marketing/read/src/requests.rs:328` | Wire | Caller request body; sorted recursively, exact-byte regression added. |
| `google-marketing/core/src/ads.rs:87` | Wire | Ads request body; sorted recursively, exact-byte regression added. |
| `google-marketing/cli/src/lib.rs:155` | Out | Catalog is a fully typed list; preserve declaration order. |
| `google-marketing/cli/src/auth.rs:231` | Out | Token file re-parsed, not compared as bytes. |
| `google-service/read/src/lib.rs:210` | Out | Only constructed body contains one key and a string array. |
| `google-service/write/src/lib.rs:204` | Out | Quota override object contains one scalar key. |
| `google-service/write/src/lib.rs:214` | Wire | Other variants accept dynamic request bodies; sorted recursively, exact-byte regression added. |
| `google-service/admin/src/http.rs:87` | Integrity | Fingerprint hashes JSON; sorted recursively, fixed-digest regression added. |
| `google-service/admin/src/http.rs:127` | Out | Billing request body contains one scalar key. |
| `google-service/admin/src/lib.rs:60` | Out | Signed payload is fully typed and keeps declaration order. |
| `google-service/core/src/credentials.rs:359` | Out | Refreshed credential document is re-parsed as token storage. |
| `google-service/cli/src/lib.rs:141` | Wire | Authentication error JSON contains dynamic detail; sorted. |
| `google-service/cli/src/lib.rs:252` | Wire | CLI response JSON emitted through scrubber; sorted before scrubbing. |
| `google-service/cli/src/operation_poll.rs:149` | Wire | Fixed two-key output is already emitted in feature-off sorted order; no change needed. |
| `google-service/cli/src/formal_hooks.rs:8` | Out | Intermediate text is re-parsed into a value and not emitted as bytes. |
| `gmail/core/src/context.rs:266` | Wire | Dynamic mutation body; sorted recursively. |
| `gmail/core/src/upload.rs:19` | Wire | Dynamic upload metadata; sorted recursively. |
| `gmail/cli/src/lib.rs:313` | Wire | Typed envelope contains dynamic data; sort data only. |
| `gmail/ingest/src/lib.rs:177` | Out | Intermediate body is re-parsed before dispatch; sorted and exact-byte regression added. |
| `gmail/core/src/token_store.rs:120` | Out | Typed local journal re-parsed; no dynamic map. |
| `google-document-ocr/core/src/diagnostic.rs:90` | Out | Diagnostic-only rendering. |
| `google-document-ocr/cli/src/lib.rs:156` | Wire | Methods array contains JSON objects; sort each. |
| `bins/noko-google-document-ocr/src/common.rs:260` | Wire | Paginated CLI aggregate is serialized; sort each page. |
| `bins/noko-google-document-ocr/src/common.rs:278` | Wire | Paginated request body gains page token; sort before serialization. |
| `bins/noko-google-document-ocr/src/common.rs:389` | Out | Redaction diagnostic text is not output as the JSON itself. |
| `bins/noko-google-document-ocr/src/common.rs:612` | Wire | CLI error JSON is emitted; sorted recursively. |
| `bins/noko-google-document-ocr/src/common.rs:952` | Out | Token file re-parsed; zeroizing storage unchanged. |
| `bins/noko-google-service-auth/src/auth.rs:108` | Wire | Status JSON output; sorted. |
| `bins/noko-google-service-auth/src/auth.rs:231` | Out | Token file re-parsed, not compared as bytes. |
| `bins/noko-google-service-admin/src/main.rs:88` | Out | Billing plan is a fully typed struct with declaration-order serialization. |
| `bins/noko-x-writer/src/main.rs:223` | Wire | OAuth1 post request body; sorted recursively. |
| `bins/noko-x-writer/src/main.rs:282` | Wire | OAuth1 message request body; sorted recursively. |
| `bins/noko-x-writer/src/main.rs:431` | Wire | CLI output value; sorted before scrubbing and output. |

The edit intentions, contextual hunks, and pre/post hashes are in
`tmp/cutover-10-p10-repair/IMPL-10H/` (`*-intent-*.txt` and
`x-writer-output-intent.txt`). The fingerprint and analytics reader targeted
regressions passed both lanes and their package clippy checks passed on the
moving shared tree; see `gservice-admin-fingerprint-{off-2,on}.log`,
`gservice-admin-clippy.log`, `ganalytics-read-{off,on}.log`, and
`ganalytics-read-clippy.log` in that directory (all exit 0). Analytics writer
off-lane focused regression also passed (`noko-plugin-ganalytics-write-off.log`,
exit 0). Other required tests and clippy remain pending; final stable-tree
verification has not been established. OCR common has pre-existing formatting
differences outside the edited hunks for serial reconciliation.


### Amendment request: OCR pagination regression

The required nested-unsorted recorded request regression for the OCR binary
remains open. `bins/noko-google-document-ocr/src/common.rs` currently has 977
lines, leaving 22 before the hard 1,000-line limit; the existing request-recording
test module, `bins/noko-google-document-ocr/src/workflow_tests.rs`, is outside
this plan's write paths. Pagination and page-token serialization occur inside
`dispatch`, which resolves credentials from the process environment and uses a
feature-gated loopback endpoint. The existing `send_request` mock test bypasses
that serialization and is not evidence of the required behavior. Authorize the
existing test module or a new test module and any necessary injection seam, then
record a two-page nested-unsorted request-body regression and pass it in both
feature-off and `-p noko-desktop` lanes. No test path has been edited outside
scope. The shared tree has concurrent formatting drift; preserve other workers'
hunks and reconcile formatting serially. Every passing check recorded above is
moving-tree evidence, not final stable-tree verification.

## Done criteria

- [x] Every candidate has a classification row in the progress log
- [x] Every Integrity or Wire candidate is fixed
- [x] No touched file reaches 1,000 lines
- [x] Clippy clean

## Serial reconciliation decision (2026-12-12, wave 2)

The amendment request above is resolved and is no longer a blocker. `bins/noko-google-document-ocr/src/workflow_tests.rs` is owned by serial
reconciliation. `next_page_request_body_is_sent_with_sorted_keys` records the
bytes of the next-page request. `dispatch` builds every later page through
`next_page_body`, and the first body is the caller's own text, so this test is
the pagination regression; a full two-page `dispatch` run is not required.

Resume the remaining work inside `writePaths`. The change named here is owned and
verified by serial reconciliation: do not edit it and do not stop on it.
Remaining: the open candidate rows, edited-module tests in both lanes, clippy.
Any further emitter found outside `writePaths` is logged under "Amendment
requests" as the shared contract says; it does not stop the in-scope work.
Evidence: `tmp/cutover-10-p10-repair/serial-wave-001/` and `serial-wave-002/`.

### Redispatch progress (2026-12-12)

The serial OCR ownership decision above was confirmed. The recorded next-page request regression passed in each lane in this redispatch: `redispatch-ocr-off.log` and `redispatch-ocr-on.log` under `tmp/cutover-10-p10-repair/IMPL-10H/`, each exit 0, one test passed. Other edited-module tests and per-package clippy require source-matched verification; earlier logs were produced on a moving tree. Candidate and wrapper inspection found no additional confirmed in-scope defect.

### Continuation 2 verification (2026-12-12)

All 64 focused test and clippy commands in `tmp/cutover-10-p10-repair/IMPL-10H/continuation2-results.json` exited 0; 44 tests ran. The 12 nested-order regressions also passed in each feature lane (`continuation2-sorted-off.log` and `continuation2-sorted-on.log`). The assigned files matched the pre-node snapshot after these runs. The analytics CLI test selected by the prior manifest denies authorization before dispatch and does not exercise its changed result serialization; this coverage remains open. Other CLI selections require the same path-level coverage assessment.

### Continuation 3: CLI serialization coverage

Added focused output-order regressions for analytics CLI, Google Documents dry-run, and Google Service response processing. Each passed once in each lane and each package passed clippy; commands, counts and logs are in `tmp/cutover-10-p10-repair/IMPL-10H/check-agent-results-20261212.json` and `check-agent-gdocs-results-20261212.json`. The earlier analytics denial test also includes an authorized dispatch; it lacked an ordering assertion. The remaining Gmail and OCR selected tests reach their changed output paths. Before the plan update, the only assigned-file drift from the pre-node snapshot was the three intended test additions. Formal review remains downstream.

Final-source rerun: all 64 recorded focused commands exited 0 with 44 tests passed; see `tmp/cutover-10-p10-repair/IMPL-10H/continuation3-results.json`. The three new CLI regressions and package clippy checks are recorded separately above.

### Redispatch 2 verification

The admin fingerprint regression passed in both feature lanes (one test per lane, exit 0; `redispatch2-admin-off.log` and `redispatch2-admin-on.log` under `tmp/cutover-10-p10-repair/IMPL-10H/`). Other earlier checks lack a recorded exact current-tree identity and require source-matched verification. The pre-node snapshot matched all assigned files at the start of this continuation.

### Continuation 4 verification and wrapper observations

The 73 focused commands in `tmp/cutover-10-p10-repair/IMPL-10H/continuation4-results.json` exited 0; all selected behavioral tests ran and passed. Assigned Rust source hashes matched before and after those runs (`continuation4-source-hashes.json`). Additional Gmail resumable upload and serial-owned OCR pagination tests passed in both lanes (`continuation4-extra-results.json`). These runs were on a shared tree.

Wrapper observations: analytics and Gmail CLI envelopes are Wire; their dynamic data fields are sorted while typed field order is preserved. Google Service CLI auth details and scrubbed response, OCR CLI methods, OCR pagination values, and X writer output are Wire and sorted. OCR diagnostic containment text is Out. Gmail upload metadata is Wire and sorted. A complete individual wrapper-emitter classification inventory remains open; the observations above are not a complete inventory.

### Continuation 5: wrapper inspection and amendment

Analytics, Documents, Calendar, and Marketing request wrappers feed their sorted request emitters; Analytics CLI sorts dynamic envelope data while retaining typed field order. Documents and Marketing provider-response passthrough is Out. Marketing admin, write, and remove callers feed the sorted Ads client. Token storage is Out because it is re-parsed.

Google Service request wrappers are Wire and either sorted or fixed single-key; its fingerprint is Integrity and sorted, and its signed typed payload retains declaration order. Its operation-poll fixed scalar objects already use feature-off order. Gmail send, draft, and mailbox requests feed sorted core mutation or upload emitters; Gmail CLI sorts dynamic envelope data. The token journal and intermediate ingest JSON are re-parsed. OCR method and pagination wrappers sort dynamic values; diagnostic containment and re-parsed errors are Out, while verbatim provider output remains verbatim. Service-auth status and X writer outputs sort dynamic values; the service-admin billing plan remains typed.

**Amendment request:** `bins/noko-gmail-reader/src/reader_command.rs:11` serializes the `Value` from `crates/plugins/gmail/core/src/message.rs:109` without sorting before scrubbing. Its multi-key output changes under `preserve_order`. Serial reconciliation must assign this out-of-scope path, recursively sort the value before serialization, and add a literal-byte regression in both lanes. This path was not edited. The wrapper search remains incomplete and this request blocks completion of the assigned contract.

Additional serial amendment candidates: `bins/noko-google-docs-reader/src/read_handler.rs:257` constructs paginated JSON before scrubbing; `bins/noko-google-marketing-writer/src/main.rs:46,63`, `bins/noko-google-marketing-admin/src/main.rs:45`, and `bins/noko-google-marketing-deleter/src/main.rs:52` serialize dynamic Values. Classify each payload under the provider-response exception, sort constructed order-sensitive output where applicable, and verify literal bytes in both lanes. Calendar reader/writer binary Value displays also need classification against that exception. A possible escaped-secret redaction ordering difference in `bins/noko-google-service-admin/src/main.rs` is unconfirmed and needs reproduction before a repair decision. No out-of-scope file was edited.

## Serial reconciliation decision (2026-12-12, wave 4)

Serial reconciliation fixed and owns the out-of-scope binaries:
`bins/noko-gmail-reader/src/reader_command.rs` (sorted, with a byte-order test),
`bins/noko-google-docs-reader/src/read_handler.rs` (paged output),
`bins/noko-google-marketing-{writer,admin,deleter}/src/main.rs`, and
`bins/noko-google-calendar-{reader,writer}/src/main.rs`. Those are not blockers.
Remaining in `writePaths`: reproduce or close the suspected escaped-secret
redaction ordering in `bins/noko-google-service-admin/src/main.rs`, then close
the criteria.

### Continuation 6: typed billing redaction

The out-of-scope Gmail, Docs, Marketing and Calendar emitters are owned and fixed by the wave 4 serial decision. Inspection confirms the constructed outputs now sort before serialization; Docs provider passthrough remains Out. The admin billing plan is directly serialized as a typed struct, so its declaration order must remain intact. The redactor recognizes the serializer's normal escaped spelling; the new `billing_plan_scrubs_escaped_credential_without_reordering_fields` regression exercises a newline-containing synthetic credential and asserts the exact redacted typed output. It passed in each lane (one test each), and `noko-google-service-admin` clippy passed. Logs: `tmp/cutover-10-p10-repair/IMPL-10H/escaped-check-{off,on,clippy}-20261212.log`. No production change was needed.

The 73 continuation 4 commands passed 50 tests with zero failures; all recorded assigned source hashes still match except the admin binary, whose sole subsequent change is the new test. The shared-tree runs remain subject to final serial integration verification. Formal review and integration remain downstream.

### Continuation 7: wrapper-emitter inventory

The production wrapper searches below cover the assigned plugin families and binaries, including wrapper modules that feed the listed encoders. Test fixtures in the search output are not production emitters. Classifications follow the shared contract and its provider-response passthrough exception.

| Area and wrapper | Classification and reason |
|---|---|
| Analytics `read/src/lists.rs:263` and CLI envelope | Wire: dynamic results feed `cli/src/lib.rs:202-208`, which sorts embedded data; empty GET bodies and typed envelope fields require no map sort. |
| Documents `write/src/lib.rs:150` and dry run | Wire: upload metadata feeds the sorted `operations.rs` request encoder; dry-run Value is sorted in `cli/src/lib.rs`. Auth token storage is reparsed, Out. |
| Calendar read/write and CLI | Wire: free-busy and mutation wrappers use the sorted read/write encoders. Token files are reparsed, Out. |
| Marketing admin, write and remove | Wire: `admin/src/manager.rs`, `admin/src/client.rs`, `write/src/campaign.rs` and `remove/src/mutation.rs` feed the recursively sorted Ads transport; constructed AdMob and plan output flows to serial-owned sorted binary emitters. Typed catalog and reparsed token files are Out. |
| Service read/write and admin | Wire: read and fixed billing request objects have at most one key; dynamic write bodies are sorted. Billing fingerprint is Integrity and sorted; signed `Payload` and billing plan are typed. |
| Service CLI and auth binary | Wire: auth details and parsed responses are sorted; operation-poll error objects have `error_class` before `operation_name`, matching feature-off order. Provider passthrough and reparsed token storage are Out. The typed billing escaped-credential regression is recorded in continuation 6. |
| Gmail send/draft, CLI and ingest | Wire: send and draft route through sorted context/upload encoders; CLI sorts embedded envelope data. Ingest intermediate and typed token journal are reparsed, Out. Reader output is assigned to and fixed by serial reconciliation. |
| OCR CLI and binary | Wire: method entries, paginated results, next-page bodies and error Values are sorted. Fixed rawDocument body uses feature-off `content`, `mimeType` order. Diagnostic containment and reparsed token files are Out; provider passthrough retains original text. |
| X writer | Wire: request bodies and final result Value are sorted before serialization and scrubbing. |

Search records: `continuation7-analytics-docs-search.log`, `calendar-marketing-wrapper-search-cont7.log`, `gmail-ocr-wrapper-search-cont7.log`, `continuation7-service-inventory.log`, and `continuation7-service-wrapper-search.log` under `tmp/cutover-10-p10-repair/IMPL-10H/`. No additional in-scope unsorted Wire or Integrity site was found. The previously named out-of-scope readers and binary emitters were fixed by the wave 4 serial decision. The earlier statement that wrapper inspection was incomplete is superseded by this inventory. Existing continuation 4 and 6 test evidence remains recorded above; formal review and settled-tree integration are downstream.
