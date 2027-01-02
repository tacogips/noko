# Noko `aicli` Round 2 implementation review (`noko ai run`)

## Verdict: APPROVED

All four blocking findings (**F1–F4**) and both non-blocking observations (**F5–F6**) from Round 1 (`odin/aicli/review.md`) are resolved cleanly without altering the approved contract, proofs, Quint model, or repository scripts. Independent foreground builds, package tests, compiler-enforced encapsulation probes, replay boundary probes, process-group signal probes, and full `check.py` runs in both `-debug` and `-o:speed` all pass with exit status `0`, zero leaks, and zero bad frees.

No code, proof, model, replay, test, `design.md`, `design-review.md`, `review.md`, `mise.toml`, or file outside `odin/aicli/review-r2.md` was edited by this review. All scratch build artifacts and verification logs live under `.raven/noko-aicli/`.

---

## Round 1 Findings Resolution Audit (F1–F6)

| ID | Round 1 Finding | Status | Concrete Observed Evidence |
|---|---|---|---|
| **F1** | Dead negative-number checks for `promptLen` and `deadlineMs` in `odin/aicli/replay/main.odin` | **Resolved** | `decode_expected` (`odin/aicli/replay/main.odin:282-290`) now decodes `reqOk`, `promptLen`, and `deadlineMs` before checking `< 0`, and additionally rejects `exitCode < -1 \|\| exitCode > 255` with `DECODE`. Independently verified (`.raven/noko-aicli/review-r2-f1.log`, exit `0`): `29/29` Quint `*_run` traces replayed (`leaks=0 bad_frees=0`); `scripts/check-replay-mutation.py` rejected all `18/18` mutated/invalid traces; custom boundary probes confirmed `promptLen=-1` -> `DECODE` (`negative expected number`), `deadlineMs=-1` -> `DECODE` (`negative expected number`), `exitCode=-2` -> `DECODE` (`expected exit code out of range`), `exitCode=256` -> `DECODE` (`expected exit code out of range`), `exitCode=255` on `Start` -> `STATE_MISMATCH` (`field exit: expected 255 actual -1`), and `launches=0` on `success_run` -> `STATE_MISMATCH` (`field launches: expected`). |
| **F2** | Exported mutable `RUN_OPTIONS`/`TOP_OPTIONS` and unencapsulated internal helpers in `package aicli` | **Resolved** | `RUN_OPTIONS` and `TOP_OPTIONS` (`odin/aicli/decide.odin:24-36`) are now `@(private, rodata)`; `OPT_*`, `run_spec`, `top_spec`, `usage_decision`, `decide_top`, `find_item`, `absolute`, `decide_run` (`decide.odin:13-94`) and `diag_option_name` (`render.odin:47`) are `@(private)`. Independently verified (`.raven/noko-aicli/review-r2-probes.log`): an external package calling the public API (`decide`, `machine_init`, `machine_decide`, `render_version`) compiled cleanly with `-vet`, while all `11/11` external-package attempts to reference private symbols were rejected by `odin check`. `nm -m` on the compiled binary confirmed `_aicli::[decide.odin]::RUN_OPTIONS` and `_aicli::[decide.odin]::TOP_OPTIONS` reside in read-only `(__DATA_CONST,__const)`. |
| **F3** | Missing design-required package tests (stdin buffer OOM and forbidden direct-import scan) | **Resolved** | `odin/aicli/aicli_test.odin:878-967` adds `test_execute_stdin_buffer_allocation_failure` (failing `mem.Allocator` returning `.Out_Of_Memory`, asserting exit `1`, `0` runs, `0` reads, `disarms >= 1`, empty stdout, fixed error line, no prompt bytes leaked), `test_production_sources_have_no_forbidden_direct_imports` (`#load` across all 6 production `.odin` files rejecting `vendor/miko/{claude,process,wire}`, `core:os`, `core:net`, `core:sys/{posix,darwin}`, `core:c/libc`), and `test_option_tables_are_private_and_read_only`. Independently verified (`.raven/noko-aicli/review-r2-pkg.log`, exit `0`): `36/36` package tests pass in both `-debug` (`82.103ms`) and `-o:speed` (`15.65ms`) with `-vet` and `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (zero leaks/bad frees). Direct `grep` across all 6 production files + `cmd/main.odin` matches the allowed import set exactly. |
| **F4** | Signal-vs-EOF race in `odin/aicli/tests/check.py` stdin-wait signal test (+ hardening) | **Resolved** | `odin/aicli/tests/check.py:424-443` now checks `proc.poll() is None`, sends `sig`, waits with `proc.wait(timeout=10)` while keeping `proc.stdin` open, reads stdout/stderr, then closes `proc.stdin`. All recommended hardening items were also implemented: `syntax+stdin` with `held_open` (`check.py:212-218`), NUL byte on stdin (`check.py:221-225`), closed stdout on `--help`/`--version` (`check.py:228-234`), and process-group `-pid` check in `provider_gone` (`check.py:121-138`). Independently verified: `check.py` passed **571/571** conditions (`0` failures) against both `-debug` and `-o:speed` binaries (`.raven/noko-aicli/review-r2-exec.log`, exit `0`); a 9-iteration stdin-wait signal stress test (3× `SIGINT`/`SIGTERM`/`SIGHUP`) passed `9/9` with exit `130` and `0` launches; a grandchild process-group probe (`SIGTERM`-ignoring leader + `SIGTERM`-ignoring grandchild) confirmed leader, grandchild, and `-pgid` were all reaped on `SIGTERM` with exit `130` (`.raven/noko-aicli/review-r2-probes.log`). |
| **F5** | `detail` stderr line omitted when `m.launches > 0 && m.reason == .None` on `Unverified` | **Resolved** | `odin/aicli/run.odin:217` now writes `render_detail` whenever `m.launches > 0 && (m.reason != .None \|\| m.stop == .Unverified)`, matching `design.md` §7.2 while keeping `Output_Failed` and late-cancel `Cancelled` free of spurious `reason=None` details. Covered by `test_execute_unverified_without_reason_prints_detail` (`aicli_test.odin:971-981`) for both `unknown_outcome=true` and `cleanup_failed=true` with `reason=.None`, and verified on real binary scenarios `nostop`, `blank`, `exit7`, `maxtokens`, `denytool` (`.raven/noko-aicli/review-r2-probes.log`). |
| **F6** | Stale pre-execution status in `implementation.md` and `tests.md` | **Resolved** | Both `odin/aicli/implementation.md` and `odin/aicli/tests.md` now accurately record Round 1 and Round 2 run status, measured coordinator log paths, separate test/replay counts, and clearly state that Sonnet ran no shell commands and that `co-check.log` is the quick loop while the full gate belongs to the coordinator. The minor `argv_stop` (Odin) vs `argvStop` (Lean) naming note is documented without touching frozen `proofs/Aicli.lean`. |

---

## Verification Evidence

### Contract & File Digests (`shasum -a 256`)
Confirmed from `/Users/taco/gits/tacogips/noko`:
- **Frozen inputs unchanged from Round 1**:
  - `odin/aicli/design.md`: `b7538f90387da563e2eb92e61be090f5ef05fcb46de64b81f74f22a0f48bb880`
  - `odin/aicli/design-review.md`: `efce524507b1580c29db04310cc749923213562de209cdbf03afacb28f88cafb`
  - `odin/aicli/proofs/Aicli.lean`: `6e2176d875ffa3efea3016b010f5d28791694eade29f277047006dbf90cda92f`
  - `odin/aicli/aicli.qnt`: `1795e87a4ea08ef47c970e409f1fec9d1cc71c409106897aba006f5ecb44b44a`
  - `odin/aicli/review.md`: `7b8b2f44be18be4dd4e4e73fa5fb4580442e8093719ad561cb5b0df57cb75ebf`
- **Modified Round 2 files (matching `.raven/noko-aicli/co-check.log` and `.raven/noko-aicli/gate-r2.sha256` byte-for-byte)**:
  - `odin/aicli/aicli_test.odin`: `55c32df4ef40651f3d27919753cd5afc50d6b2a50421b4a385db5161554b4729`
  - `odin/aicli/decide.odin`: `cea1d9ffe6fcd5ef3f76ac624f67515cb6a517e846bfc37526bbb8754b4f0450`
  - `odin/aicli/render.odin`: `fa9384e873a621d3bd48e87b80b2503bba44ffac4976396fea61cf08a8d2e8c6`
  - `odin/aicli/replay/main.odin`: `148174876329c4f1880682c7d44b2ef0ada673194a4fdd6ace9f3c01cbaddab8`
  - `odin/aicli/run.odin`: `50bc538fe8e51549c1fe9f54aa948328a118397b31c3d79a8ce52d5c63b89eaf`
  - `odin/aicli/tests/check.py`: `d4b3fbdf37c8c7c74556e39fabfb8a7ef901926b688d92f81976a84e5b244e11`
- Unchanged production/fixture files (`cmd/main.odin`, `host_darwin.odin`, `machine.odin`, `types.odin`, `tests/provider.py`) also match `gate-r2.sha256` and `round1/gate.sha256`.

### Independent Foreground Verification Runs

| Check | Command / Scope | Exit | Complete Log | Summary |
|---|---|---:|---|---|
| Package boundary & Odin unit tests | `deps.py` (`odin/aicli`, `odin/aicli/cmd`), direct import grep, `odin check -vet`, `odin test` in `-debug` and `-o:speed` with `-vet -vet-packages:aicli -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` | `0` | `.raven/noko-aicli/review-r2-pkg.log` | `deps.py` clean; direct imports strictly within allowed set; `odin check` 0 warnings; **36/36** tests pass in `-debug` (`82.103ms`) and `-o:speed` (`15.65ms`), zero leaks/bad frees. |
| Executable builds & offline test suite (both modes) | Built `noko-debug`, `noko-speed`, `replay` (`-vet -vet-packages:main,aicli`) under `.raven/noko-aicli/review-r2-work.xHGFZa` and ran `odin/aicli/tests/check.py` against both binaries | `0` | `.raven/noko-aicli/review-r2-exec.log` | Both builds clean with 0 warnings; `check.py` passed **571/571** conditions (`0` failures) in `-debug` and **571/571** conditions (`0` failures) in `-o:speed`. |
| F1 Quint export, replay, mutation & boundary probes | `quint test --main=aicli --match='_run$'`, `replay` on 29 traces, `scripts/check-replay-mutation.py odin/aicli`, plus 6 targeted boundary probes (`neg-promptLen`, `neg-deadlineMs`, `exitCode=-2`, `exitCode=256`, `exitCode=255`, `launches=0`) | `0` | `.raven/noko-aicli/review-r2-f1.log` | **29/29** `*_run` passed; replayed 29 traces (`leaks=0 bad_frees=0`); **18/18** mutation/invalid traces rejected; **6/6** custom boundary probes passed (`DECODE` vs `STATE_MISMATCH` verified precisely). |
| F2 encapsulation, F4 signal/pgrp & F5 detail probes | External Odin consumer compile checks (`ext_ok` + 11 private symbol denials), `nm -m` section check, 9× stdin-wait signal stress loop, `SIGTERM`-ignoring grandchild pgrp reap test, real-binary stderr detail checks | `0` | `.raven/noko-aicli/review-r2-probes.log` | `ext_ok` passed; **11/11** private symbols compiler-rejected; `RUN_OPTIONS`/`TOP_OPTIONS` in `(__DATA_CONST,__const)`; **9/9** stdin-wait signals exited `130` with `0` launches; grandchild pgrp (`pid=53456, gc=53457, pgid=53456`) fully reaped on `SIGTERM`; `noko: detail:` present on all 5 real-binary failure scenarios. (Note: the F1 section at the top of this log failed due to missing `--match`/`{test}` CLI flags and was rerun cleanly in `review-r2-f1.log`.) |

### Coordinator Logs Inspected
- `.raven/noko-aicli/co-check.log`: digest matches current sources byte-for-byte; `36/36` Odin tests passing, `29/29` Quint `*_run` passing, `Replayed 29 traces (aicli) leaks=0 bad_frees=0`, `18/18` mutation/invalid rejections, `571/571` `check.py` conditions (`0` failures).
- `.raven/noko-aicli/probe-r2.log`: `CLI offline probe passed: 15 cases, 5 launches, 3 reaped signal cases`.
- `.raven/noko-aicli/full-r2.log`: coordinator's full `mise run test` was observed running in parallel; for `[test:aicli]` it had already completed `deps.py`, Lean axiom audit (`1135` declarations, `465` theorems, only `propext`/`Classical.choice`/`Quot.sound`) + SHA-256 `OK` on `design.md`/`design-review.md`/`proofs/Aicli.lean`, `29/29` `*_run` replays (`leaks=0 bad_frees=0`), `18/18` mutation/invalid rejections, and `100`-trace random simulation + replay (`seed 12345`, `leaks=0 bad_frees=0`), with the 1,000-sample `quint run` in progress (intentionally not duplicated here per review instructions; `aicli.qnt` is byte-identical to Round 1, which also passed 1,000×60 in `.raven/noko-aicli/round1/gate.log` and `.raven/noko-aicli/review-test-aicli.log`).

---

## Remaining Notes (Non-Blocking)

None of the items below block approval; they are recorded for completeness only:

1. **Historical Round 1 notes in `odin/aicli/implementation.md` (`lines 77–78, 129–146`)**: the lower sections still contain Round 1's pre-build checklist ("layout assumption to verify on first build", "What the first real run should look at"). The top `Verification status` section accurately distinguishes Round 1 and Round 2, so this is harmless documentation residue.
2. **`proc.stdin.close()` cleanup in `odin/aicli/tests/check.py` (`lines 433–440, 451–458`)**: `TimeoutExpired` is caught so `proc.stdin.close()` runs on both normal and timeout paths; placing it in a `try/finally` block would be marginally cleaner if an unexpected exception ever interrupted the wait.
3. **Inherited gap (unchanged, explicitly stated in `design.md` §1.1 & `implementation.md`)**: compatibility of Miko's fixed `claude` argv with a live Claude Code release remains unverified offline; all tests and proofs cover the offline fixture and contract boundary only.
