# Restore the loopback ownership fixture

This slice covers [events row 7b and instruction 16](noko-p3-events.md) only. The sole implementation file is `tests/adapters_test.py`. Keep the production code, both GraphQL harnesses, proofs, mutation controls and task definitions unchanged.

## Diagnosis

All four errors have one cause in the check. In `Transports.test_a_held_fixture_ends_with_the_owner_of_the_events_and_models_callers` (`tests/adapters_test.py:2215–2267`), the models rows cross partial announcement and refused connection with release enabled and disabled. After the real loopback attempt, the injected case raises `RuntimeError("synthetic case failure")` at lines 2233–2235. Lines 2251–2256 return the same namespace with only `ENV`, `WORK` and `cleanup` for both loads. The missing method raises `AttributeError` at `tests/graphql_models/check.py:333` while unwinding. The inner finally still calls cleanup, but the new exception masks the expected error and prevents the ownership assertions from running.

## Ownership invariant

The real models gate loads two owners at `tests/graphql_models/check.py:317–319`. Launch-profile commands at lines 208 and 230 start in their own sessions and register in `procs` (`tests/launch_profiles/check.py:88–92`). Its `drain` at lines 1009–1024 kills each group, collects output, clears the registry and returns the number of timeouts, including zero for an empty registry. Even failure in the first case, before any such spawn, takes the unconditional finally at `tests/graphql_models/check.py:330–336`.

On every exit from that try, call `lp.drain()` exactly once before calling `mc.cleanup()` exactly once. A nonzero count adds `an owner process outlived its case` to `FAILURES` (lines 31–36 and 333–334). Cleanup runs even if draining raises. It releases model fixtures and reaps its own processes (`odin/runhost/tests/model_check.py:638–652`). With callbacks returning normally, the original case exception must escape. Host collection is separate again, via the context at `tests/graphql_models/check.py:83–87`. The events caller uses its own one-shot context (`tests/graphql_events/check.py:43–52`) and has no launch-profile drain obligation.

## Change and regression controls

1. Keep all eight existing combinations and the real held process. In the models branch supply two small namespaces through `mock.patch.object(models, "load", side_effect=[mc, lp])` in load order. Keep the existing environment and work directory on `mc`, with a cleanup callback that records entry **before** calling the existing `release()`. Give `lp` a zero-argument drain that records entry and returns integer zero. It must never close the held process. Use a fresh list per row, independent of `closed`, which records actual releases only.
2. Mark the synthetic failure immediately after `gate.one` returns and before raising. Outside the existing `assertRaisesRegex`, require the exact list `["case failed", "drain", "cleanup"]` with `self.assertEqual`. This catches early, missing, repeated and reordered calls even when release is disabled. Use unittest assertions throughout so Python `-O` retains the checks. Keep events on its direct release path.
3. Preserve the first failure match (`no line in` or `no connection`), one collected host with closed streams (lines 302–308), and `held == [True]`. For a normal drain require no owner diagnostic. With release enabled keep `closed == [[]]` and `assert_released` (lines 2209–2213). With release disabled require no close, an uncollected fixture and its lock still held, then retain the expected assertion failure from `assert_released` alone. Keep the unconditional final close and registered fallback at lines 2267 and 2202 outside the observations.
4. Add one models control with a refused connection, release enabled and drain returning one. Reuse the same callbacks and assertions. Clear failures per row. Require exactly the extra owner diagnostic after the transport failure, the same exception and order, and successful actual release. This simulates a surviving launch owner without leaving a child behind. A dropped leak verdict, a transport error alone or a missing release cannot satisfy this control.
5. Demonstrate order sensitivity using the same exact-list assertion in a small local helper. Exercise it with the observed trace and, in narrow `assertRaises(AssertionError)` controls, copies with the drain deleted and with drain and cleanup exchanged. Require the unmodified trace to pass first. The expected failure must surround only the order comparison. A removed call in the real gate would produce `["case failed", "cleanup"]`, and a late call would produce `["case failed", "cleanup", "drain"]`. Neither can be detected by counting releases alone.

## Baseline and acceptance

Clean commit `0e1bb7ab678973dfb08faaa6069db1379ceba574` for both checks. The foreground runner exited 1. The completed report is `.raven/completion/verdicts-baseline4.json`.

| Check | Exit | Complete log |
| --- | --- | --- |
| `verify:verdicts` | 1 | `/Users/taco/.builds/raven/r1-noko-p3-verdicts-a2348104e7e2257c/checks.e6d8hr9o/verify-verdicts.log` |
| `verify:graphql-models` | 0 | `/Users/taco/.builds/raven/r1-noko-p3-verdicts-a2348104e7e2257c/checks.e6d8hr9o/verify-graphql-models.log` |

The 44 verdict tests passed. The first adapter run reported 87 tests with the four errors above. The shell stopped before the Python `-O` repeat (`mise.toml:5348–5358`). Printed D16 and connection diagnostics from negative controls are not additional unittest errors. The real models run checked 308 conditions with zero failures, rejected all four replay mutants and the changed expected value, then accepted clean replay. No product expectation changes.

Three earlier runner attempts at the same commit exited 1 during setup. Neither check ran in those attempts. The complete build logs were

- `/Users/taco/.builds/raven/r1-noko-p3-verdicts-a2348104e7e2257c/checks.odtw8wh_/builds.log` (private HOME changed Raven's default root)
- `/Users/taco/.builds/raven/r1-noko-p3-verdicts-a2348104e7e2257c/checks.7olo88p9/builds.log` (copied Hako output link)
- `/Users/taco/.builds/raven/r1-noko-p3-verdicts-a2348104e7e2257c/checks._8olaj2f/builds.log` (copied Hako Apalache link)

For the completed run, preserve the configured Raven build root and shared check slots before switching HOME. Temporarily set aside the copied `.raven` and `_apalache-out` symlinks under `vendor/hako` and `vendor/odin-http-client` so the normal builds generate checkout-local targets. Restore the original links on exit without changing their targets. Resolve `root=$(python3 -B scripts/odin_paths.py)` first, use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP, a fresh HOME inside it and the cached Quint evaluator. Use offline fixtures with no visible UI. Leave `ODIN_CHECK_RELEASE` unset for the repository's unoptimized mode.

Run again on the implementation commit in that environment and retain the finished report, commit, final statuses and full log paths.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:verdicts verify:graphql-models --report .raven/completion/verdicts-after.json
```

Acceptance requires both tasks to exit 0. The four failing subtests must now reach their ownership assertions in both Python invocations. The negative controls must reject their specific faults and the independent models gate must remain green. These are implementation requirements. Only the baseline was run for this design.
