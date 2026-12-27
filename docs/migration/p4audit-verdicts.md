# Shared unit and mutation verdicts

Design for independent review at `82a4c62f47fbb322c977cb970f506fc4c85f559b`. All eleven rows of [noko-open-findings.md](noko-open-findings.md) remain open. The reproduced defects are in checks. None warrants changing Odin behavior, model expectations, fixed inventories or pinned dependencies. The evidence model below applies to every row. Product proofs and replays constrain the operations under test and cannot establish that the runner actually completed them.

## Contract and ownership

One execution has one selected inventory, one complete combined transcript and one observed terminal status. Accept a clean selection of positive size N only for exit 0 and exactly one unquoted whole runner line. Spell N exactly as `str(N)`, with ASCII digits. For one use `Finished 1 test in 1ms. The test was successful.` For larger N use `Finished N tests in 1ms. All tests were successful.` Call these C(N). Vary the duration according to the number/unit pairs in `tests/web_editor/judgments.py:12 DURATION`. Preserve genuine ANSI, µs, composite times, LF/CRLF, ordinary surrounding diagnostics and final lines without LF. Strip only known presentation sequences, never trim a leading quote or indent into validity. Count all report mentions across the log before matching, including quoted, padded, Unicode, cut and repeated mentions. Reject separate failed or undone verdicts, failed rows on success and memory diagnostics (including +++ leak and bad free). Never decide by the first match, last match or a substring.

Keep `scripts/test_completion.py:22 problem` standalone (the isolated CLI and copied task fixtures depend on this). Use it for clean Python unit runs in documents, reconciliation, terminal and storage. Preserve each runner's independent status check and complete logs. Pass the actual return code at the point the full output is available, via an optional expected unit count on the local run function, with no count on other commands. In storage keep the existing ownership result and require its successful status separately. Keep `tests/transcripts.py:16 unit_verdict` as the success and named-failure reader for its existing clients. Exercise both readers against common cases in `tests/verdicts_test.py`. Use the existing workflow grammar for workflow callers. Do not introduce a dependency on a tests directory into the standalone script.

Only change this report and the nine Python files named below. Storage, services, app, search, engine and events inputs are integrated on this base. Preserve storage's process and proof controls, search's publication and replay controls, services' launch checks, and the adapter timing changes in speed-verdicts. No edits to owned processes, parallel pool, consumers outside scope, central findings, operation probes, audit scripts or repository mise configuration. No prior review or early design was present. Freeze overlapping edits for replanning. Shell routing belongs to the reserved owner. No helper test can close a bypass.

## Baseline method

Focused offline observations only. Each letter below denotes one retained full log relative to this checkout. The indicated line ranges are the per-row evidence. Running the unchanged migration runner in an isolated scratch harness with a temporary probe task allowed inspecting decisions without compiling programs. The task ran `python -B probe.py` with SOURCE set to this checkout and BASE set to the commit above. The commands for each were `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report "$ev/report.json" verify:probe` with the matching evidence directory ev. Each contains the exact probe source and runner JSON. The report's Git revision and dirty flag describe the temporary harness, and its temporary logs were copied intact before scratch cleanup. The source revision appears at log line 2. These exits indicate completed observations only.

* A — `.raven/verdict-design.fSUWc0U9/checks.hxrh3i9f/verify-probe.log`, task and runner exit 0. Evaluated the current predicate statements with scripted output, ran the actual shell grep lines with controlled variables and logs, recorded the reconciliation loop argv, and invoked the shared function and draft caller. No complete mise product task ran.
* B — `.raven/verdict-design.dFhgP1RV/checks._a5zybns/verify-probe.log`, task and runner exit 0. Invoked the real isolated CLI with expected 1 and status 0. Evaluated the cache and search require statements with scripted status, rows and counts. The first word of each consumer line is the decision, followed by the input and the assertion's message.

For all rows use these zero-status inputs unless specified. P is `note: ` followed by C, Q is C enclosed in double quotes, F ends after the noun, X is C followed on another line by `1 test failed.`, D is C followed by C(2). Test identical duplicates too. The required result is C alone accepted, each fault rejected for its own reason. Repeat valid input with exit 1, signal, timeout, incomplete log and memory fault separately. Keep real status handling independent from content. Record the original bytes, selector, count, status and reason in each regression. A failed build or unrelated exception cannot establish rejection.

