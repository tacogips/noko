# SYS-R163 — Darwin terminal adapter inventory

Design for independent review. Base `57cf6c938e87e7ef684f5e778ac196d433db2296`, clean at reproduction. Only this document changes at design time.

## Diagnosis and evidence before edits

The check is stale. The product passed the unfiltered native run. The previous independent approval in `../r1-p4audit-verdicts/.raven/completion/{accepted,checks,implementation-review}.json` covers `744ef24aa04844b611aa740836e4fc4a27de5a9b`. Under `../../raven/r1-p4audit-verdicts-68bef6098dc5d6da/`, `checks.qscs_h4h/verify-terminal-control.log` records exit 0 with 8/17, 19 witnesses, 16 seeds, five mutant refusals and 16 PTY cases. Its raw adapter log is `terminal-control.b7j7e2r0/adapter-debug.log` (exit 0). This is historical evidence only. The prediction in `../../project/.raven/completion/gap11.json` at SYS-R163 is now reproduced.

Compare `git grep -n -A1 '@(test)' REF -- odin/tui` at the seal and base, and `git diff 744ef24 HEAD -- odin/tui/'*test.odin'`. The following are the sealed names, each prefixed by `tui.`, still present exactly once. Lines are procedure lines in `odin/tui/control_darwin_test.odin` at both revisions except the last row in `odin/tui/desk_darwin_test.odin`.

```
 43 split_reply_is_assembled
 89 late_and_mismatched_replies_change_nothing
126 malformed_cancel_reply_is_unknown_and_latched
152 closed_reply_pipe_is_a_lost_worker
171 broken_pipes_are_errors
188 allocation_failure_precedes_the_terminal
240 worker_inherits_only_the_protocol
275 refused_spawn_releases_everything
287 partial_setup_failure_releases_everything
317 pipe_ends_on_protocol_targets_are_remapped
355 broken_send_to_a_launched_worker_is_an_error
372 short_reply_from_a_launched_worker_is_lost_and_reaped
397 stalled_worker_is_killed_and_reaped
410 lost_ownership_is_a_cleanup_error
420 statistics_fit_their_buffers
443 selection_parser_is_exact
272→274 an_answer_is_sent_only_when_its_child_ends_well
```

