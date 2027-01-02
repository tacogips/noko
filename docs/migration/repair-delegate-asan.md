# Darwin ASan ownership for the delegate topic test

## Failure on the assigned base

The clean checkout HEAD matches the supplied integration base
`82e4017d45025a4bc17c198ad8b7617e1f681f37`. Use the matching baseline at
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/project/.raven/checks.gr85k4t5/verify-delegate-agents.log`.
Line 469 records a successful single native test. Line 470 records exit 1
for the address test command before execution. All five Odin errors name
the same exported C symbol, `__asan_version_mismatch_check_v8`, and cite
`odin/connectors/webcollect/asan_darwin.odin:5–6` as the other definition.

| Log lines | Conflicting test definition under odin/ |
| --- | --- |
| 471–474 | runhost/verified_prefix_asan_darwin_test.odin:7–8 |
| 475–478 | knowledgecli/source_asan_darwin_test.odin:7–8 |
| 479–482 | eventhistory/asan_darwin_test.odin:8–9 |
| 483–486 | connectors/notion/checkpoint_darwin_test.odin:14–15 |
| 496–499 | cmd/noko/delegate_topic_darwin_test.odin:115–116 |

This is a check assembly defect. At `tests/delegate_agents/check.py:974–984`
the test name selects execution while Odin still processes exported symbols
in imported packages' test files. The real CLI imports web at
`odin/cmd/noko/main.odin:21`, which imports webcollect at
`odin/connectors/web/cli.odin:10`. Its production marker already supplies
the missing Darwin runtime symbol. The research store's opt-in guard at
`odin/research/store/page_darwin_test.odin:292–294` is off in this command.
Neither the duplicate-library warning nor the stack warnings explain the
non-unique exports.

The rejection at log line 630 interrupts the loop before TSan.
Lines 648–652 show all 17 CLI jobs and 292 checks with zero failures,
an invalid record and final task failure. The harness continues after
`spoil` at check.py:995–1000 and returns 3 for invalid at line 1036.
The log gives the Odin exit and task failure, without a numeric outer
runner status. There is no passing sanitizer or subsequent mutation result
to infer from the CLI count.

## Invariant and two implementation files

For the selected Darwin address executable exactly one reachable definition
must supply the version check. Zero leaves the runtime reference unresolved
(odin-safety guide §9). Two or more violate Odin's unique link name rule.
The production import path supplies one. Isolate just this invocation from
the four independent test packages and suppress only the fixture's own
fallback in that invocation.

1. In `odin/cmd/noko/delegate_topic_darwin_test.odin:113–117` change only
   the marker condition to
   `when .Address in ODIN_SANITIZER_FLAGS && !#config(NOKO_DELEGATE_TOPIC_WEB_ASAN, false) {`
   and explain that the staged CLI gets the marker from webcollect.
   Leave the export and body intact. Absence of the define preserves the
   current standalone behavior. Leave all test procedures untouched.
2. In `tests/delegate_agents/check.py`, import shutil at module scope.
   In `topic_gate` keep the checkout package as the default and start each
   iteration with empty extra flags. Only for label `address`, create a
   source directory inside that iteration's private temporary directory.
   Resolve the checkout from `Path(__file__).resolve().parents[2]`
   (the local `root` is the Raven output directory). Follow
   `tests/catalog_lifecycle/check.py:437–445` and
   `tests/graphql_launch/catalog_cases.py:458–464,485–491`:
   copy the checkout's odin tree to source/odin with symlinks preserved,
   ignoring .raven, *.bin, proofs and *_test.odin. Link source/{vendor,examples,tests}
   to the corresponding absolute checkout directories. Copy back verbatim
   just `delegate_topic_darwin_test.odin` and `records_owner_darwin_test.odin`
   from the checkout command package into source/odin/cmd/noko. The latter
   supplies ro_test_wait_for_stop, ro_test_await_stop and ro_inline for
   `records_owner_darwin.odin:704–708,1011–1013,1124–1129`.
   Pass the absolute staged package and
   `-define:NOKO_DELEGATE_TOPIC_WEB_ASAN=true` to the existing checked
   address invocation. Keep its output under the original Raven root.
   Let the existing context clean the copy after the child exits. Propagate
   staging errors and failed checks through the existing invalid path.

No source rewriting, stub command, linker override or retry. The staged
selection still calls the six-argument claim_into with claim_guarded and
start_guarded (delegate_topic_darwin_test.odin:43,108 and
delegate_topic_darwin.odin:286–303). Keep the eight copy failures, blocked
path, worker and lock assertions and legacy refusal. The full checkout
continues to supply the vet check, native and thread tests, serve tests,
CLI jobs and mutation inputs. No change to any dependency, other package
test, production file, task, ledger, proof or expected verdict. The define
is local to one subprocess. The only changed Odin fixture's direct named
consumer is topic_gate. Its default branch remains compiled in the
unmodified checkout selections. Independent package sanitizer invocations
retain their original sources and flags.

## Regression and acceptance

The existing unfiltered verify:delegate-agents task (mise.toml:6284 onward)
is the regression. A type check alone cannot demonstrate ASan linkage or
execution. Require ten topic witnesses replayed, the original full CLI vet
and package lists, then native, address and thread in order, each with
exit 0 and the required single completed test
`main.delegate_topic_guards_real_claim_copy_and_path_refusals`.
Keep separate private HOME/TMPDIR/TMP/TEMP, debug, check_modes.plain(),
one test thread, fatal bad memory, detect_stack_use_after_return=1,
timeouts and verdict parsing. Require the unchanged dependency checks,
Lean, Quint, replay, 8/11/4 unit counts, three serve tests, all 17 jobs
and 292 checks for the baseline mode, empty failed and invalid lists,
and successful mutation controls. No targeted --cases substitute.

Use inherited internal roots, offline fixtures and private homes only.
Leave ODIN_CHECK_RELEASE unset. If a focused implementation run is needed,
use `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:delegate-agents`.
Run the complete slice once at sealed verification:

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/delegate-asan-verification.json verify:delegate-agents verify:check-modes verify:safety verify:packages
```

Record the sealed revision, final runner exit and each task's exit and
complete log path. Require finished evidence and zero exits. Leave the
full --all run to integration. This design uses the supplied failure
evidence only. Post-change execution remains open.