## REQ-system-11 · row 46

`tests/storage_soko/proofs/check.py:152–162 unit_problems` extracts an interior suffix. At 973–978 the actual `verify:storage-soko` run already requires successful ownership and status. A4 accepted C, P and X. Q with a closing quote, F alone and D were already refused. Keep these as countercontrols and add an opening quote followed by C with no trailing delimiter to isolate the suffix error. Use the clean reader in unit_problems after the existing terminal normalization. Retain the independent 23 registrations, task_problems no-rerun control and unit_controls at 165–188. Add P/Q/F/X/D, C plus F, wrong noun and ANSI C there. Keep `odin/storage/storage.odin:125 admit`, `odin/storage/model.qnt:266 safe`, proof axiom and weakened controls, simulation, negative traces, first-divergence mutants and loopback intact.

The following read-only mise.toml predicates search anywhere. A5–42 returned shell exit 0 for every input at each listed count. The existing problem function accepted only C on that matrix. Each entry is a separate fixture in `tests/test_completion/check.py`, including equal counts in different packages. Task names use the `verify:` prefix. Include related connector predicates from the sealed list so the re-anchored subset cannot obscure another bypass.

| Line | Task | Package or selection and expected size |
|---|---|---|
|2187,2194|connector-base|secret 3, registry 2, transport 7, auth 6, canceller 1|
|2236|google-auth|google 11, registry 2, auth 6|
|2266,2299|gdocs-read, gdocs-write|each googledocs 26, registry 2|
|2328|web-fetch|web 16|
|2513|package-github|pkgregistry 4, pkgarchive 9, pkgstore 5, pkgstore/local 5, connectors/github 3, connectors/registry 2|
|2540|s3-live|connectors/s3 16, offline only|
|2627,2651|apple-read, apple-write|each apple 28, registry 2|
|2679,2708,2714|notion-read, notion-write|each notion 28, registry 2, transport 7, write also main.notion_wipes_its_token_storage_before_it_reports 1|
|2745|calendar|calendar 10, registry 2|
|2774,2815|gmail-read, gmail-write|gmail 62 or gmailwrite 31, each gmailcli 7|
|3230|storage-soko|storagecli 23|

For the reserved change, follow 3231–3238 (noko-storage 30 and testfd 2). Capture the producer status immediately, retain the complete output, pass both to the strict CLI, propagate refusal. Keep every fixture, mode, selector, proof and mutation. Until wired, test the strict CLI for every package with the inputs above, including a nonzero producer carrying C. Record old shell behavior separately without asserting that accepting a fault is desirable. After wiring use the real task bodies with offline tool doubles, changing only one invocation at a time, verifying it was reached and refused by the helper. Retain normal tasks as independent checks.

## REQ-system-15 · row 49

`tests/documents_host/check.py:60–69 run` checks status, then `main:84–92` searches for the first count. A84–95 accepted F and C for both selections. Replace this decision with the clean check for each actual binary invocation. Add subcases feeding F alone at exit 0, then C, to each selection through the same decision. Require the label, mode and log in a refusal. Keep `SELECTIONS:25–43`, `check_selections:46–57`, exact annotated union, uniqueness and disjointness, one build per mode, runtime main-qualified names, 12 convert and 1 copy. `verify:documents-host` serves `verify:workflow-convert` and `verify:workflow-copy`. Preserve destination safety in `odin/cmd/noko/workflow_convert_publish_darwin.odin:214 destination_open` and cleanup ordering in `workflow_copy_darwin.odin:252 copy_complete` under that same directory.

## ENG-R082 · row 52

