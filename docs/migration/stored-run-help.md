# Restore compact help for stored workflow runs

## Decision

At `6e22ee2ceff1cd29f111ae78c93b02ab5a9c2ce2`, restore the four lines
below for exactly `noko workflow run --store --help`. Keep the independently
written oracle in `odin/runhost/tests/check.py:257–265` unchanged. The
invariant is that the short help shows a FILE invocation and a valid saved
Gmail invocation, with the same selector and draft spellings as the detailed
help. Help confers no authority and dispatches no work. Every other public
help response and every parsing, refusal and execution decision stays fixed.

```text
usage: noko workflow run --store ROOT --run-id ID [--pause-uncertain] [--max-steps N] [--deadline-ms N] [GRANT] FILE
       noko workflow run --store ROOT --run-id ID --catalog-snapshot TOKEN [--max-steps N] [--deadline-ms N] GMAIL_GRANT
GMAIL_GRANT: --authorize-launch --connector-grant gmail.collect@ACCOUNT or gmail.resume@ACCOUNT
Draft: --authorize-launch --connector-grant gmail.draft_create@ACCOUNT --connector-apply ID --connector-confirm DIGEST
```

Success means exit 0, empty stderr and 453 ASCII bytes on stdout. The
line lengths including LF are 117, 121, 96 and 119. Keep seven leading
spaces on line two, no blank lines, and one final LF. SHA-256 of the
literal oracle with those LFs is
`103e73345645a86d4d085d93681f87a1392587369e92d4601e14f3ee0948a5b3`.
The Python helper uses text mode. Preserve its exact tuple comparison
and check the raw bytes too during acceptance.

## Evidence and compatibility

The supplied `.riela/incoming/gmhelp170.log` shows only line one for run
and the full grant text for resume. Its final PASS does not check selector
presence. In `.riela/incoming/nsettings170.log` the Settings journey finishes
successfully, then the separate mail command stops at
`tests/catalogparity/gmail_workflow.py:126–131`. It calls the production
CLI for run first and resume second, requiring all three selectors on
each. The first failure prevents the later cases from running. Neither
log establishes a passing mail suite or a complete terminal status for
the enclosing job.

* `185c97a5b` added the compact form. `b97469f21` pinned it and added
  stored Gmail coverage. `55f20a824` made refusal exits exact.
  `e0f4f1278` removed lines two through four from HELP_RUN, added two
  explanatory lines inside HELP_GMAIL_GRANT and appended that expanded
  block to HELP_RUN_CATALOG. Later service and social additions including
  `c63192df9` and `3a1ac5b19` further expanded the detailed help.
* Thus appending today's HELP_GMAIL_GRANT after the old catalog line
  adds 160 unwanted bytes. Appending HELP_RUN_CATALOG changes the usage
  syntax and adds service text. Shortening either shared block loses
  reviewed guidance. The four-line expectation remains satisfiable.
  TOKEN stands for the canonical snapshot coordinate. Line two is a
  specialized invocation for saved Gmail reads. The two alternatives
  share the authorization prefix and each selects one operation. Draft
  replaces that whole grant with line four. Other catalog plans can use
  other grants or none. The compact form need not enumerate them.
* `odin/operator/tests/check.py:1415ff` checks prefixes, empty stderr,
  determinism and distinct help. Its separate operator syntax and
  `odin/operator/rerun_test.odin` describe the general catalog and window
  forms. `tests/run_reconcile/check.py:298` requires the pause option.
  `tests/catalogparity/gmail_collection.py:434` and
  `tests/native_completion/productivity/run.py:213` require the read
  alternatives on catalog help, “fresh run” on resume and separate direct
  Gmail help, with no checkpoint or peer requests. Preserve all of these.
  No other incompatible stored-help golden was found in tracked source.

## Production edit and ownership

Change only constant composition in `odin/runhost/types.odin:73–104`.
Extract the first and last LF-terminated literals of HELP_GMAIL_GRANT as
two package-private string constants, HELP_GMAIL_READ_LINE and
HELP_GMAIL_DRAFT_LINE. Define HELP_GMAIL_GRANT as the read line, both
existing explanatory literals in place, then the draft line. Define
HELP_RUN as its existing literal plus the exact second literal above
plus HELP_GMAIL_READ_LINE plus HELP_GMAIL_DRAFT_LINE. Leave HELP_RESUME,
HELP_SERVICE_GRANT, HELP_SOCIAL_GRANT and `parse_catalog.odin` untouched.
No runtime assembly, slicing by offsets, copied grant grammar or new API.

