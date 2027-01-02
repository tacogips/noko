# Window verification reuse

First design at `14d2441f163e00dcc4eacc37d1e95ffb72e098a3`. **Design approved by Neon; acceptance is open until the runs below and the final review.** The supplied serial baseline for durable, fanout and discovery including dependencies is 2343.65 s. Measure the same scope after implementation. No speedup is assumed.

## Command contract

Use one small standard-library Python planner and serial executor in `tests/window_verification/`. Each mise entry invokes it with a literal selector via the existing Raven builds wrapper from checkout root. Both standalone gates and the combined gate retain `noko:raven`, `verify:packages` and `build:hako-sqlite`. In `tasks.test.depends` replace fanout with combined and remove durable, preserving every other entry in order. Leave discovery and its distinct `build:noko` vet list and speed binary untouched.

The matrix counts real operations per invocation. D and F are standalone, W is combined, Q is quick. Paths below are checkout-relative or relative to the fresh Raven work directory. Python checks use `python -B`.

| Operation | D | F | W | Q |
|---|---:|---:|---:|---:|
| Require runstate window.odin and window_test.odin | 2 | 0 | 2 | 0 |
| Require flowcore window.odin and window_test.odin | 0 | 2 | 2 | 0 |
| Package design deps.py for runstate (requires flowcore, forbids flowrun and adapter) and runstore | 2 | 0 | 2 | 0 |
| durable_window/unit_check.py window-unit, counted Odin children | 8 | 0 | 8 | 4 |
| Full runstate, runstore, runhost | 6 | 0 | 6 | 0 |
| Full flowplan/local | 2 | 2 | 2 | 0 |
| Focused flowcore, original ordered 11 names | 0 | 2 | 2 | 1 |
| Full flowcore, flowrun, flowplan, planhost, planhost/cli | 0 | 10 | 10 | 0 |
| Runstate Window.lean source guard, Raven prove and audit as one gate | 1 | 0 | 1 | 0 |
| tests/durable_window/model_check.py | 1 | 0 | 1 | 0 |
| Production noko debug and speed | 2 | 2 | 2 | 0 |
| Driver noko debug and speed | 2 | 0 | 2 | 0 |
| tests/durable_window/cli_check.py, production pair (2353) | 1 | 0 | 1 | 0 |
| tests/durable_window/staged_check.py, production pair (373) | 1 | 0 | 1 | 0 |
| tests/durable_window/fault_check.py, driver pair (1297) | 1 | 0 | 1 | 0 |
| tests/fanout_window/check.py, production pair (419) | 0 | 1 | 1 | 0 |
| odin/flowrun/window_replay/check.py | 0 | 1 | 1 | 0 |

Each full test expands to `odin test odin/P -vet -o:M [attributes] -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:WORK/B-M` for M = none, speed and B = package basename. Both flowrun forms alone include `-custom-attribute:raven_checked,raven_wrap`. Focused forms run flowcore, which takes no attributes, insert `-define:ODIN_TEST_NAMES=LIST` before output and use B = window. Retain absolute package arguments and fresh per-invocation fixture cwd with empty .raven for full runstore/runhost and all durable counted children, including their existing window-unit outputs. Other tests run at root.

Build with `odin build odin/cmd/noko -vet -vet-packages:main,tui MODE [driver] -out:WORK/VARIANT/noko`. Pair order for every script is debug (`-debug`), speed (`-o:speed`). Only driver-debug and driver-speed add `-define:RUNHOST_DRIVER=true`. Require fresh destinations and successful producers before consumption.

**Exact multiset delta** for original checks, after mapping only fresh run and fixture identities to logical slots, is D + F minus W = one production debug build, one production speed build, one full local none test and one full local speed test as expanded above. W minus (D + F) is empty. Full tests go from 20 to 18, focused stay at 10, builds go from six to four. One Raven wrapper replaces two. Add one independent plan self-check to W outside that accounting.

## Execution and isolation