`mise.toml:3533 counted` in `verify:prompt-receipt` covers runstore 7, runhost CLI 8, consumer 14. `verify:prompt-turns` uses `counted:3608` for runprogress repair 8, adapter frame 3 and runhost input 3, then native runhost 7 at 3621. A43–49 shows every grep returned 0 on Q as well as C, whereas problem rejected Q. Feed Q separately for all seven selections via the CLI controls above and require a malformed-report refusal. Keep both size-three selectors distinct. The protected paths include `odin/runstore/prompt_receipt.odin:292 prompt_receipt_encode` and `odin/runhost/prompt_issue.odin:81 prompt_issue_begin`. Keep `odin/runhost/prompt_receipt.qnt:137 safe` and `prompt_turns.qnt:83 safe`, proof mutations, 280 and 3466 vectors, private probes, canary scanner, replay and runtime cases. Reserved owner must pass each retained log and producer exit to the helper from a path valid inside fixture directories. Verify all seven selections through actual tasks before closure.

## LIB-P13 · row 75

`tests/transcripts.py:10–34 SUMMARY, unit_verdict` converts arbitrary decimal digits with int, discards the noun and allows either success phrase. A50–83 accepted C, 07, fullwidth ７, a singular noun or singular phrase for seven, and X. At exit 1 with the two expected rows, total 08 or singular 8 test passed. Inner 02 tests failed was already rejected. Capture the total as text, match noun and verdict derived from N, and compare with the canonical string without conversion. Keep the broader mention detector so a malformed second count cannot disappear. In `unit_controls:56ff` test singular success for seven, padded and mismatched totals on failures, and malformed inner failure counts. For k expected distinct failures require exit 1, 1 ≤ k ≤ N, the exact sorted names with no duplicate or extra rows, and the exact verdict. For k=N use “The test failed.” at one and “All tests failed.” otherwise. For k<N use canonical k and the matching noun. Preserve real qualified rows, ANSI, diagnostic checks and MEMORY on both paths. Reject a stray contradictory result outside the one report. Include clean single and multiple expected failures, both total and partial, wrong exit and unrelated names. This protects e.g. `odin/cachepolicy/policy.odin:46 expired` and `odin/searchindex/policy/policy.odin:49 publish_verdict` under their respective `model.qnt:262,240 safe`. See row 93 for real consumers.

## SVC-D181 · row 82

`tests/task_reconcile/check.py:86–93 main` uses odin test with compile-time ODIN_TEST_NAMES and a fragment regex. A108–128 accepted F, Q, X and C for all three sizes and recorded three compile-time selectors without a runtime selection. Keep UNIT:26–34 and VET:36–40. Factor the native loop into a callable taking the logged runner. Per selected mode and distinct package/flags build once using odin build with -build-mode:test, existing vet scopes, mode, fatal bad memory, one thread and unique output. Use distinct build and execution logs via run:58–66. Execute that binary with exactly one `-tests:` argument containing the ordered fully qualified UNIT list (taskreconcile 4, reconcilestore 2, main 1). Require actual exit 0 and C for that invocation.

In `tests/verdicts_test.py` record the callable's actual argv with a scripted runner. Load the main-guarded file by path without executing main. Check full build identity and exact argv against an independent selection inventory using test_launches plus explicit checks for missing, repeated, extra or swapped flags, wrong binary and compiler names. Delete a selector while still emitting C, require a selection failure even when all-package count coincides. Separately preserve the selector and emit F, Q or X. Confirm no run follows a build failure. Then run clean controls and `verify:task-reconcile`. Keep `odin/taskreconcile/decide.odin:69 decide`, TaskReconcile.lean expiry_is_strict and pending_request_refused, weakened ≤ control, `tests/task_reconcile/TaskReconcile.qnt:52 safe`, all witnesses, seeds, real process and cancellation_run first divergence at step 3. No evidence yet of a dropped selector in the real compiler.

## REQ-documents-16 · row 87

`tests/workflow_process.py:158–165 test_run` returns raw text plus an existential match. A129–141 at N=10 accepted C, P, Q, X and D in the helper and refused F. The actual draft caller with scripted run accepted C and X, refused D, P, Q and F. Distinguish helper acceptance from downstream acceptance. `tests/web_editor/judgments.py:30 one_summary` already counts mentions. `tests/workflow_draft/check.py:149 Gate.selected` ignores the boolean but calls it, as do definition_edits:121, definition_retention:64, definition_history:93, definition_cli:64, workflow_register/gate.py:75, web_editor:208/213/234 and workflow_description:112/155/166 (paths under tests, check.py unless indicated). Retain these independent checks. No claim that duplicate counts escaped the whole draft task.