Keep `parse_request :: proc(verb: string, tail: []string) -> (Request, Parse_Kind)`,
its `parse` wrapper and `help_text :: proc "contextless" (op: Operation) -> string`.
Request strings borrow argv through synchronous use. The help strings
have static lifetime, require no release and never interpolate argv.
The exhaustive switch's trailing raw fallback also returns HELP_RUN.
It follows the restored constant and creates no new reachable verb.
Do not cast invalid enum values to exercise it. No new imports, owners,
callbacks, buffers or threads. Keep the existing synchronous writes and
failure handling.

## Routing and truthful bounds

Follow `odin/cmd/noko/main.odin:571–613` on Darwin after the earlier
special routes. Keep media precedence. `a229f10ae` and `0c333b699`
introduced the named reply path and its single retained exit. They did
not remove the help bytes. Preserve the lazy named alias and original
raw tail fallback to `phcli.run_main` after HTTP selection, including
standalone `workflow run --help` and malformed unclaimed tails. Keep
`c1dba91ad` test isolation. Do not change root, guide or workflow help.

| Tail after workflow | Owner and result |
| --- | --- |
| `run --store --help` | Leading store, no catalog option. `runhost.process_main` → `parse_request_ordinary` returns .Help with .Run → `help_text(.Run)`. |
| `run --store --catalog-snapshot --help` | Any exact catalog option after leading store selects `catalog_workflow_run` in `catalog_run_darwin.odin:190–197`. Only this exact three-token tail writes HELP_RUN_CATALOG directly via `pdfcli.write_all`, before parsing or root access. The pure parser alone returns .Usage. |
| `resume --help` | `public_workflow_process_main` passes its scoped adapter to `process_main`. .Help with .Resume writes HELP_RESUME, including both saved-snapshot notes, Gmail and service guidance. HELP_RESUME_CATALOG is a separate constant with no CLI selector here. |
| `run --store -h`, `run --store --help extra`, `run --store /private/r --run-id 1 --help`, `resume --store --help`, `resume --catalog-snapshot --help` | Exit 2, empty stdout, exactly `noko: workflow run: usage\n` or `noko: workflow resume: usage\n` according to verb. |
| `run --store --catalog-snapshot`, `run --store --catalog-snapshot --help extra`, `run --store --help --catalog-snapshot` | Invalid catalog route, exit 2 with both streams empty. Never retry as FILE, named or standalone. |

All successful help writes exit 0 with empty stderr. In
`runhost/main_darwin.odin:99ff` help and usage return before trace open
and execution. Failed help output returns 1 with a best-effort
`noko: workflow VERB: write_failed\n`. The dedicated catalog writer
returns 1 directly on failure. Keep completion unset and retention idle.

The durable parser requires an absolute root and canonical positive
u64 ID. FILE starts may place `--pause-uncertain` immediately after ID.
For catalog starts the coordinate replaces FILE. `catalog_token_parse`
requires 32 lowercase hex digits encoding a nonzero authority, a valid
catalog ID and an unpadded positive i64 sequence separated by slashes.
Keep the detailed AUTHORITY/ID/SEQ, budget, repeatable `--param K=V`,
`--allow-dependency ID` and optional grant syntax. General catalog resume
can resupply matching inputs against the frozen binding. It takes no
new coordinate, FILE or budget. Preserve all input limits and exclusivity.

In `native_grant.odin`, `strip_native`, `native_request_ok` and
`native_selectors` restrict these Gmail grants to catalog start or resume,
without parameters, dependencies, pause, file or mixed authorities.
Require one authorization and one exact selector with a valid account.
Reads take neither apply nor confirm. Draft needs both, respectively
32 and 64 lowercase hex digits, plus valid reviewed approval at admission.
Parsing alone never grants access. Preserve `native_gmail_config` login,
binding, preview and policy checks. Repeat the original grant on workflow
resume against the saved snapshot. Continuing collection via gmail.resume
requires a fresh saved-step run. Keep the exact reader and private
checkpoint guidance in both long forms.

## Tests and acceptance left to the coordinator