Commit `0755c4e6c1dea4d62197ef725bbc8a40734bc4cb` added the sole extra registration at `odin/tui/desk_darwin_test.odin:406–407`, `tui.desk_refresh_fences_live_answers`. It exercises refresh while an answer child is stopped, also explicitly selected in `tests/tui_topics/check.py:38`. Helper edits add no other registration. The whole package now contains 16 control and two desk tests. Neither fixed expectation followed this addition. The scripted child uses its own 17 at `tests/verdicts_test.py:302,316` so it can agree with the obsolete gate without ever observing the package.

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/design-baseline.json verify:terminal-control
```

Runner and task exited 1. Complete report `.raven/completion/design-baseline.json`, shared builds exit 0 in `.raven/checks.ib_ehv3s/builds.log`, task log `.raven/checks.ib_ehv3s/verify-terminal-control.log`. Under `.raven/terminal-control._9yr_r_i/`, `consumer-debug.log` recorded 8 in 10.619ms and `adapter-debug.log` recorded 18 in 204.513ms, both successful with exit 0. The latter has SHA-256 `295623e80dccf0cc1d6e53abeb0f5684b4f0b748da662a614729067556198942`. At `tests/terminal_control/check.py:85–92,144` the gate runs each entire package. Lines 78–81 correctly refuse the second log with `terminal control: adapter-debug: finished 18 tests, expected 17` and its path. The private probe and false bound had their expected failures. Execution stopped before Quint, replay, mutants and PTYs.

For per-name evidence the single supplementary native probe used the same checked mode from `check_modes.select(("-debug","-o:speed"))` with state logging added. Run inside `mise exec -- python -B` with a private HOME and TMPDIR/TMP/TEMP under a temporary run directory from `scripts/odin_paths.py`, release unset.

```sh
odin test odin/tui -vet -debug -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_LOG_STATE_CHANGES=true -out:.raven/completion/design-names
```

Exit 0, complete `.raven/completion/design-names.log`. The inventory comparison (exit 0, `.raven/completion/design-inventory.log`) sorted the procedure names and the runner's `changed state to Successful.` names with multiplicity. All 18 were distinct and exactly the prior 17 plus the new name. On complete raw logs decoded as UTF-8, `scripts.test_completion.problem(text, expected, 0)` returned None for consumer 8. The current adapter failed at 17 and passed at 18. The sealed adapter passed at 17 and returned `finished 17 tests, expected 18` at 18. These are parser decisions with explicit inputs, not a post-change gate result.

## Change after independent design approval

The invariant is per invocation. Each unfiltered suite must exit zero and emit exactly one complete successful runner report for its independently fixed size, with no failed row, negative result or memory fault. Both invocations must pass. A complete but stale success and a quoted current success fail for different reasons. The historical count is justified by membership at the seal. Only the demonstrated strict addition justifies changing it.

1. In `tests/terminal_control/check.py:28` change only `ADAPTER_TESTS = 17` to literal 18. Keep consumer 8, ordering, full package paths, flags and `run_logged` unchanged. No selection, count discovery, ranges or acceptance of either size.
2. In `tests/verdicts_test.py:302` independently set the terminal table to consumer-debug 8 and adapter-debug 18. Do not import the gate count. With the fixture change alone, the clean adapter row must fail against the old gate. With both changes it must pass. Retain all `unit_evidence` rows and document-host cases. Add explicit terminal adapter rows for `passing(17)` at status 0 (exact reason `finished 17 tests, expected 18`) and the old quoted `passing(17).rstrip()` surrounded by double quotes plus LF at status 0 (malformed report, not count mismatch). Keep that quote case literal in size even after future inventory changes.
3. Exercise the real terminal `run_units` and `run_logged` through the existing scripted child at lines 309–338. For **each** current label separately, supply the other label's own clean status-zero result. Use a fresh directory per case. Assert both labels in order on clean runs, the clean consumer log before an adapter refusal, and only the consumer invocation on its own refusal (fail fast). Do not require a second child to run after a failure. Check exact bytes of each produced log before cleanup, including on error.

For the following existing rows strengthen the terminal assertions with independently specified diagnostics. Let C be `passing(n)`, R its line without LF and L the full path to `<label>.log`. Use both n = 8 and n = 18. At exit zero require exact SystemExit text `terminal control: <label>: <reason>, log <L>` using the following reasons, including the two historical cases above. Never use the parser under test to generate expectations.

| Single changed input | Expected decision or reason |
| --- | --- |
| C | accept |
| double-quoted R plus LF | `not a successful runner report: ` followed by Python repr of the quoted line |
| C split before ` in ` (first part only) | same prefix followed by repr of the fragment |
| C followed by `1 test failed.\n` | `the report contradicts itself` |
| C twice | `expected one runner report, found 2` |

For C with exit 1 check the earlier status refusal exactly, `terminal control: <label> exit 1, log <L>\n<C>`. Keep signal, missing status, timeout propagation, ANSI, malformed, memory and all other controls. A failure on a peer, an unrelated exception or a timeout cannot serve as a rejection witness. The malformed cases already refused by the old parser are preservation controls. The false refusal of clean 18 and acceptance of stale 17 are the red-to-green regressions.

## Verification and review

Keep the baseline logs outside tracked fixtures. During implementation replay the two original adapter logs in turn via the terminal scripted child with their actual zero statuses and the original clean consumer. Use the real gate constant, compare retained bytes, and record acceptance of the exact previously refused transcript and precise rejection of the sealed one. Run this as a local evidence probe without adding any dependency on local logs to CI. If source inputs drift, re-establish the affected evidence before changing expectations. Record revision, commands, inputs, decisions, final exits and complete log paths in the implementation evidence.

Use a focused precommit probe, then one batch at sealed verification only.

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:verdicts
# Sealed commit, verify stage
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:terminal-control verify:verdicts verify:tui-topics verify:check-modes verify:safety
```

Preserve the runner's private HOME and scratch, offline fixtures, no UI, credentials or live providers, vendor/raven via raven:checkout and checked modes only. Require all gate exits zero with complete logs. Retain dependency boundaries, public and private probes, constant checks, Lean bound and false 3699 control, Quint model and safe run, 19 witnesses, 16 seeded traces, clean replay of 35, all five precise first-mismatch mutants and 16 headless PTY cases per mode. Preserve all topic selectors and independent gates. No Odin, parser, dependency, proof or workflow changes. Only the coordinator runs `--all` at integration. Independent design review precedes implementation and independent implementation review covers the verified commit. Any missing evidence, unrelated failure or timeout leaves the case open.
