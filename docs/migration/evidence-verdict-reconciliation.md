# Reconcile the eleven shared verdict findings

Design for independent review at `c59582318bf4d5b5b4a73bf8ae551019adea82a1`. The assignment is the ordered `gaps` array of `../../project/.raven/completion/gap11.json` at plan revision `c2acf67122d506af59a4e31873fb657ea39e666e`. Seven findings had scoped evidence. Three still bypassed the reader in shell tasks and one had a stale terminal inventory. Both dependent repairs have since received independent approval.

## Reproduction and change

The register `docs/migration/noko-open-findings.md` retains the claims at lines 46–96. Its Phase 4 section at 396–512 records only the earlier 60 assigned decisions. It ends after the app evidence. The original verdict audit explicitly deferred shell routing. The missing work is a documentation update. All eleven historical faults concern the checks. None establishes a product or pinned dependency defect.

The following read-only probe is also the regression test. Full baseline transcript in this section of `docs/migration/evidence-verdict-reconciliation.md`, run at the design base from the checkout root.

```sh
mise exec -- python -B - <<'PY'
import json, pathlib
ids = [g['id'] for g in json.loads(pathlib.Path('../../project/.raven/completion/gap11.json').read_text())['gaps']]
lines = pathlib.Path('docs/migration/noko-open-findings.md').read_text().splitlines()
counts = [sum(s.startswith('| '+i+' |') for s in lines[395:]) for i in ids]
print(counts)
raise SystemExit(counts != [1]*11)
PY
```

```text
[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
```

Final exit 1. After independent design approval append one subsection and evidence key at EOF, with exactly eleven table rows in plan order using the existing `| ID | [L…]` layout. Require eleven ones and exit 0. Keep the entire original blob `0181eda195f4db258e792d7eb19546c30ae56f95` (135315 bytes, 512 lines) as a byte prefix, including all 23 Phase 3 decisions and all 60 prior Phase 4 decisions. Do not revise prior claims or their historical limits. Only this design and that append are in scope. No new tests, program edits, count adjustments or changes to gates.

## Rule for each decision

Link the original line, both sections of [the audit](p4audit-verdicts.md), current file and symbol, and applicable repair section. Give the old input, observed miss or prior refusal, precise new decision and valid twin. Attach the keys below with task and case locators, revision, command, status and full log path resolvable from the register itself. Mark repaired only for the specific behavior supported by a matched comparison and reviewed evidence. Otherwise write **open** with the missing observation. Never use a setup failure, wrong diagnostic, timeout, incomplete capture or unrelated failure as a rejection.

Each invocation must select the intended tests and supply its own status and complete output. Success requires exit 0, one whole report with the fixed ASCII total, matching noun and success phrase, no contradictory failure or memory fault. A requested named failure needs exit 1 and the exact failure form and unique expected rows. Malformed evidence in one invocation cannot be offset by a clean peer. Preserve ANSI and CRLF handling, raw evidence, all selectors, proof and model checks, witnesses, replays and mutation controls.

### Row instructions

Line pairs after each register line refer to the audit's diagnosis and implementation sections. Paths beginning with `tests/` are current. V, T and S below identify normal sealed tasks. Use S for the later normal runs where applicable, citing V separately for historical behavior.