At test_run require one_summary with the correct success or single-failure form, plus refusal of separate contradictions and memory faults. Use a local import from web_editor.judgments under tests, without changing global search order or starting any commands on import. The run callback already enforces expect before returning text. Allow only the existing (0,) and (1,) contracts. For (1,) also require exactly the selected qualified failed_row. Preserve the original valid text for diagnosis. For invalid text return a non-verdict diagnostic string with label and reason and False, never the apparently successful raw verdict. Keep the entire original evidence in the command log. Thus even callers discarding the boolean fail their normal one_summary and keep their own Failed or SystemExit exception type. Do not unconditionally raise a new exception that bypasses expect_failed at draft:492. Preserve ScriptedTests:168ff, the Verdicts wrapper at judgments:215–236 that completes its synthetic success, and the non-test consumer expectation at workflow_description:409.

Test the shared result and the first tuple element alone with D, X, missing selection, status faults and C in verify:verdicts. Exercise actual Gate.selected with Recorder and scripted Verdicts(ScriptedTests), including a single expected failure and missing/wrong/duplicate rows. Preserve layout-mutant's exact diagnostics at workflow_description:134–169 and webhost recovery diagnostics at draft:214–243. Keep `odin/webhost/drafts_darwin.odin:286 draft_save`, `odin/webeditor/drafts.qnt:145 safe`, launch inventory, paired workers, reaping and replay. Verify workflow-draft, workflow-description, web-editor and all other caller tasks below.

## REQ-documents-17 · row 88

Same production model and gates as row 49. `tests/documents_host/check.py:90–92 main` stops at the first match. A88–89 and A94–95 accepted X and D for both sizes. For each selection independently feed C followed by a standalone failure, C followed by a contradictory full failure report, and two success reports (equal and unequal). Require distinct contradiction or multiplicity refusals via the row 49 change, then clean ANSI C. Keep every command case in `odin/cmd/noko/documents_host_darwin_test.odin` including documents_destination_failures_never_create:423 and documents_copy_closes_the_owner_before_output:1966. A fragment-only case supplies no evidence for this row.

## REQ-engine-17 · row 91

The same receipt and turns paths, models and seven selections as row 52 independently accept X (A43–49, shell exit 0, helper refused) at mise.toml:3533/3608/3621. `scripts/test_completion.py:22–38 problem` already checks NEGATIVE, but these tasks bypass it. Keep X separate from Q. Feed a genuine C plus a separate failure through each CLI subcase, require a contradiction diagnostic and retain clean C. Also append a second failed report and require multiplicity refusal. Repeat through both actual tasks after reserved wiring, preserving each producer status and full log. Open until then.

## REQ-library-10 · row 93

`tests/transcripts.py:56ff unit_controls` lacks the canonical spelling and crossed-success cases in row 75. B11–36 accepted padded and fullwidth totals, wrong nouns and swapped phrases for both policies at exit 0. At exit 1 both accepted padded totals with the right named rows but refused padded inner failure counts. The well-formed success and failure twins passed. Add each as a separate subcase with clean ANSI twins. Use literal seven and actual consumer sizes. `tests/cache_maintenance/check.py:95,146,152 main` calls controls and checks policy 14, cli 8 and six named controls. `tests/searchindex/check.py:244,345–356 gate,499 native_publication_controls` uses policy/package/retrieval 8, searchcli/operator 48 and single publication selections. Exercise these exact decisions with substituted outputs in focused probes, including expiry_equality and early_advance with their original failure names. Retain all controls, Cache.lean, Searchindex.lean, safe models and policy paths of row 75. Leave mismatch and matcher_controls untouched, including trace, field, step, action and values. Run verify:cache-maintenance, verify:search-index, verify:retrieval and verify:known-faults-runtime.

## SYS-R149 · row 94

