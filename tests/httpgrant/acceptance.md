# Gate A acceptance matrix

Scope: `docs/migration/noko-workflow-http-grants.md` and `docs/migration/noko-grant-durable-host.md`, Gate A only. Gate B (workflow CLI positive runs, fixture broker channel, `HTTP_WORKFLOW_FIXTURE`) is a separate future authorized fixture and is **not** claimed or closed here. No CLI functionality is added.

Entry point: `mise run --jobs 1 verify:workflow-http`. It runs the older turnprofile steps, then `python -B tests/httpgrant/host_check.py`. Evidence goes to `.raven/workflow-http-check/run.*` (one complete log per command with its exit status, `summary.json`) and `.raven/httpgrant-check/run.*` (ITF traces, replay results, seeded coverage). Every binary and scratch file lives in the owned `RAVEN_RUN_DIR`. A missing log line, test count, binary or stage is a named failure. A run is evidence only when `summary.json` lists every stage as completed and has no failures.

| Obligation (doc) | Check | Stage / file | Pass condition |
| --- | --- | --- | --- |
| Lean trace theorem, bounds, witnesses, no admits or new axioms | `raven lean prove odin/httpgrant/proofs/TurnLedger.lean` plus axiom audit | `lean` | exit 0; every `#print axioms` target reported; only `propext`, `Classical.choice`, `Quot.sound`; no `sorry`, `admit` or `axiom` text |
| Independent Quint model, init and every action input, witnesses, seeds | `tests/httpgrant/model_check.py` | `model` | its own pass line; seeds 12345, 20260101, 7; summary without failures |
| Replay against production admission, reservation, lifecycle | same driver, debug and speed builds must agree byte for byte | `model` | see `replay.md` |
| Mutants (workspace, endpoint, generation, expiry equality, double issue, uncertainty, reopen retry, publish after stop) diverge at the intended step and restore byte identical | same driver, ten mutants | `model` | see `replay.md` |
| Public consumers compile and run | `tests/httpgrant/consumer`, `tests/turnprofile_consumer`, both builds | `consumers` | exit 0 and the success line |
| Negative private-import probes | `dispatch_with`, `Hooks`, `check_authority`, `http_request_shape` from an outside package, paired with a public control `hg.issue` that differs only in the symbol | `negative` | control compiles; each probe exits 1 and the error names the symbol |
| Real native allocator tests, debug and `-o:speed` | `odin test` with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, one thread, for agentpolicy, turnprofile, adapter, httpturns, httpgrant, flowrun, flowusage, runhost | `native` | exit 0, "All tests were successful", finished count at least the `@(test)` count declared in the package directory |
| Standalone and durable execution assertions behind `ODIN_TEST` | `flowrun.turns_run_through_the_real_darwin_host_settles_once` and `runhost.http_activated_synthetic_grant_runs_once_and_collects_once` run alone with `ODIN_TEST_NAMES` in both builds | `native` | exactly 1 test finished |
| Transitive package boundaries | `deps.py` per package (turnprofile, httpgrant, flowusage, agentpolicy, adapter, httpturns, flowrun, runhost) plus `verify:packages` dependency | `imports` | exit 0 with the require and forbid lists in `host_check.py` |
| Vendor pins | each of `vendor/miko`, `vendor/odin-http-client` is a gitlink at HEAD, checked out at that commit, clean. Nothing is changed | `vendors` | equality and empty status |
| Shipping CLI denial, both builds | the form of the doc (standalone, durable `--store` prefix, loopback endpoint, descriptors alone) with a pipe pair as `--broker-fd` and `--revoke-fd`, empty environment | `cli` | non zero exit; synthetic sentinel not in stdout or stderr; no result on stdout; the bytes written into both pipes are still unread afterwards; no store created |
| Legacy command regressions | `noko version` exit 0, bare `noko workflow run` still fails with its usage and never mentions a broker; existing `test:flowrun`, `test:runhost`, `verify:http-turns` and the other gates are untouched | `cli` and existing tasks | as listed |
| Durable and standalone host tables of `noko-grant-durable-host.md` (manifest, clock, admission refusal, shipping transport, activated rows, races, crash and reopen, ownership) | native tests `runhost/http_host_test.odin`, `flowrun/turns_darwin_test.odin`, `flowusage/turn_test.odin`, `agentpolicy/admission_http_test.odin` | `native` | the whole suites pass |

## Residual evidence gaps (reported, not hidden)

1. The task text names 82 directed traces. `model_check.py` asserts 89 witness names, 82 agreed on an early run and witnesses were added after (`replay.md`, whose own counts are not fully consistent). The stricter count is the one enforced. This matrix does not restate the count itself.
2. `host_check.py` requires `finished >= declared @(test)`. Tests inside a `when` block that is false on this platform would make the declared count too high and fail the gate, never pass it. That fails closed.
3. Native tests are the only evidence that the production durable `Dispatch` commit and `BINDING_MAGIC_V4` agree with the ITF model. `replay.md` states that the replay uses `ledger_fence` and a fresh ledger as the reopen stand-in. A host ITF replay through `runhost.execute_with_turns` is not present and is not claimed.
4. Shipping CLI denial shows the current forms fail closed because the parsers do not know them. It does not prove that the future `--broker-fd` parser reads nothing before denial. That belongs to Gate B, with the `HTTP_WORKFLOW_FIXTURE` build and fixture strings absent from shipping binaries.
5. No Gate B positive CLI run, wire authentication check or one POST count through a real binary exists. Gate A closure does not imply CLI support.
6. The `verify:http-turns` integration is later work and is not run by this task. Existing `test:agentpolicy`, `test:adapter`, `test:flowrun`, `test:runhost` keep their own extra checks (fixtures, Quint replays) and are not replaced by the native runs here.
7. `host_check.py` has not been executed by its author. The first foreground run decides every claim above.
