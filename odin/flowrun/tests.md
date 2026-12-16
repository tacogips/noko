# odin/flowrun verification record

Written by `python3 -B odin/flowrun/check.py` only after every stage
ran to a zero exit (no skipped stages). Foreground, from the repository root. Scratch and logs live under
`.raven/noko-flowrun/check.bz9lz2nf`; every command's complete log path is listed below.

* Seed `12345`; `120` random traces of up to `40` steps (`raven quint simulate`).
* Directed Quint traces: `7`; random ITF traces replayed: `120`.
* Native tests: debug `39`, optimized `39`.
* Production CLI checks: debug `1175`, optimized `1175`.
* Replay coverage counts (.raven/noko-flowrun/check.bz9lz2nf/coverage.json):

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
| PASS | approved | `odin/flowrun/design.md matches its approved digest` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/approved.note-001.log` |
| PASS | approved | `odin/flowrun/proofs/Flowrun.lean matches its approved digest` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/approved.note-002.log` |
| PASS | approved | `design-review.md line one is APPROVED` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/approved.note-003.log` |
| PASS | tools | `quint quint` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/tools.note-004.log` |
| PASS | tools | `raven .raven/raven` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/tools.note-005.log` |
| PASS | tools | `odin version` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/tools.odin.log` |
| PASS | tools | `quint --version` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/tools.quint-version.log` |
| PASS | proof | `.raven/raven lean prove odin/flowrun/proofs/Flowrun.lean` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/proof.lean.log` |
| PASS | proof | `sh scripts/verify-design.sh flowrun` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/proof.design-gate.log` |
| PASS | quint-check | `.raven/raven quint check odin/flowrun/flowrun.qnt` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/quint-check.raven.log` |
| PASS | quint-test | `quint test odin/flowrun/flowrun.qnt --match _run$ --backend rust --seed=12345 --out-itf .raven/noko-flowrun/check.bz9lz2nf/directed/{test}.itf.json` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/quint-test.directed.log` |
| PASS | quint-test | `7 directed traces, seed 12345` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/quint-test.note-006.log` |
| PASS | quint-run | `quint run odin/flowrun/flowrun.qnt --invariant=safe --max-samples=1000 --max-steps=40 --seed=12345 --backend rust --verbosity=1` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/quint-run.invariant.log` |
| PASS | random-traces | `.raven/raven quint simulate odin/flowrun/flowrun.qnt safe 120 40 12345` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/random-traces.simulate.log` |
| PASS | random-traces | `120 nonempty random traces in .raven/traces.3730413411, seed 12345` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/random-traces.note-007.log` |
| PASS | replay-build | `odin build odin/flowrun/replay -vet -debug -vet-packages:main,flowrun -out:.raven/noko-flowrun/check.bz9lz2nf/replay` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-build.odin.log` |
| PASS | replay | `odin build odin/flowrun/replay -vet -vet-packages:main,flowrun -o:speed -out:.raven/noko-flowrun/check.bz9lz2nf/replay-speed` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay.build-speed.log` |
| PASS | replay | `.raven/noko-flowrun/check.bz9lz2nf/replay .raven/noko-flowrun/check.bz9lz2nf/directed/bad_ticket_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/budget_before_batch_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/child_failure_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/fanout_one_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/fanout_two_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/green_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/terminal_run.itf.json` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay.directed-debug.log` |
| PASS | replay | `.raven/noko-flowrun/check.bz9lz2nf/replay .raven/traces.3730413411/0.itf.json .raven/traces.3730413411/1.itf.json .raven/traces.3730413411/10.itf.json .raven/traces.3730413411/100.itf.json .raven/traces.3730413411/101.itf.json .raven/traces.3730413411/102.itf.json .raven/traces.3730413411/103.itf.json .raven/traces.3730413411/104.itf.json .raven/traces.3730413411/105.itf.json .raven/traces.3730413411/106.itf.json .raven/traces.3730413411/107.itf.json .raven/traces.3730413411/108.itf.json .raven/traces.3730413411/109.itf.json .raven/traces.3730413411/11.itf.json .raven/traces.3730413411/110.itf.json .raven/traces.3730413411/111.itf.json .raven/traces.3730413411/112.itf.json .raven/traces.3730413411/113.itf.json .raven/traces.3730413411/114.itf.json .raven/traces.3730413411/115.itf.json .raven/traces.3730413411/116.itf.json .raven/traces.3730413411/117.itf.json .raven/traces.3730413411/118.itf.json .raven/traces.3730413411/119.itf.json .raven/traces.3730413411/12.itf.json .raven/traces.3730413411/13.itf.json .raven/traces.3730413411/14.itf.json .raven/traces.3730413411/15.itf.json .raven/traces.3730413411/16.itf.json .raven/traces.3730413411/17.itf.json .raven/traces.3730413411/18.itf.json .raven/traces.3730413411/19.itf.json .raven/traces.3730413411/2.itf.json .raven/traces.3730413411/20.itf.json .raven/traces.3730413411/21.itf.json .raven/traces.3730413411/22.itf.json .raven/traces.3730413411/23.itf.json .raven/traces.3730413411/24.itf.json .raven/traces.3730413411/25.itf.json .raven/traces.3730413411/26.itf.json .raven/traces.3730413411/27.itf.json .raven/traces.3730413411/28.itf.json .raven/traces.3730413411/29.itf.json .raven/traces.3730413411/3.itf.json .raven/traces.3730413411/30.itf.json .raven/traces.3730413411/31.itf.json .raven/traces.3730413411/32.itf.json .raven/traces.3730413411/33.itf.json .raven/traces.3730413411/34.itf.json .raven/traces.3730413411/35.itf.json .raven/traces.3730413411/36.itf.json .raven/traces.3730413411/37.itf.json .raven/traces.3730413411/38.itf.json .raven/traces.3730413411/39.itf.json .raven/traces.3730413411/4.itf.json .raven/traces.3730413411/40.itf.json .raven/traces.3730413411/41.itf.json .raven/traces.3730413411/42.itf.json .raven/traces.3730413411/43.itf.json .raven/traces.3730413411/44.itf.json .raven/traces.3730413411/45.itf.json .raven/traces.3730413411/46.itf.json .raven/traces.3730413411/47.itf.json .raven/traces.3730413411/48.itf.json .raven/traces.3730413411/49.itf.json .raven/traces.3730413411/5.itf.json .raven/traces.3730413411/50.itf.json .raven/traces.3730413411/51.itf.json .raven/traces.3730413411/52.itf.json .raven/traces.3730413411/53.itf.json .raven/traces.3730413411/54.itf.json .raven/traces.3730413411/55.itf.json .raven/traces.3730413411/56.itf.json .raven/traces.3730413411/57.itf.json .raven/traces.3730413411/58.itf.json .raven/traces.3730413411/59.itf.json .raven/traces.3730413411/6.itf.json .raven/traces.3730413411/60.itf.json .raven/traces.3730413411/61.itf.json .raven/traces.3730413411/62.itf.json .raven/traces.3730413411/63.itf.json .raven/traces.3730413411/64.itf.json .raven/traces.3730413411/65.itf.json .raven/traces.3730413411/66.itf.json .raven/traces.3730413411/67.itf.json .raven/traces.3730413411/68.itf.json .raven/traces.3730413411/69.itf.json .raven/traces.3730413411/7.itf.json .raven/traces.3730413411/70.itf.json .raven/traces.3730413411/71.itf.json .raven/traces.3730413411/72.itf.json .raven/traces.3730413411/73.itf.json .raven/traces.3730413411/74.itf.json .raven/traces.3730413411/75.itf.json .raven/traces.3730413411/76.itf.json .raven/traces.3730413411/77.itf.json .raven/traces.3730413411/78.itf.json .raven/traces.3730413411/79.itf.json .raven/traces.3730413411/8.itf.json .raven/traces.3730413411/80.itf.json .raven/traces.3730413411/81.itf.json .raven/traces.3730413411/82.itf.json .raven/traces.3730413411/83.itf.json .raven/traces.3730413411/84.itf.json .raven/traces.3730413411/85.itf.json .raven/traces.3730413411/86.itf.json .raven/traces.3730413411/87.itf.json .raven/traces.3730413411/88.itf.json .raven/traces.3730413411/89.itf.json .raven/traces.3730413411/9.itf.json .raven/traces.3730413411/90.itf.json .raven/traces.3730413411/91.itf.json .raven/traces.3730413411/92.itf.json .raven/traces.3730413411/93.itf.json .raven/traces.3730413411/94.itf.json .raven/traces.3730413411/95.itf.json .raven/traces.3730413411/96.itf.json .raven/traces.3730413411/97.itf.json .raven/traces.3730413411/98.itf.json .raven/traces.3730413411/99.itf.json` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay.random-debug.log` |
| PASS | replay | `.raven/noko-flowrun/check.bz9lz2nf/replay-speed .raven/noko-flowrun/check.bz9lz2nf/directed/bad_ticket_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/budget_before_batch_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/child_failure_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/fanout_one_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/fanout_two_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/green_run.itf.json .raven/noko-flowrun/check.bz9lz2nf/directed/terminal_run.itf.json` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay.directed-speed.log` |
| PASS | replay | `.raven/noko-flowrun/check.bz9lz2nf/replay-speed .raven/traces.3730413411/0.itf.json .raven/traces.3730413411/1.itf.json .raven/traces.3730413411/10.itf.json .raven/traces.3730413411/100.itf.json .raven/traces.3730413411/101.itf.json .raven/traces.3730413411/102.itf.json .raven/traces.3730413411/103.itf.json .raven/traces.3730413411/104.itf.json .raven/traces.3730413411/105.itf.json .raven/traces.3730413411/106.itf.json .raven/traces.3730413411/107.itf.json .raven/traces.3730413411/108.itf.json .raven/traces.3730413411/109.itf.json .raven/traces.3730413411/11.itf.json .raven/traces.3730413411/110.itf.json .raven/traces.3730413411/111.itf.json .raven/traces.3730413411/112.itf.json .raven/traces.3730413411/113.itf.json .raven/traces.3730413411/114.itf.json .raven/traces.3730413411/115.itf.json .raven/traces.3730413411/116.itf.json .raven/traces.3730413411/117.itf.json .raven/traces.3730413411/118.itf.json .raven/traces.3730413411/119.itf.json .raven/traces.3730413411/12.itf.json .raven/traces.3730413411/13.itf.json .raven/traces.3730413411/14.itf.json .raven/traces.3730413411/15.itf.json .raven/traces.3730413411/16.itf.json .raven/traces.3730413411/17.itf.json .raven/traces.3730413411/18.itf.json .raven/traces.3730413411/19.itf.json .raven/traces.3730413411/2.itf.json .raven/traces.3730413411/20.itf.json .raven/traces.3730413411/21.itf.json .raven/traces.3730413411/22.itf.json .raven/traces.3730413411/23.itf.json .raven/traces.3730413411/24.itf.json .raven/traces.3730413411/25.itf.json .raven/traces.3730413411/26.itf.json .raven/traces.3730413411/27.itf.json .raven/traces.3730413411/28.itf.json .raven/traces.3730413411/29.itf.json .raven/traces.3730413411/3.itf.json .raven/traces.3730413411/30.itf.json .raven/traces.3730413411/31.itf.json .raven/traces.3730413411/32.itf.json .raven/traces.3730413411/33.itf.json .raven/traces.3730413411/34.itf.json .raven/traces.3730413411/35.itf.json .raven/traces.3730413411/36.itf.json .raven/traces.3730413411/37.itf.json .raven/traces.3730413411/38.itf.json .raven/traces.3730413411/39.itf.json .raven/traces.3730413411/4.itf.json .raven/traces.3730413411/40.itf.json .raven/traces.3730413411/41.itf.json .raven/traces.3730413411/42.itf.json .raven/traces.3730413411/43.itf.json .raven/traces.3730413411/44.itf.json .raven/traces.3730413411/45.itf.json .raven/traces.3730413411/46.itf.json .raven/traces.3730413411/47.itf.json .raven/traces.3730413411/48.itf.json .raven/traces.3730413411/49.itf.json .raven/traces.3730413411/5.itf.json .raven/traces.3730413411/50.itf.json .raven/traces.3730413411/51.itf.json .raven/traces.3730413411/52.itf.json .raven/traces.3730413411/53.itf.json .raven/traces.3730413411/54.itf.json .raven/traces.3730413411/55.itf.json .raven/traces.3730413411/56.itf.json .raven/traces.3730413411/57.itf.json .raven/traces.3730413411/58.itf.json .raven/traces.3730413411/59.itf.json .raven/traces.3730413411/6.itf.json .raven/traces.3730413411/60.itf.json .raven/traces.3730413411/61.itf.json .raven/traces.3730413411/62.itf.json .raven/traces.3730413411/63.itf.json .raven/traces.3730413411/64.itf.json .raven/traces.3730413411/65.itf.json .raven/traces.3730413411/66.itf.json .raven/traces.3730413411/67.itf.json .raven/traces.3730413411/68.itf.json .raven/traces.3730413411/69.itf.json .raven/traces.3730413411/7.itf.json .raven/traces.3730413411/70.itf.json .raven/traces.3730413411/71.itf.json .raven/traces.3730413411/72.itf.json .raven/traces.3730413411/73.itf.json .raven/traces.3730413411/74.itf.json .raven/traces.3730413411/75.itf.json .raven/traces.3730413411/76.itf.json .raven/traces.3730413411/77.itf.json .raven/traces.3730413411/78.itf.json .raven/traces.3730413411/79.itf.json .raven/traces.3730413411/8.itf.json .raven/traces.3730413411/80.itf.json .raven/traces.3730413411/81.itf.json .raven/traces.3730413411/82.itf.json .raven/traces.3730413411/83.itf.json .raven/traces.3730413411/84.itf.json .raven/traces.3730413411/85.itf.json .raven/traces.3730413411/86.itf.json .raven/traces.3730413411/87.itf.json .raven/traces.3730413411/88.itf.json .raven/traces.3730413411/89.itf.json .raven/traces.3730413411/9.itf.json .raven/traces.3730413411/90.itf.json .raven/traces.3730413411/91.itf.json .raven/traces.3730413411/92.itf.json .raven/traces.3730413411/93.itf.json .raven/traces.3730413411/94.itf.json .raven/traces.3730413411/95.itf.json .raven/traces.3730413411/96.itf.json .raven/traces.3730413411/97.itf.json .raven/traces.3730413411/98.itf.json .raven/traces.3730413411/99.itf.json` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay.random-speed.log` |
| PASS | replay | `positive coverage for all 20 cases (.raven/noko-flowrun/check.bz9lz2nf/coverage.json)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay.note-008.log` |
| PASS | replay-negative | `clean fanout_two_run (before the used control) replayed: .raven/noko-flowrun/check.bz9lz2nf/replay-logs/fanout_two_run.used.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-009.log` |
| PASS | replay-negative | `fanout_two_run: mutating used at step 6 is rejected with 'field used: expected 5 actual 4' (mutant log .raven/noko-flowrun/check.bz9lz2nf/replay-logs/fanout_two_run.used.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-010.log` |
| PASS | replay-negative | `clean fanout_two_run (before the joins control) replayed: .raven/noko-flowrun/check.bz9lz2nf/replay-logs/fanout_two_run.joins.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-011.log` |
| PASS | replay-negative | `fanout_two_run: mutating joins at step 11 is rejected with 'field joins: expected 0 actual 1' (mutant log .raven/noko-flowrun/check.bz9lz2nf/replay-logs/fanout_two_run.joins.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-012.log` |
| PASS | replay-negative | `clean terminal_run (before the cause control) replayed: .raven/noko-flowrun/check.bz9lz2nf/replay-logs/terminal_run.cause.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-013.log` |
| PASS | replay-negative | `terminal_run: mutating cause at step 2 is rejected with 'field cause: expected timeout actual cancelled' (mutant log .raven/noko-flowrun/check.bz9lz2nf/replay-logs/terminal_run.cause.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-014.log` |
| PASS | replay-negative | `clean bad_ticket_run (before the acc control) replayed: .raven/noko-flowrun/check.bz9lz2nf/replay-logs/bad_ticket_run.acc.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-015.log` |
| PASS | replay-negative | `bad_ticket_run: mutating acc at step 2 is rejected with 'field acc: expected true actual false' (mutant log .raven/noko-flowrun/check.bz9lz2nf/replay-logs/bad_ticket_run.acc.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-016.log` |
| PASS | replay-negative | `clean green_run (before the ready control) replayed: .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green_run.ready.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-017.log` |
| PASS | replay-negative | `green_run: mutating ready at step 2 is rejected with 'field ready: expected 2 actual 1' (mutant log .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green_run.ready.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-018.log` |
| PASS | replay-negative | `clean green_run before 'missing-observation' replayed: .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.missing-observation.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-019.log` |
| PASS | replay-negative | `malformed trace 'missing-observation' rejected (exit 1, DECODE; mutant log .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.missing-observation.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-020.log` |
| PASS | replay-negative | `clean green_run before 'surplus-variable' replayed: .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.surplus-variable.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-021.log` |
| PASS | replay-negative | `malformed trace 'surplus-variable' rejected (exit 1, DECODE; mutant log .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.surplus-variable.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-022.log` |
| PASS | replay-negative | `clean green_run before 'unknown-operation' replayed: .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.unknown-operation.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-023.log` |
| PASS | replay-negative | `malformed trace 'unknown-operation' rejected (exit 1, DECODE; mutant log .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.unknown-operation.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-024.log` |
| PASS | replay-negative | `clean green_run before 'out-of-alphabet' replayed: .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.out-of-alphabet.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-025.log` |
| PASS | replay-negative | `malformed trace 'out-of-alphabet' rejected (exit 1, DECODE; mutant log .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.out-of-alphabet.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-026.log` |
| PASS | replay-negative | `clean green_run before 'empty-run' replayed: .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.empty-run.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-027.log` |
| PASS | replay-negative | `malformed trace 'empty-run' rejected (exit 1, BAD_TRACE; mutant log .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.empty-run.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-028.log` |
| PASS | replay-negative | `clean green_run before 'trailing-junk' replayed: .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.trailing-junk.clean.itf.json.log` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-029.log` |
| PASS | replay-negative | `malformed trace 'trailing-junk' rejected (exit 1, PARSE; mutant log .raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.trailing-junk.mutant.itf.json.log)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/replay-negative.note-030.log` |
| PASS | odin-check | `odin check odin/flowrun -no-entry-point -vet -vet-packages:flowrun` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/odin-check.package.log` |
| PASS | deps | `~/.local/share/mise/installs/python/3.13.18/bin/python .agents/skills/odin-package-design/scripts/deps.py odin/flowrun --require odin/flowgraph --require odin/adapter --require vendor/miko/agent --forbid odin/cmd --forbid odin/flowapi --forbid odin/aicli --forbid odin/pdfcli --forbid odin/cliargs` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/deps.flowrun.log` |
| PASS | deps | `~/.local/share/mise/installs/python/3.13.18/bin/python .agents/skills/odin-package-design/scripts/deps.py odin/cmd/noko --require odin/flowrun --require odin/flowgraph --require odin/pdfcli --require odin/aicli` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/deps.noko.log` |
| PASS | native-debug | `odin test odin/flowrun -vet -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -custom-attribute:raven_checked,raven_wrap -out:.raven/noko-flowrun/check.bz9lz2nf/native-debug` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/native-debug.odin-test.log` |
| PASS | native-speed | `odin test odin/flowrun -vet -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -custom-attribute:raven_checked,raven_wrap -out:.raven/noko-flowrun/check.bz9lz2nf/native-speed` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/native-speed.odin-test.log` |
| PASS | build-debug | `odin build odin/cmd/noko -vet -vet-packages:main,flowrun,flowgraph,aicli,pdfcli,flowapi -debug -out:.raven/noko-flowrun/check.bz9lz2nf/noko-debug` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/build-debug.odin-build.log` |
| PASS | build-speed | `odin build odin/cmd/noko -vet -vet-packages:main,flowrun,flowgraph,aicli,pdfcli,flowapi -o:speed -out:.raven/noko-flowrun/check.bz9lz2nf/noko-speed` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/build-speed.odin-build.log` |
| PASS | cli-debug | `~/.local/share/mise/installs/python/3.13.18/bin/python -B odin/flowrun/tests/check.py .raven/noko-flowrun/check.bz9lz2nf/noko-debug` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/cli-debug.workflow-run.log` |
| PASS | cli-debug | `~/.local/share/mise/installs/python/3.13.18/bin/python -B tests/workflow_run.py .raven/noko-flowrun/check.bz9lz2nf/noko-debug` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/cli-debug.local.log` |
| PASS | cli-speed | `~/.local/share/mise/installs/python/3.13.18/bin/python -B odin/flowrun/tests/check.py .raven/noko-flowrun/check.bz9lz2nf/noko-speed` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/cli-speed.workflow-run.log` |
| PASS | cli-speed | `~/.local/share/mise/installs/python/3.13.18/bin/python -B tests/workflow_run.py .raven/noko-flowrun/check.bz9lz2nf/noko-speed` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/cli-speed.local.log` |
| PASS | preserve | `~/.local/share/mise/installs/python/3.13.18/bin/python -B odin/flowgraph/tests/check.py .raven/noko-flowrun/check.bz9lz2nf/noko-speed` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/preserve.flowgraph.log` |
| PASS | preserve | `~/.local/share/mise/installs/python/3.13.18/bin/python -B odin/aicli/tests/check.py .raven/noko-flowrun/check.bz9lz2nf/noko-speed` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/preserve.aicli.log` |
| PASS | preserve | `~/.local/share/mise/installs/python/3.13.18/bin/python -B odin/pdfcli/tests/check.py .raven/noko-flowrun/check.bz9lz2nf/noko-speed` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/preserve.pdfcli.log` |
| PASS | preserve | `noko workflow --help bytes unchanged` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/preserve.note-031.log` |
| PASS | preserve | `noko workflow serve --help is byte-identical to the golden (776 bytes)` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/preserve.note-032.log` |
| PASS | preserve | `noko --version still exits 0 with output and no stderr` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/preserve.note-033.log` |
| PASS | preserve | `noko pdf --help still exits 0 with output and no stderr` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/preserve.note-034.log` |
| PASS | preserve | `noko ai --help still exits 0 with output and no stderr` | 0 | `.raven/noko-flowrun/check.bz9lz2nf/preserve.note-035.log` |

## Negative-control logs (clean before every mutant)

* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/fanout_two_run.used.clean.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/fanout_two_run.used.mutant.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/fanout_two_run.joins.clean.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/fanout_two_run.joins.mutant.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/terminal_run.cause.clean.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/terminal_run.cause.mutant.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/bad_ticket_run.acc.clean.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/bad_ticket_run.acc.mutant.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green_run.ready.clean.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green_run.ready.mutant.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.missing-observation.clean.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.missing-observation.mutant.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.surplus-variable.clean.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.surplus-variable.mutant.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.unknown-operation.clean.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.unknown-operation.mutant.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.out-of-alphabet.clean.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.out-of-alphabet.mutant.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.empty-run.clean.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.empty-run.mutant.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.trailing-junk.clean.itf.json.log`
* `.raven/noko-flowrun/check.bz9lz2nf/replay-logs/green.trailing-junk.mutant.itf.json.log`

CLI oracle controls (clean case, then one mutation) print `CLEAN` and `MUTANT` lines
in the `cli-debug`/`cli-speed` `workflow-run` logs above.
