APPROVED

# Implementation review (round 3): `odin/flowrun` (`noko workflow run`)

Independent final review of `odin/flowrun` and `odin/cmd/noko/main.odin`
against `odin/flowrun/design.md` (approved SHA-256 `418962ce…`),
`odin/flowrun/design-review.md` (`APPROVED`), `odin/flowrun/proofs/Flowrun.lean`
(approved SHA-256 `71c6ac4c…`), the Rust reference snapshot under
`.raven/noko-flowrun-reference/crates/core`
(`3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`), prior `review-loop.md` findings
(rounds 1 and 2), `odin/flowrun/check.py`, `odin/flowrun/tests/check.py`,
`odin/flowrun/tests.md`, and `.raven/noko-flowrun-check.log`.

## Verdict

`approved: true` — All acceptance criteria and every finding from rounds 1 and 2
are satisfied and verified cleanly with zero unresolved issues.

## Round 2 findings verified resolved

1. **Default generation of `odin/flowrun/tests.md` and updated `odin/flowrun/implementation.md`:**
   - `odin/flowrun/check.py:574-583` now writes `odin/flowrun/tests.md` by
     default whenever a complete green run completes (`code == 0`, zero failures,
     zero skipped stages), keeping `--write-tests-md` for compatibility and
     providing `--no-write-tests-md` to opt out.
   - `odin/flowrun/tests.md` is present and matches the latest complete green
     run (`.raven/noko-flowrun/check.aipu0xvm`), recording exact commands, seed
     `12345`, trace/test/check counts (`7` directed, `120` random x `40` steps,
     `39` native tests in debug and `-o:speed`, `1175` CLI checks in debug and
     `-o:speed`), all `20` positive replay coverage counts (`coverage.json`),
     complete log paths for all 63 checks, and all 22 clean/mutant replay
     control log paths plus CLI oracle control references.
   - `odin/flowrun/implementation.md:49-62` no longer contains stale "nothing
     below has been compiled or run" / "Known unverified assumptions" claims and
     accurately points to `odin/flowrun/tests.md` and
     `.raven/noko-flowrun-check.log` as the authoritative verification record.
2. **Exact rejection kinds for malformed-trace negative controls (`odin/flowrun/check.py:399-400`):**
   - `empty-run` now asserts exact rejection kind `"BAD_TRACE"` (verified in
     `.raven/noko-flowrun/check.aipu0xvm/replay-logs/green.empty-run.mutant.itf.json.log`:
     `step 0 action - kind BAD_TRACE`, `detail: missing states`, exit `1`).
   - `trailing-junk` now asserts exact rejection kind `"PARSE"` (verified in
     `.raven/noko-flowrun/check.aipu0xvm/replay-logs/green.trailing-junk.mutant.itf.json.log`:
     `step 0 action - kind PARSE`, `detail: Trailing_Data`, exit `1`).

## Independent audit summary

- **Design & Rust parity:**
  - `odin/cmd/noko/main.odin:27-29` adds only the exact
    `len(args) >= 3 && args[1] == "workflow" && args[2] == "run"` dispatch to
    `flowrun.process_main(args[3:])` before the `workflow` fallback, preserving
    `workflow serve`, `workflow inspect`, `workflow --help`, `pdf`, `ai`,
    `--version`, and the `DISCOVERY` suffix unchanged.
  - `decide.odin` enforces options-before-FILE, single occurrence, exact decimal
    bounds (`1..256` steps, `1..86_399_000` ms), all-or-none launcher grant
    group, absolute UTF-8 path caps (`4096`/`1023`/`4096`), and ASCII model
    regex without opening any file on `--help` or syntax errors.
  - `plan.odin` runs whole-snapshot `flowgraph.scan_json` (strict UTF-8, depth
    64, 1 MiB cap) before closed `noko-local-v1` decoding with escape decoding
    before comparing keys, bitmask rejection of duplicate or unknown keys, distinct
    static possible-edge acyclicity (Kahn) and reachability (DFS) checks, strict
    worker/join role isolation (including from join sources), and immediate
    release/zeroing of the snapshot buffer after compilation.
  - `host_darwin.odin` invokes only `adapter.run_claude_step` with fresh
    per-attempt `adapter.authorize(identity, .Claude_Code, .Deny_All)`,
    `.NoTools`, caller `HOME` + `PATH=/usr/bin:/bin`, no workflow-sourced
    executable/env/tools, strict outcome mapping (`reason == .None`,
    `evidence == adapter.ALL_EVIDENCE`, `!cleanup_failed`, `text_valid`), and
    `adapter.free_step_outcome`.
