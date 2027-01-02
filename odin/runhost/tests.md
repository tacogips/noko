# Runhost verification record

Gate: `mise exec -- python3 -B odin/runhost/check.py` from the repository
root, foreground, strict exit status (0 only when every stage passes; a
failed stage exits 1 and its complete log stays beside `summary.log`).
Scratch, traces and binaries live under `.raven/runhost/check.XXXX`.
Seed `12345` for every Quint stage. No stage invokes `mise run test`;
the coordinator owns full-suite integration (observed separately by the
test stage and recorded in `implementation.md`).

## Stages

| Stage | Evidence |
|---|---|
| design-proof | `scripts/verify-design.sh runhost check` (Lean proof + axiom audit; `proofs/Runhost.lean` is never edited by checks) |
| deps-runhost | `deps.py odin/runhost` requires flowrun/runstate/runstore, forbids flowapi/cmd |
| deps-noko | `deps.py odin/cmd/noko` requires runhost/flowrun/flowgraph/pdfcli/aicli/flowapi |
| visibility-*-probe | external probe compiles against `process_main`/`consume_start`/`matches_reply` only; a probe naming `advance`/`walk_root`/`Session` must fail compilation |
| semantic-* | pristine -> single-mutant -> restored controls for missing acknowledgement, stale attempt, double consume, reordered join and expiry equality |
| flowrun-native | `odin test odin/flowrun` (pool/grant regressions) inside the runhost gate |
| runstore-native | `odin test odin/runstore` inside the runhost gate: Unknown_Commit resolution on both sides of rename, including create (`resolve` Selected/Not_Selected, `resolve_initial` Selected/Incomplete) |
| driver-*-build | crash-driver binary (`odin/runhost/tests/driver`, `-define:RUNHOST_DRIVER=true`): test-only barriers stop at After_Create/After_Reserve/After_Dispatch/After_Result_Sync/After_Receipt_Commit (optional `:N` occurrence) and fake boot/clock on takeover |
| tools | standalone Mach-O quint 0.35.0 on PATH (ahead of any Node shim) and pinned `.raven/raven`; missing tools fail |
| quint-check | `raven quint check odin/runhost/model.qnt` |
| quint-test | `quint test --match _run$ --backend rust --seed=12345`: exactly 13 directed traces (happy, noack, crash_after_start, crash_reserved, stale_reply, refuse_start, double_consume, cancel, lost_reply, fanout, fanout_overlap, expiry, takeover) |
| quint-run | `quint run --invariant=safe --max-samples=1000 --max-steps=40 --seed=12345 --backend rust` |
| random-traces | `raven quint simulate model.qnt safe 120 40 12345`: 120 nonempty ITF traces |
| replay-build / replay-speed-build | `odin build odin/runhost/replay -vet` in debug and speed |
| replay-directed-{debug,speed} | ITF replay of the 13 directed traces through production `runhost.consume_start` / `runhost.matches_reply`; oracle `Replayed 13 traces (runhost) leaks=0 bad_frees=0` |
| replay-random-{debug,speed} | same oracle for the 120 random traces |
| replay-coverage | positive hits for every op accepted/refused, all four terminal causes (succeeded, cancelled, ambiguous, timeout), uncertain and launched states |
| replay-negative* | pristine-before-mutant controls: each semantic mutant (launches, cause, acc, uncertain, recover-launches) first replays its exact pristine trace clean, then is rejected at the predicted step with the predicted field diff; malformed traces (missing observation, surplus variable, unknown operation, out-of-alphabet integer, empty run, trailing junk) rejected with their decode kind. Every replay keeps its command, exit and complete log under `replay-logs/` |
| differential | Python recomputation of the grant-fingerprint, policy-digest and result-name SHA-256 preimages from `design.md`, compared against the goldens asserted by the Odin `differential_golden_hashes` test; either side drifting fails |
| alloc-failure | one test binary, running exactly `runhost.allocation_failure_is_clean` with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`: it injects a failure at each provisioning allocation inside `execute` and requires a clean `out_of_memory` (or plain missing-root) report with all blocks released, plus a no-injection control |
| native suite | not a stage of this check. `tests/runhost_native.py` owns it and runs first in `test:runhost`: every `@(test)` of the package except the three driver-only `cut_*` tests (`verify:progress-cuts`), `-vet`, tracking allocator, compared by name. The default run's `-o:none` build uses plain `fsync` for the device flush; the release run keeps `F_FULLFSYNC` |
| build-debug / build-speed | production `odin/cmd/noko` linked in both modes |
| cli-debug / cli-speed | `odin/runhost/tests/check.py`: 202 real-CLI process checks per mode (admission + exact launch record, crash-after-dispatch ambiguity, reverse-order fanout, busy/duplicate/crash-after-marker cancel, two-agent cancel-at-settlement, SIGINT/SIGTERM/SIGHUP, lost/bad-protocol/cleanup-failure replies, width-1 crash-after-child-0, faster-failure race, repeated equal items, 8 admitted / 9 refused items, deadline, ID reuse, host privacy, corrupt-frame/swapped-blob/symlink/FIFO/hardlink storage negatives) |
| flowrun-cli-debug | standalone `odin/flowrun/tests/check.py` against the same debug binary (standalone behavior preserved) |

## Model scope

`model.qnt` models the pure coordinator decisions only: acknowledged-
dispatch minting, one-use `consume_start`, full-field `matches_reply`
fencing, crash/recovery cuts, unsigned expiry/cancel refusals and
terminal absorption, with two owners (tokens, including takeover),
attempts 1–3, two fanout items settling in either order behind an
ordered join, and a computed sample clock (`lastMs <= now < deadline`)
making expiry equality exact. Revision advances per dispatch; no
fixed revision constant is assumed. `safe` is written from the design text over the recorded
history/frozen witnesses and never calls the transition guards.
Journal IO, lock/clock OS calls, threads, allocation and the Miko
adapter are out of model scope and covered by the native and process
stages above. The Lean proof (`proofs/Runhost.lean`) is unchanged.

## Remaining gaps (outside this gate)

Crash cuts after create, after Reserve, after Dispatch, after result
sync and after receipt commit are exercised end-to-end by the crash
driver (each stop leaves the transactionally correct persisted
state and the exact recovery outcome); corrupt frames, swapped
blobs, ACL/symlink/hardlink/FIFO roots, EPIPE, boot change, clock
regression and exact expiry likewise have process fixtures, with
short-IO/full-disk/failed-sync negatives covered by the
runstate/runstore/flowrun package suites. Worker exec failure and
in-flight allocation failure are covered by process and package
fixtures respectively; descriptor/thread-count equality is covered
by pool join-once evidence in the flowrun suite, not counted
directly here. RC1–RC7 consumers, P6 service gates, GraphQL/catalog joins and
the five named exclusions stay open as recorded in `design.md` §Migration
evidence and `implementation.md`; no journey is closed by this gate.
Only the independent command and review gates can accept the stage.