`scripts/test_completion.py:16–17 VERDICT,30–35 problem` excludes literal 1 in the plural branch but normalizes other decimal spellings with int. B3–10 returned exit 0 for plural 01, １ and ٠١ as well as canonical singular 1. Literal plural 1 and padded singular 01 already returned 1. Compare captured spelling directly to str(expected), constrain the accepted count to ASCII, retain broad mention detection and enforce the corresponding noun and phrase. Extend `tests/test_completion/check.py:42–48 REFUSED_ONE` and Transcripts with plural 01, Unicode one, padded multiple, crossed forms, valid one and many, colors and independent exit controls. Require CLI exit 1 for invalid evidence, 0 for genuine evidence. Preserve isolated -IB invocation and GraphqlDiffTask/SandboxTask fake tool controls. Actual consumers include verify:graphql-diff (mise.toml:1266), sandbox-run:2572, storage-soko:3234/3238 and specialist-serve:5521. The model is core:testing's count grammar, independent of those product semantics.

## SYS-R163 · row 96

`tests/terminal_control/check.py:81–89 run` already checks status but main:127–133 searches only for a count. A96–107 accepted Q, F and X as readily as C at both sizes. Pass separate expected sizes through the clean unit path, consumer 8 at tests/terminal_control/consumer and adapter 17 at odin/tui. Add per-suite Q at exit 0 with the other suite clean, F, X, nonzero C and genuine colored C using the same checker in verify:terminal-control. Keep the existing check_modes selection, vet, one thread and fatal memory. Preserve `odin/tuicontrol/tuicontrol.odin:119 step`, model.qnt:293 safe, Bound.lean schedule_bounded and false 3699 control, private probes, 19 witnesses, 16 seeds, clean replay, all five first-divergence mutants and 16 headless PTY cases.

## Evidence and gates

For implementation, keep minimized text and argv cases under tests in the listed existing control files, including tests/verdicts_test.py (verify:verdicts at mise.toml:5488ff). Use subtests inside existing selections where counts are pinned. No new inventory gate. Run the same cases against the base and candidate paths with scripted tools, then normal controls. Exercise exact selectors and logs via the real runner functions in addition to isolated predicates. Keep each before/after pair independent. Record per ID the tested revision, command, input, actual child status, expected and observed decision and diagnostic, runner exit and persistent full log path. Include negative evidence and any false refusal with its corrected positive twin. Mark already-caught or unresolved cases open. Never count a timeout, missing terminal status, unrelated diagnostic or partial report as proof. No child or temporary artifact may outlive its owner except retained evidence under .raven.

Use the inherited offline tool roots, private scratch and HOME, no live credentials, alerts, windows or provider calls. Use scripts/check_modes.py with ODIN_CHECK_RELEASE unset. No optimized builds. Use odin check alone for vetting outside the required execution builds. During implementation batch only changed focused controls, e.g. `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:verdicts verify:documents-host verify:task-reconcile` if those paths changed. Reuse unchanged evidence and leave the complete batch to verification.

On the sealed reviewed candidate run once in the foreground, with a fresh report path under .raven. This is the complete slice list.

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  --report ".raven/completion/verdicts-$(git rev-parse HEAD).json" \
  verify:safety verify:check-modes verify:verdicts verify:documents-host \
  verify:terminal-control verify:task-reconcile verify:workflow-draft \
  verify:web-editor verify:web-bootstrap verify:definition-edits \
  verify:definition-history verify:workflow-description verify:workflow-definition-cli \
  verify:workflow-register verify:workflow-convert verify:workflow-copy verify:anydoc \
  verify:cache-maintenance verify:search-index verify:retrieval verify:known-faults-runtime \
  verify:voice-input-lifecycle verify:gc-delete verify:graphql-diff verify:sandbox-run \
  verify:specialist-serve verify:storage-soko verify:connector-base verify:google-auth \
  verify:gdocs-read verify:gdocs-write verify:web-fetch verify:package-github verify:s3-live \
  verify:apple-read verify:apple-write verify:notion-read verify:notion-write \
  verify:calendar verify:gmail-read verify:gmail-write verify:prompt-receipt \
  verify:prompt-turns verify:parallel-checks
