# Whole Odin reports in 17 shell tasks

Design for 4894787237206f9903a016015d381aeb381cc778. All three findings remain open pending implementation, independent review and sealed verification. Only this document changes at design time. The implementation changes only the listed decisions in `mise.toml` and the offline harness in `tests/test_completion/check.py`.

## Reproduced failures and scope

I reused the matching predicate baseline from `../../project/.raven/completion/gap11.json` (A). The complete log is
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r1-p4audit-verdicts-68bef6098dc5d6da/verdict-design.fSUWc0U9/checks.hxrh3i9f/verify-probe.log`.
Its parent directory's parent contains `probe.py` and `report.json`. The focused runner recorded verify:probe exit 0, finished, through the final “end” marker. This was a scratch observation of source 82a4c62f47fbb322c977cb970f506fc4c85f559b. The scratch report itself records dirty b3130eb6. The probe ran each extracted predicate as `/bin/sh -ec "$cmd"` with count, stripped out or a log file. `git diff 82a4c62f HEAD -- mise.toml` shows only the Raven setup hunk above these tasks, shifting lines by four. The predicates and inputs match. I checked A5–49 for all 45 zero vectors.

In order, clean, note-prefixed, double-quoted, cut after the noun, clean plus a separate “1 test failed.” and clean plus a second successful two-test report all returned grep **0** at producer status zero. The final report was identical to the first only for count two. A establishes predicate failures only. It did not exercise complete task bodies or a second failed report. The earlier seal 744ef24aa04844b611aa740836e4fc4a27de5a9b explicitly excluded these tasks in `../r1-p4audit-verdicts/.raven/completion/checks.json` under outOfScope. Its approvals and clean runs do not transfer. The reader and isolated tests match that seal.

**REQ-system-11** covers A5–42. The shell checks at these lines search for a substring of the expected count. Even a fragment satisfies that condition. The two optional plural suffixes also accept an invalid singular form. The pure storage verdict already uses a separate check. No producer defect or count change follows from these synthetic transcripts.

| A | verify task suffix | mise.toml grep line(s) | ordered selection and expected count |
|---|---|---|---|
|5–9|connector-base|2191, 2198|secret 3, registry 2, transport 7, auth 6, canceller 1|
|10–12|google-auth|2240|google 11, registry 2, auth 6|
|13–14|gdocs-read|2270|googledocs 26, registry 2|
|15–16|gdocs-write|2303|googledocs 26, registry 2|
|17|web-fetch|2332|web 16|
|18–23|package-github|2517|pkgregistry 4, pkgarchive 9, pkgstore 5, pkgstore/local 5, connectors/github 3, connectors/registry 2|
|24|s3-live|2544|connectors/s3 16|
|25–26|apple-read|2631|apple 28, registry 2|
|27–28|apple-write|2655|apple 28, registry 2|
|29–31|notion-read|2683|notion 28, registry 2, transport 7|
|32–35|notion-write|2712, 2718|notion 28, registry 2, transport 7, main.notion_wipes_its_token_storage_before_it_reports 1|
|36–37|calendar|2749|calendar 10, registry 2|
|38–39|gmail-read|2778|gmail 62, gmailcli 7|
|40–41|gmail-write|2819|gmailwrite 31, gmailcli 7|
|42|storage-soko|3234|storagecli 23|

**ENG-R082** and **REQ-engine-17** concern the same prompt checks. The former accepts a quoted line because grep ignores surrounding text. The latter accepts a success followed by a failure because any matching line suffices regardless of the rest of the file. Both are check defects. Below, Q is a quoted whole success, F is success followed by a standalone failure, and D adds a second complete failed report to clean success. Entries show observed A grep exit → required task exit and reason class. D needs fresh before and after evidence for every row.

| A | task and selection | call / grep | Q | F | D required before → after |
|---|---|---|---|---|---|
|43|prompt-receipt store 7|3542 / 3537|0 → 1 malformed|0 → 1 contradiction|0 → 1 two|
|44|prompt-receipt runhost CLI 8|3543 / 3537|0 → 1 malformed|0 → 1 contradiction|0 → 1 two|
|45|prompt-receipt consumer 14|3544 / 3537|0 → 1 malformed|0 → 1 contradiction|0 → 1 two|
|46|prompt-turns repair 8|3615 / 3612|0 → 1 malformed|0 → 1 contradiction|0 → 1 two|
|47|prompt-turns frame 3|3616 / 3612|0 → 1 malformed|0 → 1 contradiction|0 → 1 two|
|48|prompt-turns runhost input 3|3619 / 3612|0 → 1 malformed|0 → 1 contradiction|0 → 1 two|
|49|prompt-turns native runhost 7|3623 / 3625|0 → 1 malformed|0 → 1 contradiction|0 → 1 two|

## Invariant and change

For each selection separately, require producer exit zero **and** acceptance of its entire combined stream by `scripts/test_completion.py:25–59`. Exactly one report mention must form a whole successful runner line with canonical expected digits, matching noun and success wording, valid duration and no memory or contradictory evidence anywhere. The existing reader owns normalization and diagnostics. All selections and all other task predicates must succeed. A clean peer cannot supply missing evidence.

Resolve `reader="$(pwd -P)/scripts/test_completion.py"` once at task root before any fixture cd (reuse an existing absolute root where available). In the first table replace the out assignment, echo and count grep together. Allocate a fresh file with `mktemp "$RAVEN_RUN_DIR/unit.XXXXXXXX"` per invocation outside the producer fixture. This handles nested package paths and equal counts. Use the existing receipt and turns log paths unchanged in the second table. Keep the original producer command, arguments, environment and working directory. For a fixture retain the grouped `(cd "$fixture" && ...)` so failed cd also fails closed. Apply this sequence inline at each site, including inside both counted functions. Here PRODUCER stands for that unchanged command or group and N for the original count variable or literal.

```sh
status=0
PRODUCER >"$log" 2>&1 || status=$?
cat "$log" || exit 1
decision=0
python3 -B "$reader" "$N" "$status" <"$log" || decision=$?
if [ "$status" -ne 0 ] || [ "$decision" -ne 0 ]; then
  echo "failed, complete log $log" >&2
  exit 1
