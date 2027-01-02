# Reject schedule cancellation previews at parse time

## Decision and parent evidence

The slice resolves E3 in docs/migration/parity-cli.md:111. The offline leaf has no cancellation preview. Refuse either explicit preview flag on cancel as usage 2. A request to avoid writes must never authorize a pause, even when the target happens to be paused or missing. This decision concerns command arguments only. The stored read_only field keeps its existing meaning.

Clean parent d3d27e5a873506388fee37f45a2c9943a89260d1, ODIN_CHECK_RELEASE unset. The foreground build command was

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/retained-schedule-preview-design.json build:noko-check
```

Runner exit 0, build only, zero checks. Complete build log at .raven/checks.s163elnf/builds.log, report at the path above. The focused offline probe exited 0 after recording observations in .raven/completion/retained-schedule-preview-probe.log. These paths are relative to the checkout. No candidate gate has run.

Reproduce with .raven/check/noko events schedules followed by each suffix below. Use separate private 0700 roots selected by NOKO_EVENTS_OFFLINE_ROOT, with 0600 events.json containing `{"sources":[{"kind":"cron","id":"a","schedule":"0 * * * * *"}],"rules":[]}`. Use an isolated HOME and temp directory. The log records each child exit and both streams.

| Suffix | Parent observation | Required |
| --- | --- | --- |
| cancel a --dry-run, --read-only cancel a | Each exited 0, printed a paused row and inserted `,"paused":true`. Fresh inspect a confirmed both writes. | 2, unchanged active source |
| cancel FLAG a after that pause | 0, paused row | 2, unchanged paused source |
| cancel missing FLAG | 1, schedule not found | 2 before lookup |
| cancel a FLAG with root unset | 1, root configuration error | 2 before root resolution |
| cancel --help | 0, both flags advertised without restriction | 0, explicit restriction |
| cancel a FLAG=false | 2, unknown option naming the flag | Preserve |

FLAG stands for each bare flag. Every usage refusal has empty stdout.

## Cause and change

* Product defect in odin/cmd/noko/events_schedules_darwin.odin:105–134,162–180. The scanner consumes both bare flags with a bare continue. No evidence survives until verb resolution. Consequently schedules_main:264–285 sees an ordinary successful cancel, reads the environment and clock and calls eventschedulefile.cancel. odin/eventschedulefile/store_darwin.odin:552–625 correctly opens and locks the directory, looks up the target, confirms durability for an existing pause or replaces the file for an active row. This explains all four incorrect execution outcomes. Refusing in the file layer would still expose root errors, contention or lookup results.
* Product documentation defect at SCH_HELP:24–26. Remove both names from the unrestricted ignored list. Add a separate line reading `  --dry-run and --read-only have no effect on list or inspect and are unsupported for cancel.` Keep usage, other options, root guidance and parent help intact.
* Coverage gap in tests/event_schedules/check.py:131–135,143–169,225–231,258–274. The ignored flags are exercised together on list, help checks only its prefix and the persistence checks use ordinary cancels. These expectations are correct. Add the missing intersection without replacing any checks.

In sch_parse add one local `preview := false` before the loop. Set it true in the existing bare read-only/dry-run case before continuing. Never clear it. Keep the equals branch, option values, duplicate checks and syntax errors intact. After the existing help return, verb switch and arity validation, immediately before cmd.id assignment, use `if cmd.op == .Cancel && preview { return sch_error(2, "events schedules cancel does not support --dry-run or --read-only") }`. Include the existing single newline from sch_error. No arguments or paths in this diagnostic. Invalid syntax still wins over help where it does today. Valid help wins over semantic rejection.

This respects ODIN-PACKAGES.md:3–10 and the exact leaf dispatch in odin/cmd/noko/events_darwin.odin:453. No shared scanner, emit, serve, package, dependency, result or storage changes. The boolean and literal require no new allocation, retained argv, thread, callback, descriptor or cleanup. Error status is independent of diagnostic write success. The early return at lines 266–268 precedes even SIGPIPE setup, help output, getenv, time, locking and all fallible file and render allocations. Keep existing owners, failure handling, defers and committed-output-loss diagnostic at 286–295.

## Invariant and independent evidence

For every syntactically scanned prefix the bit equals existence of a bare preview option token in that prefix. Initially false, the two cases set true, and every other successful step preserves it. A value containing flag text is not an option. Thus insertion anywhere among complete arguments and repetition cannot hide intent. On valid non-help cancel, successful parse implies absence of both flags. With either present the only result is usage, zero root requests, zero lock attempts, zero temporary files and the identical tree. Help also dispatches zero times. Plain cancel retains the validated unique-cron pause, idempotent retry and missing-target refusal.

Keep the existing calendar, cancel and storage proofs, Quint runs, native inventories, replays and mutants intact. They start downstream of argument admission. Extend coverage locally through tests/event_schedules/check.py, which odin/eventschedules/check.py invokes with the real executable in the CLI fixture stage. Run the following once per gate, failing on any missing tool, nonzero status, missing vector, unexpected trace or timeout. Keep all generated outputs and full stage logs in private Raven scratch and print paths and exits into the enclosing log.

* Add tests/event_schedules/Preview.lean. Define a fold over classified tokens and prove by induction for arbitrary prefixes and initial bits that the result equals initial intent OR membership of either bare flag. Define admission with syntax, help, operation and arity precedence, with distinct usage, help, read and cancel outcomes. Prove flagged valid cancellation yields usage and unchanged state for arbitrary store and downstream transition, with an empty dispatch trace. Prove help bypass, read compatibility and unflagged cancel delegation. Compose with EventSchedules.cancel_refuses, cancel_update and pause_twice by appending the extension to an unchanged copy of odin/eventschedules/proofs/Schedules.lean in scratch after its namespace closes. Run Lean on that combined file, reject proof escapes including sorry, admit, axiom and native_decide. This proves abstract admission and composition. Native tests establish scanner classification and IO behavior.
* Add tests/event_schedules/preview.qnt and replay from check.py or a sibling preview.py. Model a short sequence of invocations over two active cron rows, a paused row and a missing ID. Record init and every operation, flag placement, target, root availability, expected exit, output class and resulting pause set. Derive intent independently from the input sequence. Check that flagged cancellation never dispatches or alters state, help is inert, and only a successful plain cancel can add its selected ID. Use the existing gate's Raven Quint check, quint test named runs with Rust backend, seed 12345 and --out-itf, and quint run with the invariant, bounded steps and fixed seed. Require named traces for both individual refusals, unavailable root, help, reads, plain cancel, retry and missing. Decode ITF strictly, check initial state, run each step against the supplied production binary using only decoded inputs, and compare actual streams, status and reopened state after each step. Observe dispatch cuts separately below. Keep a minimized failing active-row sequence under tests/event_schedules as a deterministic regression, replayed on parent and candidate. Retain generated traces and seeds under .raven.

## CLI discriminator and controls

Extend the existing check_modes.given loop using fixture, schedules, timed and row. Keep argv arrays, bounded foreground children, private HOME/XDG/temp paths and no inherited credentials. Use fresh fixtures for independent failures. Include a second active row, an already paused row, unrelated fields, rules and a nested sentinel. Use stable source bytes with an explicit false on the selected row.

1. Cross active, paused, missing ID, unset root, absent directory, invalid private configuration and externally locked valid root with each flag before cancel, between cancel and ID and after ID. Include both orders of the pair, split placements, repeated copies of each and interleaving with valid output options. Require exactly (2, empty stdout, proposed diagnostic plus newline). For each flag at each position also test empty assignment (invalid option) and nonempty assignments including true and false (unknown option --NAME), all usage 2 with no stdout. Include a malformed arity case, a bad output value and a value such as --file=--dry-run to preserve token boundaries.
2. Compare recursive lstat snapshots before and immediately after each refusal, including existence, all names, types, permissions, identities, sizes, modification/change times, symlink targets and regular-file bytes, excluding access times. Cover the fixture parent, HOME and temp area, including absence of an absent root. Arm Darwin kqueue vnode write/rename/delete watches on existing fixture directories and configuration before invoking, drain immediately after exit, and require no events. Calibrate on a separate create/unlink pair so transient temp files cannot disappear unnoticed. Close all descriptors in finally blocks. Keep evidence logs outside watched paths.
3. Directory flock leaves no file. Hold LOCK_EX on a separate descriptor throughout locked cases and require ordinary cancel to report busy on the same fixture. Unset root discriminates rejection after root validation. Neither snapshots nor a busy test alone proves no getenv or lock attempt. Also enforce the production ordering in the fixture gate by checking the scoped sch_parse refusal and schedules_main immediate parse-error return precede the first root access and any storage call, with no root or storage call in the parser. Review the actual call graph independently. Keep the real runtime assertions even if this structural guard passes.
4. Require exact revised help with each flag and both around cancel --help, including missing ID and unavailable root, success with empty stderr and untouched tree. Retain bogus help and near misses. Exercise both flags alone, together and repeated on list and inspect with existing timed projections. Reopen after refusals to see both active rows still live, paused unchanged and missing still absent. Then make one plain cancel and compare exact bytes with only the target false changed to true. Reopen via new inspect/list processes and compare all rows. Plain paused retry returns 0 with the paused row and identical bytes. Plain missing returns 1, empty stdout and `schedule not found\n`. Keep contention, configured read_only, lossless patch and broken-pipe checks. Assert the full committed-write failure line and reopen the committed row.
5. Before product edits run the new discriminator against the parent executable, requiring the specific active-row failure for each flag. For negative controls independently drop each flag's assignment while still consuming it, then separately move rejection after the unset-root branch and after the cancel call. Require successful compilation and the intended mismatches (active write, root error, committed change despite usage respectively). Exercise these with the focused runner below on transient source variants, restoring exact candidate bytes in finally and verifying hashes and git diff before sealing. Require every replacement to match once. A build error, unrelated failure, timeout or structural check alone cannot kill a mutant. Accumulate failures so the behavioral evidence is visible. Preserve all pre-existing mutation controls.

## Execution and review

Only this design, odin/cmd/noko/events_schedules_darwin.odin and the named additions under tests/event_schedules/ are in scope. Obtain independent design review before implementation. Resolve scratch with scripts/odin_paths.py before changing HOME, isolate each product run, keep ODIN_CHECK_RELEASE unset and take modes from scripts/check_modes.py. Use odin check alone for any additional type/vet probe with nil-deref, uninitialized and atomic-access vetting. Builds are for execution. Use inherited internal paths and offline tools only.

Use the following focused command for parent regression and each changed negative control, substituting distinct STAGE names (parent, ignore-dry, ignore-read, late-root, late-cancel). Reuse existing binary evidence for identical inputs. Run serially through terminal exit.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/retained-schedule-preview-STAGE.json verify:event-schedules
```

On the sealed candidate the verify stage runs once

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/retained-schedule-preview-verify.json verify:event-schedules verify:schedules verify:event-delivery verify:safety verify:packages
```

Record HEAD, any transient diff and inputs, final exits and complete build, fixture, proof, replay, mutation and gate log paths per report. Keep failures and incomplete evidence open. Require a clean restored candidate and independent implementation review on the exact verified commit. The coordinator owns the full integration run. No shared task, ledger, vendor or other package edits.