```

Retain all dependency checks and real acceptance cases. Record any Notion or parallel failure with exact status and log for independent review. Keep it open for integrated rerun without editing those owners' files. The coordinator alone runs --all at integration. No design probe establishes acceptance.

## Implementation evidence

The implementation edits the shared Python readers, their callers and the
existing controls. The proof and model sources, replay commands, mutation
predictions and pinned inventories remain as reviewed. The candidate uses
`e73f0f827d4c26c84e6d649dda9d8de490d3e78b` plus the working-tree changes below.
The final verification gate owns the sealed-commit result.

### REQ-system-11

Baseline A4 accepted the prefixed report and the separate failure in the pure
storage reader. Its closed quote, cut count and duplicate controls already
failed. `tests/storage_soko/proofs/check.py:157 unit_problems` now passes the
terminal-normalized bytes and actual exit status to the standalone reader.
The gate keeps the independent ownership decision, 23 registrations,
no-second-run control, Lean obligations and mutations, and Quint `safe`
checks for `storage.admit`. The new controls cover an unmatched opening quote
as well as the fully quoted report. The connector and storage CLI shell
predicates from A5–42 remain open for the reserved wiring. Their per-selector
CLI fixtures are in `tests/test_completion/check.py:114 ReservedShellSelections`.

### REQ-system-15

A84–95 accepted the cut count for the 12 conversion tests and the one copy
test. `tests/documents_host/check.py:77 run_units` sends each selected binary's
whole log, expected count and observed exit to its logged runner. The
fragment is refused as an incomplete runner report. The build stays shared
within a mode, and the pinned names, declaration union, destination safety
and copy cleanup cases stay in `verify:documents-host`.

### ENG-R082

A43–49 shows the quoted verdict passing the original shell predicate for
all seven receipt and prompt-turn selections. The new isolated CLI cases
exercise those seven selections, including both independent size-three
selections, and require a malformed-report diagnostic. The shell routes in
`verify:prompt-receipt` and `verify:prompt-turns` remain open. The
`prompt_receipt_encode` and `prompt_issue_begin` paths and their `safe` models
remain under the original proofs, vectors, replays and controls.

### LIB-P13

A50–83 reproduced the permissive count and success forms for the shared
reader. `tests/transcripts.py:21 unit_verdict` compares the ASCII count as text,
checks the noun and exact outcome, and rejects another mention or a separate
contradiction. On exit 1 it requires the exact set of named rows, with no
duplicates, and a canonical total or partial failure verdict. The new
controls include single and multiple failures, exact qualified runner rows,
wrong exits, memory diagnostics and colored reports. The cache expiry and
search publication proofs, models and replays retain their original
expectations.

### SVC-D181

A108–128 shows the three compile-time selectors and the fragment, quote and
contradiction accepted at exit zero. `tests/task_reconcile/check.py:50 run_units`
builds each package once per selected mode with its existing vet scope and
fatal-memory flags, and runs one explicit qualified selector against each
test binary. `tests/verdicts_test.py:279 UnitEvidence` checks the complete build
and run vectors against an independent inventory. Its missing-selector
control still produces a complete four-test report and fails the launch
inventory. The separate transcript controls preserve the selector and fail
the verdict. The build failure control reaches no test execution. The
`taskreconcile.decide` obligations, weakened expiry proof and
`cancellation_run` first-divergence control remain in `verify:task-reconcile`.

### REQ-documents-16

A129–141 found permissive acceptance in the shared helper, with the actual
draft caller independently refusing prefixes, quotes and duplicate reports
but accepting a separate failure after success. `tests/workflow_process.py:158 test_run`
now uses the workflow summary and failed-row judgments and refuses
contradictions, memory faults and malformed or extra reports. A refusal
returns diagnostic text and false, preserving the callers' existing error
types even when they ignore the boolean. `Gate.selected` is exercised with
`Recorder` and scripted success and failure reports, including wrong,
duplicate and missing failure rows. The draft save `safe` model, replay,
workers and layout/recovery mutation diagnostics retain their existing gates.
The design's requirement to return raw valid text conflicts with the CRLF
contract at these callers. Their independent `one_summary` and `failed_row`
judgments accept LF boundaries. The shared runner normalizes CRLF to LF on
return and preserves the original bytes in the command log. Both successful
and expected-failure CRLF reports go through the actual draft caller.

### REQ-documents-17

The additional reports and contradictory failure accepted in A88–89 and
A94–95 are now distinct controls on each documents selection. A separate
failure fails for contradiction and two counts fail for multiplicity,
including a full failure report after a clean one. Both colored clean
reports remain accepted. The normal `verify:documents-host` suite still
runs the original publication and owned-file cleanup cases.

### REQ-engine-17

A43–49 also shows the original shell predicates accepting a separate failed
verdict after success. Each prompt selection now has a standalone CLI
contradiction control and a second full failure report control, alongside
its clean twin. The actual shell routes and their closure remain reserved
with ENG-R082.

### REQ-library-10

B11–36 observed accepted noncanonical transcripts in the cache and search
unit assertions. The shared controls and focused probe cover the original
policy and CLI counts, additional search package and operator counts, and
native publication singles. The failure probes keep the original
`expiry_equality` and `early_advance` names and exit 1. Their padded inner
failure counts were already refused. `mismatch` and `matcher_controls` keep
their original replay identities, fields, steps, actions and observations.

### SYS-R149

B3–10 observed the isolated CLI accepting plural Unicode or padded one.
`scripts/test_completion.py:25 problem` now requires canonical ASCII spelling,
the corresponding noun and the exact complete success phrase. The isolated
`-IB` controls retain the GraphQL and sandbox fake-tool checks and exercise
canonical one and many, color, composite durations, CRLF, and independently
supplied nonzero status. The CLI remains standalone and the already-wired
tasks keep using it.

### SYS-R163

A96–107 observed the quote, fragment and contradiction accepted by each
terminal suite at exit zero. `tests/terminal_control/check.py:85 run_units`
passes the consumer and adapter counts independently to the same logged
judgment used by the gate. The scripted producer changes one suite at a
time. The `tuicontrol.step` boundary, model, false bound and five replay
mutations retain their original checks, alongside the headless PTY cases.

### Pre-gate commands and retained logs

The normal pre-gate command, with `ODIN_CHECK_RELEASE` unset, was:

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  --report .raven/completion/verdicts-pre-gate.json \
  verify:verdicts verify:documents-host verify:task-reconcile \
  verify:terminal-control verify:storage-soko verify:workflow-draft \
  verify:workflow-description verify:web-editor verify:cache-maintenance \
  verify:search-index verify:retrieval verify:known-faults-runtime
```

