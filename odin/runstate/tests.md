# Runstate verification evidence

The fresh Terra session-2 command gate `python -B scripts/migration/verify.py runstate`
reported `passed: true` and exited 0. Its complete per-command output and final
statuses are in `.raven/noko-runstate-check.log` (wrapper output and exit in `.raven/runstate-terra-verify.log`); artifacts are
`.raven/runstate.ieylz_3e/`, `.raven/runstate-kernel.kf6dvubd/`, and
`.raven/traces.9448699902/`. Commands below ran through `mise exec` with
`RIELA_WORKFLOW_EXECUTION_ID=noko-runstate-session-2`. Scratch used a private
checkout-hashed directory under `/private/tmp/noko-builds`. The final independent
implementation review remains open.

| Command within `mise exec` | Exit | Result |
| --- | --- | --- |
| `sh scripts/verify-design.sh runstate recheck` (before and after) | 0 | Approved design and proof hashes, Lean axiom audit |
| `python -B .agents/skills/odin-package-design/scripts/deps.py odin/runstate --require odin/flowrun --forbid odin/flowapi --forbid odin/cmd --forbid vendor/raven` | 0 | Sources: odin/adapter, odin/flowgraph, odin/flowrun, odin/runstate, vendor/miko/{agent,claude,process,wire} |
| `python -B .agents/skills/odin-package-design/scripts/deps.py odin/runstate/replay --require odin/runstate --require vendor/raven/quint-odin` | 0 | Same sources plus odin/runstate/replay and vendor/raven/quint-odin |
| `odin test odin/runstate -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:.raven/runstate.ieylz_3e/none` | 0 | 14 tests |
| `odin test odin/runstate -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:.raven/runstate.ieylz_3e/speed` | 0 | 14 tests |
| `.raven/raven quint check odin/runstate/model.qnt` | 0 | Model check |
| `quint test odin/runstate/model.qnt --backend rust --match '_run$'` | 0 | 12 directed witnesses |
| `python -B odin/runstate/trace_coverage.py` | 0 | 1,000 traces replayed, no leaks or bad frees |
| `python -B odin/runstate/check.py` | 0 | Both optimization modes, 3,200 priority vectors, consumer, allocation failure and mutation controls |
| `mise run build:noko` | 0 | Application build |

The Lean 4 audit covers 1,037 declarations and 492 theorems concerning the
mathematical transition, fencing, priority, capacity and join functions under
`schedTicketValid`. It does not prove the compiler, allocator, SHA-256, storage,
clock, or host. The separate finite Quint model uses identities {1, 2}, budgets
{2, 3, 4}, deadline 40, stall 5, a four-ticket DAG, 1,000 traces of 60 steps,
and seed 12345. These finite tests are not a proof of unbounded behavior.

The 25 replay coverage counts are: Frozen 50830; Idle 266; Prepared 4346;
Rejected_Identity 1709; Rejected_Revision 1806; Stale 1043; budget.2 325;
budget.3 348; budget.4 327; cancel_success 35; clock_regress 26; forward_join
29; id.1 455; id.2 545; lost 37; progress 102; replacement 184; reverse_join
30; terminal.1 13; terminal.2 37; terminal.3 181; terminal.4 193; terminal.5
414; terminal.6 37; terminal.7 125.

The repository-wide `mise run test` exited 1; its complete log is
`.raven/runstate-full-test.log`. The PDF CLI native tests passed, but the PDF
fixture failed to bind an AF_UNIX socket with `Operation not permitted` in the
sandbox, so subsequent repository stages did not run. This result is separate
from the completed runstate gate above.

Earlier session-2 attempts, including interrupted full-suite runs, are historical
evidence only; the fresh command gate above supersedes their design recheck
failure. The repository-wide test result is reported separately below.

The fresh foreground `mise run test` was interrupted with SIGINT after extended
silence in `test:aicli`. Its output is
`.raven/runstate-session-2-full-test-current.log`; the Python wrapper itself
ended with `KeyboardInterrupt` before recording a child exit status. This is
an incomplete check, not a pass. Earlier repository-wide evidence remains as
recorded above.

Fresh Terra repository-wide `mise run test` was interrupted with SIGINT after
prolonged silence during `test:aicli`; the wrapper exited on KeyboardInterrupt
without recording the child exit status. The partial log is
`.raven/runstate-terra-full-test.log`. It shows the AI CLI audit, model replay,
and first native mode completing, but is not a complete suite or a pass.