Construct ordered argv records directly from common factories, retaining each recipe's order. W walks D then F within one Raven run. Only the four named repeated slots may reference an earlier success. Require identical ordered argv, output role, root cwd, toolchain, environment, unchanged inputs and isolation needs. Reject conflicting definitions or output collisions before execution. Keep distinct work distinct even if labels match. No shell parsing, recipe rewriting, generic deduplication, timestamps, persistent plans or cross-run lookup.

Preserve both boundary checks with required flowcore for runstate and runstate for runstore, each forbidding flowrun, adapter, flowapi, cmd and vendor/raven. Preserve the runstate proof's line-comment stripping, forbidden words, combined log and exact positive theorem-count axiom audit regex. Invoke both model scripts intact, including all native checks, Lean audits, Quint witnesses, random traces, replay, visibility and dependency defenses, negative controls and mutants. Fail immediately on launch, exit, guard or audit failure. Forward diagnostics and time each operation with a monotonic clock even on failure, printing logical phase, suite, mode where applicable, elapsed seconds and outcome without recording private paths.

Use the active private Raven directory for all runner outputs and fixtures and inherit isolated temp settings per AGENTS. Two existing limits need explicit Neon review. Fanout replay owns fresh `.raven/noko-window-replay/check.*` scratch independently of the outer run and bundles Lean and Quint in one process. Report its inclusive Lean + Quint + replay time, alongside separate durable Lean and Quint/model times, individual CLI compilation modes, each process suite and unit timings. Durable counted full execution likewise spans both modes. If separate internal timings or relocation of existing script scratch are mandatory, keep the design open for scope resolution. Do not patch, intercept or split those scripts.

## Quick selection

`mise run --jobs 1 test:window-quick` uses Raven and required native prerequisites only. Add an optional debug-only argument to unit_check.py preserving its default two modes and existing scan of sorted window*_test.odin files. Require unique counts runstate 14, runhost 50, runstore 11 and local 10. Run the original ordered fanout list from HEAD once with -o:none, checking each qualified name occurs exactly once among annotated tests in flowcore/window_test.odin. That file has 12 tests. Exclude window_stale_receipts_never_authorize_more_work from the focused list and retain it in full flowcore, with window_run_test.odin in full flowrun. Reject malformed discovery, missing or duplicate selections, errors, skips and absent, repeated or wrong finished summaries. Require one successful exact count per package, 96 total, with vet, fatal bad memory and one thread. Quick omits speed, full packages, boundary gates, proofs, models, CLI builds and process suites. Never depend on quick for release.

## Implementation

Neon approved the design. `tests/window_verification/plan.py` holds the command records, `run.py` executes them and `check.py` is the independent check that `verify:windows` runs first. A reused slot stays in the plan as a `reuse` record. It runs nothing and fails unless the earlier record succeeded and the `.odin` files under `odin` and `vendor` are unchanged since before that run. Each record prints `window-verify: SECONDSs ok|FAIL PHASE`.

## Acceptance and review

Run `mise run --jobs 1 verify:durable-window` or `mise run --jobs 1 verify:fanout-window` for just that column, omitting sibling-only work. `mise run --jobs 1 verify:windows` covers both. Discovery remains separate.

Before real W work, compare all four plans against independent pinned expectations for argv, selectors, cwd, output ownership, ordering and multiplicity using counters and a recording executor. Keep the oracle independent of planner factories. Exercise changed flags, names, inputs and fixture policy, dropped or extra commands, illegal merges, output collisions, missing, reversed or substituted binary pairs for each script, failed builds and child errors with no later calls. Exercise scan and summary failures including equal-count name substitutions, duplicate names, skipped tests and nonzero status with a plausible count. Controls supplement real execution.

Neon must explicitly review equivalence against HEAD, allowed scope, isolation, missing or skipped tests and name/output collisions before implementation and at final review. Limit edits to this design, mise.toml, the optional unit selector and focused runner/tests. No other changes.

Coordinator alone runs the supplied diff check, pinned TOML/dependency/aggregate and file-scope check, quick, then `mise run --jobs 1 verify:windows ::: verify:discovery` once. Require complete logs with paths and final exits, all four process summaries totaling 4442 with zero failures, count and audit evidence, phase durations and serial elapsed time including dependencies. Missing evidence leaves acceptance open.