The document host's native logs are under `.raven/documents-host.mlci_mvq`
(12 conversion and one copy selection, both exit 0). Task reconciliation
keeps the three pairs of build and execution logs under
`.raven/task-reconcile.pqybh4_b` (4, 2 and 1 tests, all exit 0). Both terminal
native logs are under `.raven/terminal-control.2ytyp4ie` (8 and 17 tests,
both exit 0). The pure storage unit command log, copied after its exit
footer was written, is `.raven/verdict-implementation/storage-unit-none.log`
(23 tests, exit 0). Draft mutation and normal launch logs are under
`.raven/workflow-draft-logs.qs6pofse`. The task logs record the individual
process launches and distinguish expected mutation failures from gate
failures.

The batch finished with runner exit 0. Its report is
`.raven/completion/verdicts-pre-gate.json`. The normal cases,
Lean and Quint stages, and expected mutation failures reported by
these gates passed on the working tree.

| Task | Exit | Complete task log |
|---|---:|---|
| `verify:cache-maintenance` | 0 | `.raven/checks.pyrxwg1h/verify-cache-maintenance.log` |
| `verify:documents-host` | 0 | `.raven/checks.pyrxwg1h/verify-documents-host.log` |
| `verify:known-faults-runtime` | 0 | `.raven/checks.pyrxwg1h/verify-known-faults-runtime.log` |
| `verify:packages` | 0 | `.raven/checks.pyrxwg1h/builds.log` |
| `verify:retrieval` | 0 | `.raven/checks.pyrxwg1h/verify-retrieval.log` |
| `verify:search-index` | 0 | `.raven/checks.pyrxwg1h/verify-search-index.log` |
| `verify:storage-soko` | 0 | `.raven/checks.pyrxwg1h/verify-storage-soko.log` |
| `verify:task-reconcile` | 0 | `.raven/checks.pyrxwg1h/verify-task-reconcile.log` |
| `verify:terminal-control` | 0 | `.raven/checks.pyrxwg1h/verify-terminal-control.log` |
| `verify:verdicts` | 0 | `.raven/checks.pyrxwg1h/verify-verdicts.log` |
| `verify:web-editor` | 0 | `.raven/checks.pyrxwg1h/verify-web-editor.log` |
| `verify:workflow-description` | 0 | `.raven/checks.pyrxwg1h/verify-workflow-description.log` |
| `verify:workflow-draft` | 0 | `.raven/checks.pyrxwg1h/verify-workflow-draft.log` |

