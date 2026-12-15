# odin/flowrun verification record

Written by `python3 -B odin/flowrun/check.py` only after every stage
ran to a zero exit (no skipped stages). Foreground, from the repository root. Scratch and logs live under
`.raven/noko-flowrun/check.xhhqqhgb`; every command's complete log path is listed below.

* Seed `12345`; `120` random traces of up to `40` steps (`raven quint simulate`).
* Directed Quint traces: `7`; random ITF traces replayed: `120`.
* Native tests: debug `39`, optimized `39`.
* Production CLI checks: debug `1175`, optimized `1175`.
* Replay coverage counts (.raven/noko-flowrun/check.xhhqqhgb/coverage.json):

```json
{
 "effect:issued": 79,
 "join:ready": 3,
 "live:two": 3,
 "op:fail:accepted": 10,
 "op:fail:refused": 1229,
 "op:init:accepted": 127,
 "op:issue:accepted": 79,
 "op:issue:refused": 1062,
 "op:stop:accepted": 112,
 "op:stop:refused": 1083,
 "op:success:accepted": 20,
 "op:success:refused": 1256,
 "terminal:cancelled": 1746,
 "terminal:failed": 116,
 "terminal:internal": 738,
 "terminal:out_of_memory": 996,
 "terminal:step_limit": 2,
 "terminal:succeeded": 2,
 "terminal:timeout": 899,
 "wave:closed": 6,
 "wave:conc1": 5,
 "wave:conc2": 11,
 "wave:open": 10
}
```

## Commands, statuses and logs