fi
```

Keep creation failures fatal. No command substitution for output, echo reconstruction, filter, pipeline or negation before status capture. Explicit exit handles functions even when errexit is suppressed. Keep fixture subshells as required commands under sh -e and propagate their failures immediately, including failed cd. Leave logs in the private run directory for the run lifecycle and display them into the persistent runner log. Preserve receipt canary seed and scan at 3546–49, the turns CLI scenario grep, storage 30 and 2, every build flag, test name, mode loop, dependency, proof, vector comparison, witness, replay, mutant and other assertion. No reader, product, pin or inventory edit.

## Regression and evidence

Keep `tests/test_completion/check.py:90–135` and every existing test. Those cases call the CLI directly and pass even with broken wiring. Extend the task machinery at 138–191 with a separate full-body matrix. Use the same driver on the unedited base first and on the candidate. In a scratch probe stage the new test harness against the original TOML, then the edited TOML. Keep the permanent test on current TOML with strict expectations, independent of git history. The baseline observation mode belongs only in scratch. Record raw outcomes before checking expectations so the old misses are visible.

* Parse each actual run string with tomllib and execute it unmodified with /bin/sh -e -c in a fresh private tree. Copy the real modes script and standalone reader. Set private HOME, TMPDIR/TMP/TEMP and absolute RAVEN_RUN_DIR. Whitelist PATH and environment. Double external commands only in the test tree. Record calls, fail unknown operations distinctly and require no unexpected diagnostics. Stub the nested storage invocation at 3226 explicitly to avoid recursion. Supply clean 30 and 2 peers through the real reader and a local stub for the S3 script. Never invoke real drivers or providers.
* Stage the source files scanned by shell predicates, including proof files, prompt imports and vector templates. Let grep, sed, cmp and counts run. Supply known dependency outputs, fake Raven that refuses the mutated proof only where required, fake mise where pointing to local fake Lean, and matching deterministic Lean and Odin vector output (352 Gmail write lines, 280 and 3466 prompt V rows). Provide the expected turns CLI scenario summary. Fake builds must create the called executables, especially the Notion test binary. Stub unrelated Python checks by exact dispatch, keeping the completion interpreter real. These doubles prove shell routing only.
* Assert the ordered producer argv, cwd, fixture environment, output path, mode, vet, fatal memory and single thread flags against independent expectations. Check the Notion build and runtime -tests: selector separately. Pin complete prompt name lists from the base and distinguish unfiltered consumer, frame/input, both host selections and both five-test packages by path and argv. Match SHELL_SELECTIONS by task and invocation identity. Reject missing, repeated or unexpected calls. Require a clean full traversal and terminal command per task, then the exact reached prefix through the target on refusal. Keep all peers clean.
* Emit unique ordered stdout and stderr markers bracketing each report with extra trailing newlines. Record producer bytes and exit independently. Have the python3 shim record exact reader path, argv, stdin bytes and exit while forwarding to the real standalone script via sys.executable -B. Assert one matching invocation per reached target, byte equality including trailing whitespace, displayed output and retained log contents before scratch cleanup. Apply byte-exact log and display assertions to the new wiring. For old echo sites check the displayed markers and report allowing the known trailing newline loss. Account separately for existing storage peers. Require no target reader on the old body. A separate forced-accept shim control with producer exit 37 must still fail the new task. Verify the receipt canary still rejects a seeded otherwise clean log.
* For **each** of 45 targets use the correctly inflected clean report at status 0 (both tasks exit 0), then independently quote it, prefix with note, cut after the noun, append “1 test failed.” on its own line, repeat the identical report, append a different successful count, and append “Finished 2 tests in 1ms. All tests failed.”. Each malformed status-zero case must reach the target and exit 0 before, then fail the strict regression on old wiring and pass it after repair with reader and task exit 1. Assert stderr from the real reader with prefix `test-completion:` and respectively `not a successful runner report:` plus the offending line for the first three, `the report contradicts itself` for F, and `expected one runner report, found 2` for all double reports. Record Q, F and D independently for every prompt row. Clean bytes with producer exit 37 must fail both bodies and yield `exit status 37` from the new reader. Setup failures, usage errors, missing evidence and timeouts never count.

## Execution and review

Use inherited internal roots, resolve `root=$(mise exec -- python -B scripts/odin_paths.py)` before changing HOME, create a private run via `mktemp -d "$root/run.XXXXXXXX"`, isolate HOME and all temp variables, clean only that run on exit and retain reports and complete logs under .raven. Leave ODIN_CHECK_RELEASE unset. Use scripts/check_modes.py and its shell equivalent, offline fixtures, no credentials or UI. Keep vendor/raven and raven:checkout provenance. Use odin check for any vet-only need.

For focused old/new observations use a scratch-only verify:probe task running the matrix in the staged tree via `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/probe.json verify:probe` with distinct retained reports per input. No probe task in tracked TOML. Record source revision, staged diff and inputs, exact commands, per-case argv, stream, diagnostic, observed exits, runner final status and complete log paths. Wait for each runner to finish.

After independent design review, implementation and upstream final-verdict-terminal repair, recheck the integrated inputs. The verify stage runs the following batch once on the sealed commit with real tasks independent of the doubles. Both storage-soko and specialist-serve invoke the harness. Require all 44 assigned results and dependency gates with finished reports and complete logs, then independent implementation review of that same commit. No duplicate full precommit batch. Only the integration coordinator runs --all.

```sh
mise exec -- python -B scripts/migration/run_checks.py --report .raven/completion/checks-run.json \
  verify:safety verify:check-modes verify:verdicts verify:documents-host verify:terminal-control \
  verify:task-reconcile verify:workflow-draft verify:web-editor verify:web-bootstrap \
  verify:definition-edits verify:definition-history verify:workflow-description \
  verify:workflow-definition-cli verify:workflow-register verify:workflow-convert verify:workflow-copy \
  verify:anydoc verify:cache-maintenance verify:search-index verify:retrieval verify:known-faults-runtime \
  verify:voice-input-lifecycle verify:gc-delete verify:graphql-diff verify:sandbox-run verify:specialist-serve \
  verify:storage-soko verify:connector-base verify:google-auth verify:gdocs-read verify:gdocs-write \
  verify:web-fetch verify:package-github verify:s3-live verify:apple-read verify:apple-write \
  verify:notion-read verify:notion-write verify:calendar verify:gmail-read verify:gmail-write \
  verify:prompt-receipt verify:prompt-turns verify:parallel-checks
```