1. Extend the existing `@(test) parse_durable_prefix :: proc(t: ^testing.T)`
   in `odin/runhost/runhost_test.odin` under `#+test`. Keep each existing
   assertion. Retain the returned Request for both help cases, assert
   .Help, correct op and verb, empty root/file, zero ID, no snapshot or
   native rights. Compare `help_text(req.op)` for run to the four literal
   lines independently of production constants. Check resume and catalog
   retain the ordered read, reader, fresh-run and draft lines and service
   suffix. Assert .Usage for the near misses above and the adapter-only
   help tail at the pure boundary. No new test registration or runner.
2. In that package use synthetic argv to exercise the advertised selectors
   with `--store /private/r --run-id 1`, adding
   `--catalog-snapshot 00000000000000000000000000000001/mail/1` only for
   run. For each grant on run and resume assert .Ok, expected snapshot
   presence, empty file and exact `req.native` fields. Use
   `native_selectors :: proc(sel: Native_Selectors) -> (g: Native_Grant, ok: bool)`
   to check .Gmail_Collect, .Gmail_Resume or .Gmail_Draft_Create, account
   and exact approval strings. Keep malformed grants at .Usage, including
   missing draft halves, read plus confirmation and FILE plus selector.
   These are pure checks with no catalog or provider.
3. Vet affected packages and run the existing checked-memory runhost
   tests, safety and package checks, importer coverage and `test:runhost`.
   `odin/runhost/check.py:776–814` runs the unchanged exact CLI oracle
   against the real binary with the crash driver, debug and release
   when enabled. Preserve standalone flowrun coverage. Compare the routing
   table's raw tuples in an isolated offline fixture, including unchanged
   detailed output against the base and no store, launch or credential
   effects. Retain operator, reconciliation and catalog durable checks.
4. Repeat the failed mail command from `tests/native_completion/check.sh`
   with the current production CLI, separate RUNHOST_DRIVER mail host
   and fresh private work directory. Require the entire
   `gmail_workflow.py` through recovery, draft and refused sinks. Keep
   registration errors at 1, malformed/duplicate/mixed grants and raw
   FILE plus COLLECT at 2, wrong or absent authority and unavailable
   production binding at 1, exact denial checks, zero premature binding
   calls/effects and empty run directory. Keep stale snapshot and changed
   login refusals, exit 42 cuts, ambiguous exit 1 and no repeat effect.
   Preserve the existing collection and productivity journeys and controls.

No further obsolete expectation is established by the failure. In
particular `gmail.send` is still invalid despite the distinct
`gmail.send_message` service. The mail fixture already starts with a
literal, then `mail` at step 1. `report.odin:bput_key` emits decimal
strings in serial, step, wave, item, attempt order. Index 1 in the
decisive and pass-sink checks is the step, so retain "1" and the path
"0", "1", "3". Keep the physical ticket checks in
`tests/catalogparity/gmail_native/main.odin:46ff` and
`native_host_darwin.odin:native_prepare`. The first literal commits a
receipt without staging a result. The second receipt and first result
sync therefore target mail (`coordinator.odin:248,333`), consistent with
the draft fixture correction `2090ac4bb` and sink coverage `f5fbe9ac3`.
Keep the fresh first-publication checks from `090a4d132`. No raw result
fallback for a native, pass or failed sink. Preserve exact result refusal
and unchanged inventory. Report any later discrepancy separately with
its failing input before proposing another edit.

## Browser evidence and scope

At the integrated `68f5fa739` lock, `tests/browser_account/launch.json`
lists `odin/runhost/types.odin` in the Darwin amd64 and arm64
`odin/cmd/noko` build graphs (4602 and 9459) and in odinEdges (12637).
It has no direct sources row. The package test and this document are
outside those graphs. Constant edits leave selected paths, package,
imports, loads, links and reviewed direct bytes unchanged. No manifest,
pin or gate edit follows. The actual CLI build closure **does** change
bytes. Refresh affected compiler dependency and build receipts under
the existing gate (`gate.py:282–290,726ff`) and retain both architecture
comparisons per [the reviewed precedent](named-run-browser-inputs.md).
Prior binary evidence cannot attest this build.

This is a source-only design. Implementation, independent review, all
checks and final integration remain open. Record each final status and
complete log path against the checked revision. Keep existing proofs,
replays, mutation controls and stage-four full suite intact. Ordinary
command text introduces no state machine or exact algorithm and needs
no additional formal obligation.
