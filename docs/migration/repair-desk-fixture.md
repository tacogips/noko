# Isolate the desk owner fixture

Design for `5f3f9e4d9058f2664d64b34dec565f7bbaceb88a` on Darwin. Only the two test files below need implementation changes.

## Reproduction and diagnosis

Both failures are in test registration and setup. Neither provides evidence for changing product behavior.

| Gate | Call site | Earlier complete command log under the supplied sibling `r1-retained-catalog-launch/.raven/` |
| --- | --- | --- |
| `verify:catalog-admission` | `mise.toml:1229–1235` | `run.b2178d3367d356f7/admission-cmd-none.log` |
| `verify:graphql-catalog-roots` | `mise.toml:5248–5254` | `run.dd22b47d81d590a6/roots-cmd-none.log` |

Each log finishes 604 tests with one failure, `main.desk_questions_leave_the_owner_to_a_local_answer`. Those summaries are historical observations. They do not establish current gate exits. The current source inventory using the declaration rule in `tests/catalog_admission/test_count.py:35–48` has 598 distinct names. Never pin either total.

Both calls use `tests/catalog_admission/counted.sh:15–31` to run the entire command package with private key scratch and a read barrier. Neither prepares parked runs. The unconditional test in `odin/cmd/noko/tui_desk_darwin_test.odin:12–16` requires a nonempty `NOKO_TUI_OWNER_FIXTURE` equal to HOME before touching a report. Only `tests/tui_topics/pty_check.py:449–458` prepares that home and passes it to the child. The assertion fails before any desk operation. Removing the declaration with a conditional would still leave the source scanner counting it and break the finished-count equality at `test_count.py:67–73`.

Current focused evidence, with complete logs relative to this checkout:

* `.raven/desk-baseline.hyvnw5ac/probe.log`, exit 1 during compilation, missing prepared HTTP TLS sources. No test ran.
* `.raven/desk-baseline.bwg7np07/probe.log`, TLS and Hako SQLite preparation each exited 0, then the focused host test exited 1. One Running and one Failed state for the exact owner name, one failed test, line 16 HOME equality diagnostic. The log includes the compiler argument vector. This reproduces the common failure independently of earlier package totals.

## Invariant and implementation

An outstanding local answer owns its entire run across revisions. Other runs stay visible. Once the answer leaves, that run can be inspected again. See `odin/tui/desk_darwin.odin:36–45` for ID matching, `odin/cmd/noko/tui_desk_darwin.odin:349–354,368–385` for clearing the previous report and passing the pending bit, and `odin/cmd/noko/default_session_darwin.odin:142–156` for exclusion of local answers from status acquisition. Keep one registered test in both modes. Every invocation exercises the real pending decision. The mandatory fixture build additionally exercises the host and private stores.

1. In `odin/cmd/noko/tui_desk_darwin_test.odin`, keep the Darwin test directives, exact name and single plain `@(test)`. Start with a self-contained test of `tui.desk_answer_pending`. Check successful construction of subject 1 at max stamp, neither ID pending initially, only 1 pending with that subject installed, still only 1 after replacing it with a valid different stamp, and neither pending after clearing it. Assert an unequal ID sharing a prefix (10) also stays clear. Use local values only. This tests the actual predicate used by the host even in an ordinary unfiltered run.
2. In that same procedure use `when #config(NOKO_TUI_OWNER_TEST, false)` to call a file-private fixture helper with the test handle. Keep the helper definition unconditional so the existing virtual memory, OS and host imports have real uses under default vet. Move lines 15–54 intact into it. Keep the nonempty equality assertion first, before any store access, with an explicit unique failure diagnostic such as `desk owner fixture must match private HOME`. Never fall back to HOME or branch to success on missing context. Default builds never consult the fixture variable. Keep allocation checks, ownership, arena and report cleanup unchanged. Emit one exact completion line from Odin only after the last assertion in the helper, e.g. `desk owner fixture assertions completed` via `fmt.eprintln`. The runner verdict remains independently required.
3. In `tests/tui_topics/check.py:192–224`, add `-define:NOKO_TUI_OWNER_TEST=true` exclusively to `owner-test-build`. Preserve vet, mode selection, memory checks, single thread, state logging, original selection and clean controls. Reuse this binary for all three fixture runs. After creating the private desk home, call `native_tests.failed_controls(OWNER_TESTS[0])` and use `execute` with separate logs, TEST_LIMIT and the exact singleton runtime selector for each refusal. Use the existing minimal private environment first with the key absent, then with the key pointing to a different fresh 0700 directory under private scratch. Require `judged` with `native_tests.failed_only` for the owner name, the specific guard diagnostic and no completion line for each. This requires exit 1, one failed state and one failed summary. A build failure, crash, unrelated assertion or unknown selector cannot satisfy it.
4. Keep the seeded `cli-owner` subprocess and `native_tests.clean` unchanged. Additionally require exactly one whole completion line in its captured output. Dropping the define would make the refusals succeed and lose the positive witness. An early successful return after the guard would lose the witness even with the right name and count. Never synthesize a runner state or marker in Python.

The positive run retains both parked runs, unsafe 3 and absent 4. Preserve the false/true/false refresh sequence, eligible order 2 then 1, exclusion and restoration of 1, revision difference, empty ended set, report kinds, unreadable rows and untouched code length. Preserve `pty_check.py:460–483` checks of busy_acquire under the external lock and denied after release, exact outputs and unchanged store and launches. Keep all PTY, consumer, model, replay, proof and mutation checks. No changes to either catalog suite, shared verdicts, dependencies or product files.

## Verification

Leave ODIN_CHECK_RELEASE unset. Use inherited internal roots. Resolve the build root with `mise exec -- python -B scripts/odin_paths.py` before changing HOME, create a private run directory under it and set TMPDIR, TMP and TEMP there. Use a fresh private HOME and keys directory, no fixture key, no UI or providers. Keep binaries and complete logs under .raven. Clean only the private run on exit.

For the focused before/after command below, run inside `mise exec` with mode from `scripts/check_modes.py` via `check_modes.tool()`, keys and output paths freshly allocated as above. Use `odin check` alone for ordinary static diagnostics. The targeted execution is needed because regular check omits test-only files.

```sh
odin test odin/cmd/noko -vet -vet-packages:main "$mode" \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 \
  -custom-attribute:raven_checked,raven_wrap -define:SERVICEKEY_TEST_ROOT="$keys" \
  -define:WORKBOARD_READ_BARRIER=true -define:ODIN_TEST_LOG_STATE_CHANGES=true \
  -define:ODIN_TEST_NAMES=main.desk_questions_leave_the_owner_to_a_local_answer -out:"$out"
```

After repair require exit 0 and `tests/native_tests.py` clean verdict for exactly that one name without a fixture marker. Before repair this command fails as recorded above. Both unfiltered suites must independently finish every declared test successfully. The dedicated gate must show both exact refusals and the seeded success with its completion line. Preserve each final status and complete log path. An incomplete log leaves the result open.

Run the full slice once on the sealed commit through the coordinator's verify step:

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:tui-topics verify:catalog-admission verify:graphql-catalog-roots verify:safety verify:check-modes
```

Integration owns the repository-wide run. No sealed result is claimed here.