1. **REQ-system-11** L46, audit 22/126. A4 shows suffix matching in pure storage accepted a prefix and separate failure. Closed quotes, fragments and duplicates already failed. C61–83 shows `tests/storage_soko/proofs/check.py:157 unit_problems` refuses both misses and accepts clean 23. Separately A5–42 shows substring grep accepted malformed evidence for 38 connector and storagecli invocations. C153–950 exercises only the CLI. Cite [shell inventory](final-verdict-shell.md#L13) and D/E below for all 38 by task and target. Current `mise.toml:2204–2950,3373` passes the captured log and producer status to `scripts/test_completion.py:25 problem`. Cite S storage-soko and all fourteen connector task logs in the key.
2. **REQ-system-15** L49, audit 44/139. A84–95 accepted bare `Finished 12 tests` and `Finished 1 test` because only a count was needed. C1146–1254 and `tests/verdicts_test.py:297` drive `tests/documents_host/check.py:61 run,77 run_units` with one altered suite and clean peer. Each fragment at exit 0 now yields `not a successful runner report`. Clean convert 12 and copy 1 pass with union and uniqueness intact. S documents-host.
3. **ENG-R082** L52, audit 48/148. A43–49 accepted quoted successes anywhere on a line. C955–1081 isolates CLI refusals. D/E show each quoted report now causes shell exit 1 for malformed success with clean twin 0. Cite all seven targets below and S prompt-receipt and prompt-turns.
4. **LIB-P13** L75, audit 52/158. A50–83 shows numeric comparison and loose grammar accepted 07, ７, singular noun or phrase for seven and padded failure totals. Inner 02 already failed. C1100–1142 and `tests/verdicts_test.py:285` exercise `tests/transcripts.py:21 unit_verdict,70 unit_controls`. Exact spelling, grammar, status and named rows refuse those substitutions. Retain clean one and seven, single, partial and total expected failures and mismatch controls. V and S verdicts.
5. **SVC-D181** L82, audit 56/170. A108–128 used compile-time selection and accepted a fragment, quote and contradiction. C1368–1419 and `tests/verdicts_test.py:377` check `tests/task_reconcile/check.py:50 run_units,62 run_logged`. Three package builds per mode use runtime `-tests:` vectors. A missing selector fails the launch assertion even with clean four. Bad reports fail independently with correct argv. No observed compiler loss. Cite V task-reconcile 4/2/1, six directed and 100 seeded traces and one mutant, plus S task-reconcile.
6. **REQ-documents-16** L87, audit 62/184. A129–141 accepted conflicting counts in the helper. Draft already refused duplicates but accepted a separate failure. C86–152,1423–1497 and `tests/verdicts_test.py:469` show `tests/workflow_process.py:158 test_run` returns diagnostic text and false, so `tests/workflow_draft/check.py:149 Gate.selected` rejects even when ignoring the boolean. Clean ten and qualified single failure pass including CRLF twins with raw bytes retained. S workflow-draft, workflow-description, web-editor and verdicts.
7. **REQ-documents-17** L88, audit 70/202. A88–89,94–95 accepted a correct first count followed by contrary evidence. Same document harness and C range as L49. Both suites independently reject a separate failure as `the report contradicts itself` and a repeated, different or failed second report as `expected one runner report, found 2`. Colored clean twins pass. Cite S documents-host and workflow-copy. V workflow-convert passed historically. Record the later S failure separately.
8. **REQ-engine-17** L91, audit 74/211. A43–49 matched success despite a later failure. C951–1097 tests CLI only. For each prompt target D/E show task exit 0 → 1 for a separate failure (contradiction) and a second full failed report (found 2). Single clean report remains 0. Cite S both prompt tasks separately from L52.
9. **REQ-library-10** L93, audit 78/219. B11–36 and C4–60 substitute evidence at `tests/cache_maintenance/check.py:146,152 main` and `tests/searchindex/check.py:345,350,356 gate,499 native_publication_controls`. The shared grammar defect at L75 let padded or Unicode totals, mixed nouns and crossed success through these assertions. Now false. Clean ANSI at 0 and exact expiry_equality and early_advance failures at 1 remain valid. Padded inner failures already failed. Distinguish substituted assertions from S cache-maintenance, search-index, retrieval and known-faults-runtime.
10. **SYS-R149** L94, audit 82/229. B3–10 standalone CLI accepted plural 01, １ and ٠١ at exit 0. Literal plural 1 and padded singular already exited 1. `scripts/test_completion.py:25 problem` checks canonical text and agreement. `tests/test_completion/check.py:72 Transcripts` and C1924–1932 require impostor exit 1 and clean one and many exit 0. S storage-soko, specialist-serve, graphql-diff and sandbox-run.
11. **SYS-R163** L96, audit 86/239. A96–107 accepted quoted counts. C1257–1365 rejected them independently at historical 8/17. V terminal-control passed then. Cite [terminal diagnosis](final-verdict-terminal.md#L5) and F below. `0755c4e6` added only `odin/tui/desk_darwin_test.odin:406–407 tui.desk_refresh_fences_live_answers` to the prior 17. Independent fixed counts in `tests/terminal_control/check.py:30–31,118 run_logged,132 run_units` and `tests/verdicts_test.py:297–376` now accept unfiltered 8/18. Stale 17 fails count, quoted 17 fails syntax. Each current suite separately refuses quotes, fragments, contradictions, duplicates and nonzero clean output with exact bytes and fail-fast order. Cite T terminal-control, verdicts, tui-topics and S terminal-control and verdicts. Preserve the private probe, false bound, 19 witnesses, 16 seeds, replay, five mutants and 16 headless PTY cases.

## Evidence key to carry into the register

Use paths relative to this checkout. Under `../../raven/` let V, T and S respectively denote `r1-p4audit-verdicts-68bef6098dc5d6da`, `r1-final-verdict-terminal-9c3428a64796857a` and `r1-final-verdict-shell-67982b21e7db73fa`. For each read `completion/{slice,design-review,implementation-review,accepted,checks,checks-run}.json`. Match the approved and accepted SHA to the finished clean report and check each actual task exit and full log. A normal task suffix X below resolves to `verify:X` and `verify-X.log` within the indicated directory. The package dependency uses `builds.log`. The assigned command is the migration runner with the corresponding slice's ordered checks and report `.raven/completion/checks-run.json`. Keep retries separate.

* V `744ef24aa04844b611aa740836e4fc4a27de5a9b`, `V/checks.qscs_h4h/`, 44 assigned plus packages exit 0. Preserve all 17 routing exclusions.
* T `c8d6a1b7a787ccdfc86195dd86611f7a02d93b0a`, `T/checks.d1g1mjmn/`, five assigned plus packages exit 0.
* S `9890a9604f1168156da9cc8f5c47761a4914b4b7`, `S/checks.cmwi_xgu/`, runner exit 1, 42 of 44 assigned and packages exit 0. Both check-modes and workflow-convert exited 1. All 17 routing tasks passed, including connector-base, google-auth, gdocs-read, gdocs-write, web-fetch, package-github, s3-live (offline), apple-read, apple-write, notion-read, notion-write, calendar, gmail-read, gmail-write, storage-soko and the two prompt tasks. Preserve the separate definition-edits build crash and retry in S checks.json outOfScope if discussing retries. Never combine attempts into a green batch.

Use `mise exec -- python -B scripts/migration/run_checks.py --jobs 1` as the focused probe command prefix. These historical records are read-only.

* A and B are the plan evidenceKey logs `V/verdict-design.fSUWc0U9/checks.hxrh3i9f/verify-probe.log` and `V/verdict-design.dFhgP1RV/checks._a5zybns/verify-probe.log`, source `82a4c62f47fbb322c977cb970f506fc4c85f559b`. Each used `--report "$ev/report.json" verify:probe` in scratch as described at audit line 13. Both exit 0 through end at 141 and 37.
* C is `V/verdict-implementation/.raven/checks.icuyg5ff/verify-probe.log` through OK at 1932, successful verify:probe retry exit 0, report `V/verdict-implementation/probe-report.json`. Use the audit's reproduction command at lines 294–321. Exclude initial setup failure. Recomputed `git diff e73f0f82 744ef24a -- scripts tests | shasum -a 256` gives the plan's `5bbac3051a94dd1ed824f7e38a2310fcb4c613adddc5190c34b808c09e6987fb`.
* D and E under `S/completion/shell-probe/` are `baseline/.raven/checks.g8bm6ac5/verify-probe.log` and `candidate/.raven/checks.4qu_0q94/verify-probe.log`. Use `evidence.json` commands and promptCases line pairs. Both used `--report .raven/probe.json verify:probe`, E also requested verify:check-modes. D runner and task 0, 405 cases. E probe 0, 451 cases, runner 1 from adjacent `verify-check-modes.log`. Both scratch reports name `66b850b6c3415230618e4f514213b493ba159146`. Their task-input.toml hashes match git show of mise.toml at that commit and S respectively. Recomputed `git diff 66b850b6 9890a960 -- mise.toml tests/test_completion/check.py | shasum -a 256` matches E input.diff `741b7b3ab4932ad0ba12b902b9546784d3813459aa0ada5807d65cbb9691c322`.
* F under T includes `checks.ib_ehv3s/verify-terminal-control.log` (base `57cf6c938e87e7ef684f5e778ac196d433db2296`, runner and gate 1, finished 18 expected 17), `terminal-control._9yr_r_i/{consumer,adapter}-debug.log` (both producers 0), `completion/design-{names,inventory}.log` (0) and `completion/terminal-replay-{before,after}.log` (both probes 0, working inputs on `f55ba254`, see revision headers). Cite the exact native command in the terminal design and replay script with before/after arguments. The same 18-test transcript rejected before the repair passes afterward, and V's `terminal-control.b7j7e2r0/adapter-debug.log` at 17 reverses from acceptance to refusal.

D/E execute actual task scripts via `/bin/sh -e -c` with controlled producers, one target changed, peers clean. Use `tests/test_completion/check.py:624 shell_variants,654 run_shell_case,708 ShellTaskBodies` for expectations. For all 45 invocations clean stays 0. Quoted, prefixed and cut reports change 0 → 1 malformed, success plus failure 0 → 1 contradiction, duplicate, other count and second failed report 0 → 1 found 2. Producer 37 with clean text already failed and still fails. Preserve independent forced-acceptance and canary controls. Record exact argv, cwd, status, combined bytes and refusal from the target events. For **each** prompt target cite quote, separate failure and second failed report independently. Receipt `counted` at mise.toml:3683 covers store 7, runhost CLI 8 and consumer 14. Turns `counted` at 3765 covers repair 8, frame 3 and runhost input 3, with native runhost 7 at 3784. Equal counts are distinct invocations.

## Drift and acceptance

I checked `git diff 744ef24 HEAD` on the readers and callers and `git diff 9890a960 HEAD -- mise.toml tests scripts` on the relevant paths. Shared verdict logic, document, workflow, cache, search and reconciliation unit decisions remain as audited. The terminal fixture shifted later test line numbers. Relative to S the mise hunks are outside the 17 task bodies. The standalone reader, harness and mode helpers match S. T's TUI registrations and independent fixture remain unchanged. Terminal replay staging changed in `dae51830`, separate from the unit reader. Task reconciliation process SQLite setup changed in `09edc57b`, separate from the launch assertions. The S scanner failure concerned the literal speed label at `tests/task_command/replay/latest_record.py:32`, now using check_modes.last(). The S conversion failure concerned the fourth datastep importer dynamic at `tests/workflow_convert/check.py:360`, now included with negative controls. Neither source edit retrospectively changes a failed result. Recheck these diffs and input hashes on the implementation base. Any changed decision without fresh matched evidence stays open. Do not infer a current runtime pass from unchanged predicates.

After appending, repeat the inventory probe, check all links and log locators and run this read-only comparison. Record complete output and exit for both in implementation evidence.

```sh
mise exec -- python -B - <<'PY'
import json, pathlib, subprocess
p = 'docs/migration/noko-open-findings.md'
base = subprocess.check_output(['git','show','c59582318bf4d5b5b4a73bf8ae551019adea82a1:'+p])
now = pathlib.Path(p).read_bytes()
assert now.startswith(base)
rows = [s for s in now[len(base):].decode().splitlines() if s.startswith('|')]
gaps = json.loads(pathlib.Path('../../project/.raven/completion/gap11.json').read_text())['gaps']
assert len(rows) == 13 and len(gaps) == 11
for row, gap in zip(rows[2:], gaps, strict=True):
    line = int(gap['what'].split('.')[0][1:])
    assert row.split('|')[1].strip() == gap['id']
    assert base.decode().splitlines()[line-1].split('|')[3].strip() == gap['id']
    assert f'[L{line}](#L{line})' in row
print('Original register preserved and eleven ordered findings linked')
PY
git diff --check
```

Reserve the sole slice gate for sealed verification. Keep inherited internal roots, private runner HOME and scratch, offline fixtures, no UI, live providers or credentials, modes from scripts/check_modes.py and Raven from vendor/raven via raven:checkout.

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/checks-run.json verify:check-modes
```

Require finished exit 0 and the complete log at the report's results entry, plus independent implementation review of the same commit. This gate checks mode policy only. Only the coordinator runs `--all` at integration. Full integrated acceptance and operation checks remain outside this reconciliation.

## Implementation evidence

The documentation append was prepared on approved design commit `701d2c645b6e62b957280dacea0e2f44dd433831`. No earlier implementation review or checks report was present at the start of this attempt. The complete baseline log is `.raven/completion/implementation-baseline.log`. The inventory probe exited 1 with eleven zeros and confirmed register blob `0181eda195f4db258e792d7eb19546c30ae56f95`, 135315 bytes and 512 lines.

The foreground read-only evidence comparison ran with `mise exec -- python -B` and exited 0. Complete log `.raven/completion/implementation-evidence.log`. It checked the accepted revisions, task exits and complete log files for V, T and S. It recomputed the C and E diff hashes and checked the D/E task input hashes, the case verdicts for all 45 shell targets, and the 21 individual prompt locators. The first comparison attempt exited 1 when resolving A through its original private scratch path. `.raven/completion/implementation-evidence-first.log` retains that output. The retry used the retained A/B logs named by the plan and matched their check-directory and log names to the original finished reports.

The compared V verdict readers and relevant callers match the current tree. The T adapter registrations and test fixture match, and the terminal-control diff is in replay staging. The task-reconciliation process fixture diff is in SQLite setup. All 17 parsed S shell task definitions match the current definitions. The standalone reader, shell harness and mode helpers also match S. The task-replay mode and conversion inventory diffs are recorded separately from the historical S results. The register preserves both historical exit-1 results and keeps current integrated conversion verification open.

The appended register passed the inventory, ordered-row and byte-prefix comparisons plus `git diff --check` with exit 0 in `.raven/completion/implementation-register.log`. These are documentation checks. The current sealed `verify:check-modes` result and independent implementation review remain with the verification workflow.