| Result | Stage | Command or note | Exit | Complete log |
| --- | --- | --- | --- | --- |
| PASS | approved | `odin/flowrun/design.md matches its approved digest` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/approved.note-001.log` |
| PASS | approved | `odin/flowrun/proofs/Flowrun.lean matches its approved digest` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/approved.note-002.log` |
| PASS | approved | `design-review.md line one is APPROVED` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/approved.note-003.log` |
| PASS | tools | `quint quint` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/tools.note-004.log` |
| PASS | tools | `raven .raven/raven` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/tools.note-005.log` |
| PASS | tools | `odin version` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/tools.odin.log` |
| PASS | tools | `quint --version` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/tools.quint-version.log` |
| PASS | proof | `.raven/raven lean prove odin/flowrun/proofs/Flowrun.lean` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/proof.lean.log` |
| PASS | proof | `sh scripts/verify-design.sh flowrun` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/proof.design-gate.log` |
| PASS | quint-check | `.raven/raven quint check odin/flowrun/flowrun.qnt` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/quint-check.raven.log` |
| PASS | quint-test | `quint test odin/flowrun/flowrun.qnt --match _run$ --backend rust --seed=12345 --out-itf .raven/noko-flowrun/check.xhhqqhgb/directed/{test}.itf.json` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/quint-test.directed.log` |
| PASS | quint-test | `7 directed traces, seed 12345` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/quint-test.note-006.log` |
| PASS | quint-run | `quint run odin/flowrun/flowrun.qnt --invariant=safe --max-samples=1000 --max-steps=40 --seed=12345 --backend rust --verbosity=1` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/quint-run.invariant.log` |
| PASS | random-traces | `.raven/raven quint simulate odin/flowrun/flowrun.qnt safe 120 40 12345` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/random-traces.simulate.log` |
| PASS | random-traces | `120 nonempty random traces in .raven/traces.3932371625, seed 12345` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/random-traces.note-007.log` |
| PASS | replay-build | `odin build odin/flowrun/replay -vet -debug -vet-packages:main,flowrun -out:.raven/noko-flowrun/check.xhhqqhgb/replay` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-build.odin.log` |
| PASS | replay | `odin build odin/flowrun/replay -vet -vet-packages:main,flowrun -o:speed -out:.raven/noko-flowrun/check.xhhqqhgb/replay-speed` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay.build-speed.log` |
| PASS | replay | `.raven/noko-flowrun/check.xhhqqhgb/replay .raven/noko-flowrun/check.xhhqqhgb/directed/bad_ticket_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/budget_before_batch_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/child_failure_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/fanout_one_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/fanout_two_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/green_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/terminal_run.itf.json` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay.directed-debug.log` |
| PASS | replay | `.raven/noko-flowrun/check.xhhqqhgb/replay .raven/traces.3932371625/0.itf.json .raven/traces.3932371625/1.itf.json .raven/traces.3932371625/10.itf.json .raven/traces.3932371625/100.itf.json .raven/traces.3932371625/101.itf.json .raven/traces.3932371625/102.itf.json .raven/traces.3932371625/103.itf.json .raven/traces.3932371625/104.itf.json .raven/traces.3932371625/105.itf.json .raven/traces.3932371625/106.itf.json .raven/traces.3932371625/107.itf.json .raven/traces.3932371625/108.itf.json .raven/traces.3932371625/109.itf.json .raven/traces.3932371625/11.itf.json .raven/traces.3932371625/110.itf.json .raven/traces.3932371625/111.itf.json .raven/traces.3932371625/112.itf.json .raven/traces.3932371625/113.itf.json .raven/traces.3932371625/114.itf.json .raven/traces.3932371625/115.itf.json .raven/traces.3932371625/116.itf.json .raven/traces.3932371625/117.itf.json .raven/traces.3932371625/118.itf.json .raven/traces.3932371625/119.itf.json .raven/traces.3932371625/12.itf.json .raven/traces.3932371625/13.itf.json .raven/traces.3932371625/14.itf.json .raven/traces.3932371625/15.itf.json .raven/traces.3932371625/16.itf.json .raven/traces.3932371625/17.itf.json .raven/traces.3932371625/18.itf.json .raven/traces.3932371625/19.itf.json .raven/traces.3932371625/2.itf.json .raven/traces.3932371625/20.itf.json .raven/traces.3932371625/21.itf.json .raven/traces.3932371625/22.itf.json .raven/traces.3932371625/23.itf.json .raven/traces.3932371625/24.itf.json .raven/traces.3932371625/25.itf.json .raven/traces.3932371625/26.itf.json .raven/traces.3932371625/27.itf.json .raven/traces.3932371625/28.itf.json .raven/traces.3932371625/29.itf.json .raven/traces.3932371625/3.itf.json .raven/traces.3932371625/30.itf.json .raven/traces.3932371625/31.itf.json .raven/traces.3932371625/32.itf.json .raven/traces.3932371625/33.itf.json .raven/traces.3932371625/34.itf.json .raven/traces.3932371625/35.itf.json .raven/traces.3932371625/36.itf.json .raven/traces.3932371625/37.itf.json .raven/traces.3932371625/38.itf.json .raven/traces.3932371625/39.itf.json .raven/traces.3932371625/4.itf.json .raven/traces.3932371625/40.itf.json .raven/traces.3932371625/41.itf.json .raven/traces.3932371625/42.itf.json .raven/traces.3932371625/43.itf.json .raven/traces.3932371625/44.itf.json .raven/traces.3932371625/45.itf.json .raven/traces.3932371625/46.itf.json .raven/traces.3932371625/47.itf.json .raven/traces.3932371625/48.itf.json .raven/traces.3932371625/49.itf.json .raven/traces.3932371625/5.itf.json .raven/traces.3932371625/50.itf.json .raven/traces.3932371625/51.itf.json .raven/traces.3932371625/52.itf.json .raven/traces.3932371625/53.itf.json .raven/traces.3932371625/54.itf.json .raven/traces.3932371625/55.itf.json .raven/traces.3932371625/56.itf.json .raven/traces.3932371625/57.itf.json .raven/traces.3932371625/58.itf.json .raven/traces.3932371625/59.itf.json .raven/traces.3932371625/6.itf.json .raven/traces.3932371625/60.itf.json .raven/traces.3932371625/61.itf.json .raven/traces.3932371625/62.itf.json .raven/traces.3932371625/63.itf.json .raven/traces.3932371625/64.itf.json .raven/traces.3932371625/65.itf.json .raven/traces.3932371625/66.itf.json .raven/traces.3932371625/67.itf.json .raven/traces.3932371625/68.itf.json .raven/traces.3932371625/69.itf.json .raven/traces.3932371625/7.itf.json .raven/traces.3932371625/70.itf.json .raven/traces.3932371625/71.itf.json .raven/traces.3932371625/72.itf.json .raven/traces.3932371625/73.itf.json .raven/traces.3932371625/74.itf.json .raven/traces.3932371625/75.itf.json .raven/traces.3932371625/76.itf.json .raven/traces.3932371625/77.itf.json .raven/traces.3932371625/78.itf.json .raven/traces.3932371625/79.itf.json .raven/traces.3932371625/8.itf.json .raven/traces.3932371625/80.itf.json .raven/traces.3932371625/81.itf.json .raven/traces.3932371625/82.itf.json .raven/traces.3932371625/83.itf.json .raven/traces.3932371625/84.itf.json .raven/traces.3932371625/85.itf.json .raven/traces.3932371625/86.itf.json .raven/traces.3932371625/87.itf.json .raven/traces.3932371625/88.itf.json .raven/traces.3932371625/89.itf.json .raven/traces.3932371625/9.itf.json .raven/traces.3932371625/90.itf.json .raven/traces.3932371625/91.itf.json .raven/traces.3932371625/92.itf.json .raven/traces.3932371625/93.itf.json .raven/traces.3932371625/94.itf.json .raven/traces.3932371625/95.itf.json .raven/traces.3932371625/96.itf.json .raven/traces.3932371625/97.itf.json .raven/traces.3932371625/98.itf.json .raven/traces.3932371625/99.itf.json` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay.random-debug.log` |
| PASS | replay | `.raven/noko-flowrun/check.xhhqqhgb/replay-speed .raven/noko-flowrun/check.xhhqqhgb/directed/bad_ticket_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/budget_before_batch_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/child_failure_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/fanout_one_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/fanout_two_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/green_run.itf.json .raven/noko-flowrun/check.xhhqqhgb/directed/terminal_run.itf.json` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay.directed-speed.log` |
| PASS | replay | `.raven/noko-flowrun/check.xhhqqhgb/replay-speed .raven/traces.3932371625/0.itf.json .raven/traces.3932371625/1.itf.json .raven/traces.3932371625/10.itf.json .raven/traces.3932371625/100.itf.json .raven/traces.3932371625/101.itf.json .raven/traces.3932371625/102.itf.json .raven/traces.3932371625/103.itf.json .raven/traces.3932371625/104.itf.json .raven/traces.3932371625/105.itf.json .raven/traces.3932371625/106.itf.json .raven/traces.3932371625/107.itf.json .raven/traces.3932371625/108.itf.json .raven/traces.3932371625/109.itf.json .raven/traces.3932371625/11.itf.json .raven/traces.3932371625/110.itf.json .raven/traces.3932371625/111.itf.json .raven/traces.3932371625/112.itf.json .raven/traces.3932371625/113.itf.json .raven/traces.3932371625/114.itf.json .raven/traces.3932371625/115.itf.json .raven/traces.3932371625/116.itf.json .raven/traces.3932371625/117.itf.json .raven/traces.3932371625/118.itf.json .raven/traces.3932371625/119.itf.json .raven/traces.3932371625/12.itf.json .raven/traces.3932371625/13.itf.json .raven/traces.3932371625/14.itf.json .raven/traces.3932371625/15.itf.json .raven/traces.3932371625/16.itf.json .raven/traces.3932371625/17.itf.json .raven/traces.3932371625/18.itf.json .raven/traces.3932371625/19.itf.json .raven/traces.3932371625/2.itf.json .raven/traces.3932371625/20.itf.json .raven/traces.3932371625/21.itf.json .raven/traces.3932371625/22.itf.json .raven/traces.3932371625/23.itf.json .raven/traces.3932371625/24.itf.json .raven/traces.3932371625/25.itf.json .raven/traces.3932371625/26.itf.json .raven/traces.3932371625/27.itf.json .raven/traces.3932371625/28.itf.json .raven/traces.3932371625/29.itf.json .raven/traces.3932371625/3.itf.json .raven/traces.3932371625/30.itf.json .raven/traces.3932371625/31.itf.json .raven/traces.3932371625/32.itf.json .raven/traces.3932371625/33.itf.json .raven/traces.3932371625/34.itf.json .raven/traces.3932371625/35.itf.json .raven/traces.3932371625/36.itf.json .raven/traces.3932371625/37.itf.json .raven/traces.3932371625/38.itf.json .raven/traces.3932371625/39.itf.json .raven/traces.3932371625/4.itf.json .raven/traces.3932371625/40.itf.json .raven/traces.3932371625/41.itf.json .raven/traces.3932371625/42.itf.json .raven/traces.3932371625/43.itf.json .raven/traces.3932371625/44.itf.json .raven/traces.3932371625/45.itf.json .raven/traces.3932371625/46.itf.json .raven/traces.3932371625/47.itf.json .raven/traces.3932371625/48.itf.json .raven/traces.3932371625/49.itf.json .raven/traces.3932371625/5.itf.json .raven/traces.3932371625/50.itf.json .raven/traces.3932371625/51.itf.json .raven/traces.3932371625/52.itf.json .raven/traces.3932371625/53.itf.json .raven/traces.3932371625/54.itf.json .raven/traces.3932371625/55.itf.json .raven/traces.3932371625/56.itf.json .raven/traces.3932371625/57.itf.json .raven/traces.3932371625/58.itf.json .raven/traces.3932371625/59.itf.json .raven/traces.3932371625/6.itf.json .raven/traces.3932371625/60.itf.json .raven/traces.3932371625/61.itf.json .raven/traces.3932371625/62.itf.json .raven/traces.3932371625/63.itf.json .raven/traces.3932371625/64.itf.json .raven/traces.3932371625/65.itf.json .raven/traces.3932371625/66.itf.json .raven/traces.3932371625/67.itf.json .raven/traces.3932371625/68.itf.json .raven/traces.3932371625/69.itf.json .raven/traces.3932371625/7.itf.json .raven/traces.3932371625/70.itf.json .raven/traces.3932371625/71.itf.json .raven/traces.3932371625/72.itf.json .raven/traces.3932371625/73.itf.json .raven/traces.3932371625/74.itf.json .raven/traces.3932371625/75.itf.json .raven/traces.3932371625/76.itf.json .raven/traces.3932371625/77.itf.json .raven/traces.3932371625/78.itf.json .raven/traces.3932371625/79.itf.json .raven/traces.3932371625/8.itf.json .raven/traces.3932371625/80.itf.json .raven/traces.3932371625/81.itf.json .raven/traces.3932371625/82.itf.json .raven/traces.3932371625/83.itf.json .raven/traces.3932371625/84.itf.json .raven/traces.3932371625/85.itf.json .raven/traces.3932371625/86.itf.json .raven/traces.3932371625/87.itf.json .raven/traces.3932371625/88.itf.json .raven/traces.3932371625/89.itf.json .raven/traces.3932371625/9.itf.json .raven/traces.3932371625/90.itf.json .raven/traces.3932371625/91.itf.json .raven/traces.3932371625/92.itf.json .raven/traces.3932371625/93.itf.json .raven/traces.3932371625/94.itf.json .raven/traces.3932371625/95.itf.json .raven/traces.3932371625/96.itf.json .raven/traces.3932371625/97.itf.json .raven/traces.3932371625/98.itf.json .raven/traces.3932371625/99.itf.json` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay.random-speed.log` |
| PASS | replay | `positive coverage for all 20 cases (.raven/noko-flowrun/check.xhhqqhgb/coverage.json)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay.note-008.log` |
| PASS | replay-negative | `clean fanout_two_run (before the used control) replayed: .raven/noko-flowrun/check.xhhqqhgb/replay-logs/fanout_two_run.used.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-009.log` |
| PASS | replay-negative | `fanout_two_run: mutating used at step 6 is rejected with 'field used: expected 5 actual 4' (mutant log .raven/noko-flowrun/check.xhhqqhgb/replay-logs/fanout_two_run.used.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-010.log` |
| PASS | replay-negative | `clean fanout_two_run (before the joins control) replayed: .raven/noko-flowrun/check.xhhqqhgb/replay-logs/fanout_two_run.joins.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-011.log` |
| PASS | replay-negative | `fanout_two_run: mutating joins at step 11 is rejected with 'field joins: expected 0 actual 1' (mutant log .raven/noko-flowrun/check.xhhqqhgb/replay-logs/fanout_two_run.joins.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-012.log` |
| PASS | replay-negative | `clean terminal_run (before the cause control) replayed: .raven/noko-flowrun/check.xhhqqhgb/replay-logs/terminal_run.cause.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-013.log` |
| PASS | replay-negative | `terminal_run: mutating cause at step 2 is rejected with 'field cause: expected timeout actual cancelled' (mutant log .raven/noko-flowrun/check.xhhqqhgb/replay-logs/terminal_run.cause.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-014.log` |
| PASS | replay-negative | `clean bad_ticket_run (before the acc control) replayed: .raven/noko-flowrun/check.xhhqqhgb/replay-logs/bad_ticket_run.acc.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-015.log` |
| PASS | replay-negative | `bad_ticket_run: mutating acc at step 2 is rejected with 'field acc: expected true actual false' (mutant log .raven/noko-flowrun/check.xhhqqhgb/replay-logs/bad_ticket_run.acc.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-016.log` |
| PASS | replay-negative | `clean green_run (before the ready control) replayed: .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green_run.ready.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-017.log` |
| PASS | replay-negative | `green_run: mutating ready at step 2 is rejected with 'field ready: expected 2 actual 1' (mutant log .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green_run.ready.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-018.log` |
| PASS | replay-negative | `clean green_run before 'missing-observation' replayed: .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.missing-observation.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-019.log` |
| PASS | replay-negative | `malformed trace 'missing-observation' rejected (exit 1, DECODE; mutant log .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.missing-observation.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-020.log` |
| PASS | replay-negative | `clean green_run before 'surplus-variable' replayed: .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.surplus-variable.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-021.log` |
| PASS | replay-negative | `malformed trace 'surplus-variable' rejected (exit 1, DECODE; mutant log .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.surplus-variable.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-022.log` |
| PASS | replay-negative | `clean green_run before 'unknown-operation' replayed: .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.unknown-operation.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-023.log` |
| PASS | replay-negative | `malformed trace 'unknown-operation' rejected (exit 1, DECODE; mutant log .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.unknown-operation.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-024.log` |
| PASS | replay-negative | `clean green_run before 'out-of-alphabet' replayed: .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.out-of-alphabet.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-025.log` |
| PASS | replay-negative | `malformed trace 'out-of-alphabet' rejected (exit 1, DECODE; mutant log .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.out-of-alphabet.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-026.log` |
| PASS | replay-negative | `clean green_run before 'empty-run' replayed: .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.empty-run.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-027.log` |
| PASS | replay-negative | `malformed trace 'empty-run' rejected (exit 1, BAD_TRACE; mutant log .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.empty-run.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-028.log` |
| PASS | replay-negative | `clean green_run before 'trailing-junk' replayed: .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.trailing-junk.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-029.log` |
| PASS | replay-negative | `malformed trace 'trailing-junk' rejected (exit 1, PARSE; mutant log .raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.trailing-junk.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/replay-negative.note-030.log` |
| PASS | odin-check | `odin check odin/flowrun -no-entry-point -vet -vet-packages:flowrun` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/odin-check.package.log` |
| PASS | deps | `~/.local/share/mise/installs/python/3.13.18/bin/python .agents/skills/odin-package-design/scripts/deps.py odin/flowrun --require odin/flowgraph --require odin/adapter --require vendor/miko/agent --forbid odin/cmd --forbid odin/flowapi --forbid odin/aicli --forbid odin/pdfcli --forbid odin/cliargs` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/deps.flowrun.log` |
| PASS | deps | `~/.local/share/mise/installs/python/3.13.18/bin/python .agents/skills/odin-package-design/scripts/deps.py odin/cmd/noko --require odin/flowrun --require odin/flowgraph --require odin/pdfcli --require odin/aicli` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/deps.noko.log` |
| PASS | native-debug | `odin test odin/flowrun -vet -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -custom-attribute:raven_checked,raven_wrap -out:.raven/noko-flowrun/check.xhhqqhgb/native-debug` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/native-debug.odin-test.log` |
| PASS | native-speed | `odin test odin/flowrun -vet -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -custom-attribute:raven_checked,raven_wrap -out:.raven/noko-flowrun/check.xhhqqhgb/native-speed` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/native-speed.odin-test.log` |
| PASS | build-debug | `odin build odin/cmd/noko -vet -vet-packages:main,flowrun,flowgraph,aicli,pdfcli,flowapi -debug -out:.raven/noko-flowrun/check.xhhqqhgb/noko-debug` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/build-debug.odin-build.log` |
| PASS | build-speed | `odin build odin/cmd/noko -vet -vet-packages:main,flowrun,flowgraph,aicli,pdfcli,flowapi -o:speed -out:.raven/noko-flowrun/check.xhhqqhgb/noko-speed` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/build-speed.odin-build.log` |
| PASS | cli-debug | `~/.local/share/mise/installs/python/3.13.18/bin/python -B odin/flowrun/tests/check.py .raven/noko-flowrun/check.xhhqqhgb/noko-debug` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/cli-debug.workflow-run.log` |
| PASS | cli-debug | `~/.local/share/mise/installs/python/3.13.18/bin/python -B tests/workflow_run.py .raven/noko-flowrun/check.xhhqqhgb/noko-debug` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/cli-debug.local.log` |
| PASS | cli-speed | `~/.local/share/mise/installs/python/3.13.18/bin/python -B odin/flowrun/tests/check.py .raven/noko-flowrun/check.xhhqqhgb/noko-speed` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/cli-speed.workflow-run.log` |
| PASS | cli-speed | `~/.local/share/mise/installs/python/3.13.18/bin/python -B tests/workflow_run.py .raven/noko-flowrun/check.xhhqqhgb/noko-speed` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/cli-speed.local.log` |
| PASS | preserve | `~/.local/share/mise/installs/python/3.13.18/bin/python -B odin/flowgraph/tests/check.py .raven/noko-flowrun/check.xhhqqhgb/noko-speed` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/preserve.flowgraph.log` |
| PASS | preserve | `~/.local/share/mise/installs/python/3.13.18/bin/python -B odin/aicli/tests/check.py .raven/noko-flowrun/check.xhhqqhgb/noko-speed` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/preserve.aicli.log` |
| PASS | preserve | `~/.local/share/mise/installs/python/3.13.18/bin/python -B odin/pdfcli/tests/check.py .raven/noko-flowrun/check.xhhqqhgb/noko-speed` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/preserve.pdfcli.log` |
| PASS | preserve | `noko workflow --help bytes unchanged` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/preserve.note-031.log` |
| PASS | preserve | `noko workflow serve --help is byte-identical to the golden (776 bytes)` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/preserve.note-032.log` |
| PASS | preserve | `noko --version still exits 0 with output and no stderr` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/preserve.note-033.log` |
| PASS | preserve | `noko pdf --help still exits 0 with output and no stderr` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/preserve.note-034.log` |
| PASS | preserve | `noko ai --help still exits 0 with output and no stderr` | 0 | `.raven/noko-flowrun/check.xhhqqhgb/preserve.note-035.log` |

## Negative-control logs (clean before every mutant)

* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/fanout_two_run.used.clean.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/fanout_two_run.used.mutant.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/fanout_two_run.joins.clean.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/fanout_two_run.joins.mutant.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/terminal_run.cause.clean.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/terminal_run.cause.mutant.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/bad_ticket_run.acc.clean.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/bad_ticket_run.acc.mutant.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green_run.ready.clean.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green_run.ready.mutant.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.missing-observation.clean.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.missing-observation.mutant.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.surplus-variable.clean.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.surplus-variable.mutant.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.unknown-operation.clean.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.unknown-operation.mutant.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.out-of-alphabet.clean.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.out-of-alphabet.mutant.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.empty-run.clean.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.empty-run.mutant.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.trailing-junk.clean.itf.json.log`
* `.raven/noko-flowrun/check.xhhqqhgb/replay-logs/green.trailing-junk.mutant.itf.json.log`

CLI oracle controls (clean case, then one mutation) print `CLEAN` and `MUTANT` lines
in the `cli-debug`/`cli-speed` `workflow-run` logs above.