- **Proof & model correspondence:**
  - Approved digests verified unchanged: `odin/flowrun/design.md`
    (`418962ce1e4c14a8a97d121732683cc55a2f84d4cbd0a520457b7f070f621ee6`) and
    `odin/flowrun/proofs/Flowrun.lean`
    (`71c6ac4cb7f22464e0903fae2fd18b4a865a615643359bb85b6e61133555a18f`);
    `design-review.md` starts with `APPROVED`.
  - `machine.odin` mirrors `Flowrun.lean` (`schedStep`, `canOpenBatchU32`,
    `remainingU64`) and `flowrun.qnt` (`doIssue`, `doSuccess`, `doFail`,
    `doStop`) 1-for-1, verified by `7` directed + `120` random 40-step ITF
    traces replayed through production `plan_compile`, `sched_*`, and
    `plan_route` in debug and `-o:speed` with `leaks=0 bad_frees=0` and positive
    coverage across all 20 cases.
- **Concurrency, ownership & leak hygiene:**
  - Single-writer coordinator owns `Sched`, `Runner`, `slots`, and alternating
    `196_633`-byte `cur` buffers; at most 2 joinable `core:thread` workers read
    only immutable borrowed inputs valid through `host_join`, write only to
    their own `Job` slot, and synchronize via `Release`/`Acquire` on `job.done`
    and `rn.stop`.
  - `drain()` signals stop and joins every started worker before zeroing and
    freeing `Runner`; `run_result_release` and `plan_release` are idempotent and
    zero/free with the originating allocator.
  - Native tests pass with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` in both debug
    and `-o:speed` (including exhaustive 1..4 allocation failure injection,
    post-compile and post-settlement buffer poisoning, `fail_start_at = 2` with
    a live sibling, cancellation racing completion, short I/O/EINTR/EAGAIN/EPIPE,
    and 50-cycle real-thread + 20-cycle `host_snapshot` descriptor stability).
  - Production CLI tests verify concurrent rendezvous and order-independent
    joins, fail-fast sibling termination, timeout, SIGINT/SIGTERM/SIGHUP,
    ignored SIGTERM, held pipes (`hold_pipes`) with `os.kill(-pid, 0)` group
    liveness checks, `lsof` descriptor stability, and 196,634-byte delayed
    stdout pipe delivery.

## Verification evidence inspected

- `.raven/noko-flowrun-check.log` (all three commands exited `0`):
  - `mise exec -- odin test odin/flowrun -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -custom-attribute:raven_checked,raven_wrap -out:.raven/noko-flowrun-native`:
    `Finished 39 tests in 13.67ms. All tests were successful.` (exit `0`).
  - `mise exec -- python -B odin/flowrun/check.py`: `63 passed, 0 failed, 0 skipped`
    (exit `0`; summary `.raven/noko-flowrun/check.aipu0xvm/summary.log`,
    verification record `odin/flowrun/tests.md`), including:
    - Lean proof + axiom audit (`712 declarations, 379 theorems, only propext/Classical.choice/Quot.sound`, `proof.lean.log`),
    - `sh scripts/verify-design.sh flowrun` (`proof.design-gate.log`),
    - standalone Mach-O Quint `0.35.0` `--backend rust` check/test/run/simulate (`seed 12345`, `1000` invariant samples, `7` directed + `120` nonempty random traces),
    - debug and `-o:speed` external ITF replay (`leaks=0 bad_frees=0`, positive coverage across all 20 cases in `coverage.json`),
    - 11 replay negative controls (5 semantic + 6 malformed, each preceded by its own clean replay, 22 logs under `check.aipu0xvm/replay-logs/`),
    - `odin check -vet` and `deps.py` (`odin/flowrun` depends only on `odin/flowgraph`, `odin/adapter`, `vendor/miko/*`; forbids `cmd`/`flowapi`/`aicli`/`pdfcli`/`cliargs`),
    - native tests in debug and `-o:speed` (`39` tests each, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`),
    - production CLI checks on `noko-debug` and `noko-speed` (`1175 checks, 0 failures` each, including 8 clean-before-mutant CLI/launch oracle pairs, plus 8 `tests/workflow_run.py` cases each),
    - preserved suites: `flowgraph` (`76`), `aicli` (`571`), `pdfcli` (`947`), plus exact `workflow --help`, 776-byte `workflow serve --help` golden, `--version`, `pdf --help`, and `ai --help`.
  - `mise exec -- sh scripts/verify-design.sh flowrun recheck`: exited `0`,
    `design.md`, `design-review.md`, and `proofs/Flowrun.lean` all `OK`.
- Scope confirmed clean: no unrelated Odin packages were modified and approved
  design/proof files are untouched.