The focused offline harness uses the same runner, the checkout's Git metadata,
the inherited tool and slot roots, and a separate private HOME per task. Its
initial `verify:probe` exited 1 before loading the probe because the scratch
mise configuration did not pin Python. The complete setup failure is in
`.raven/verdict-implementation/.raven/checks.ht26j0pe/verify-probe.log`.
After the scratch task was given the same Python pin as the checkout,
`verify:check-modes` exited 0 in the same runner batch. Its complete log is
`.raven/verdict-implementation/.raven/checks.ht26j0pe/verify-check-modes.log`.
The batch report records runner exit 1 for the initial probe startup failure
at `.raven/verdict-implementation/report.json`.

The focused probe retry finished with task and runner exit 0. The report is
`.raven/verdict-implementation/probe-report.json` and the full log is
`.raven/verdict-implementation/.raven/checks.icuyg5ff/verify-probe.log`.
It compared the base `82a4c62f47fbb322c977cb970f506fc4c85f559b` decisions
with the current readers and ran the 13 changed offline controls. The
script is `.raven/verdict-implementation/probe.py`. Reproduce from this
checkout with its inherited settings:

```sh
export VERDICT_SOURCE="$(pwd -P)"
export GIT_DIR="$(git rev-parse --absolute-git-dir)"
export GIT_WORK_TREE="$VERDICT_SOURCE"
export MISE_TRUSTED_CONFIG_PATHS="$(cd .raven/verdict-implementation && pwd -P)"
unset ODIN_CHECK_RELEASE
mise exec -- python -B .raven/verdict-implementation/scripts/migration/run_checks.py \
  --jobs 1 --report .raven/verdict-implementation/reproduction.json verify:probe
```

The log records the Python implementation diff SHA-256
`5bbac3051a94dd1ed824f7e38a2310fcb4c613adddc5190c34b808c09e6987fb`.
The following groups pair the reviewed baseline observations with the
candidate probe inputs and results:

| Finding | Baseline | Candidate probe log |
|---|---|---|
| REQ-system-11 | A4–42 | 61–83 for pure storage and 153–950 for isolated CLI call-site fixtures |
| REQ-system-15 | A84–95 | 1146–1254 for both document selections |
| ENG-R082 | A43–49 | 955–1081, seven quoted reports marked ENG-R082 |
| LIB-P13 | A50–83 | 1100–1142 and the shared named-failure controls |
| SVC-D181 | A108–128 | 1368–1419 for argv and separate verdict faults |
| REQ-documents-16 | A129–141 | 86–152 and 1423–1497, including both CRLF false refusals and their corrected decisions |
| REQ-documents-17 | A88–89 and A94–95 | 1146–1254 for separate failure and duplicated-report cases |
| REQ-engine-17 | A43–49 | 951–1097 for prompt receipt and turns CLI verdicts |
| REQ-library-10 | B11–36 | 4–60 for the original cache and search assertion expressions |
| SYS-R149 | B3–10 | CLI controls at the end of the log, with exit-status and crossed-form cases |
| SYS-R163 | A96–107 | 1257–1365 for the independent consumer and adapter controls |

The connector, storage CLI, prompt receipt and prompt turns shell predicates
remain open. Their baseline predicate probes still apply because
`mise.toml` did not change in this slice. The isolated CLI results establish
the helper's decision for each selection. The actual negative shell routing
cases remain the reserved owner's responsibility.
