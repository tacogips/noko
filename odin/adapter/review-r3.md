# Noko adapter implementation review — Round 3 (Finding F6)

## Verdict: APPROVED

Finding **F6** (Miko core `.OutOfMemory` inside `core_emit` masked as `Reason.Driver_Cancelled` / `Category.Provider_Error`) is resolved in full alignment with Opus's Round 3 amended contract (`design.md` §2 Fact 13, §4, §6 D4a & Diagnostic kind rule 1, §8 T5a & E4, §10; `design-review.md` APPROVED; `proofs/Adapter.lean` digest `3bc89c52e71c209e540d5175ef1a2b3141e44dc2cf3a46025811005079204003`).

All required verification gates — `mise run test:adapter` and `mise run test:adapter-consumer` — plus independent foreground probes covering `fail_from` `0, 1, 2` (on `Probe`, real `agent.scripted_driver`, and real `vendor/miko/claude` + offline fixture), genuine driver cancellation, D3-over-D4a precedence + `miko_kind` rule 1, and D4a replay mutation passed with exit status `0`, zero compiler warnings, zero memory leaks, and zero bad frees.

Output safety, the close obligation, genuine driver cancellation, first-cause precedence, callback reentry protection, the S10 transition property, zero adapter heap allocation, and strict package boundaries are all preserved.

No file outside `odin/adapter/` was modified by this review; this review writes only `odin/adapter/review-r3.md` (with scratch logs, traces, and probe binaries kept strictly under `.raven/noko-adapter/`).

---

## Verification Evidence

All commands were executed from `/Users/taco/gits/tacogips/noko` and polled to terminal exit with complete logs retained under `.raven/noko-adapter/`.

| Check | Command | Exit | Complete Log | Summary |
|---|---|---:|---|---|
| Adapter gate (full) | `mise run test:adapter` | `0` | `.raven/noko-adapter/review-r3-test-adapter.log` | `verify:packages` OK; `verify-design.sh` OK (`961` decls, `414` theorems, SHA-256 OK); `odin check` & `odin build replay` 0 warnings; `quint test` **25/25** `_run` passed (`2662ms`); replayed 25 traces (`leaks=0 bad_frees=0`); rejected `mutated-opens.itf.json`; replayed `tests/deadline-before-return.itf.json` (`leaks=0 bad_frees=0`); `quint run` seed `0x99306` OK (`818ms`); `raven quint simulate` 100×60 (seed `12345`) OK (`73485ms`) + replayed 100 traces (`leaks=0 bad_frees=0`); `quint run` 1,000×60 (seed `12345`, `typescript`) OK (`286856ms`); `odin test` **77/77** passed in `-debug` (`1.174656s`) and `-o:speed` (`531.143ms`) with `-vet`, `ODIN_TEST_THREADS=1`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, and real offline `NOKO_ADAPTER_FIXTURE`. |
| Consumer integration gate | `mise run test:adapter-consumer` | `0` | `.raven/noko-adapter/review-r3-test-adapter-consumer.log` | Built `tests/adapter_consumer` with `-vet -vet-packages:main` in `-o:none` and `-o:speed`; passed **14/14** offline scenarios in both modes (`late`, `clock`, `reentrant`, `help`, `conflict`, `duplicate`, `remote`, `empty`, `blank`, `tools`, `cancel`, `ok`, `unknown`, `truncated`) with zero unexpected child spawns. |
| Focused F6 tests (`-debug`) | `mise exec -- odin test odin/adapter -vet -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=test_core_out_of_memory_is_not_a_driver_cancellation,test_genuine_driver_cancellation_stays_driver_cancelled,test_genuine_cancellation_with_the_scripted_driver,test_unrelated_driver_fault_keeps_its_reason_over_core_oom,test_recorded_causes_outrank_the_oom_rule,test_oom_sweep_never_reports_driver_cancelled,test_allocation_failure_at_every_point,test_classify_core_out_of_memory_rule -out:.raven/noko-adapter/review-r3-f6-debug` | `0` | `.raven/noko-adapter/review-r3-f6-debug.log` | **8/8** F6 unit/OOM/cancel tests passed in `20.795ms` with 0 leaks/bad frees. |
| Focused F6 tests (`-o:speed`) | Same 8 tests with `-o:speed -out:.raven/noko-adapter/review-r3-f6-speed` | `0` | `.raven/noko-adapter/review-r3-f6-speed.log` | **8/8** F6 unit/OOM/cancel tests passed in `11.95ms` with 0 leaks/bad frees. |
| Independent consumer F6 + real-Claude OOM probe | Build `.raven/noko-adapter/review-r3-probe` (`-vet -vet-packages:main`) + offline `vendor/miko/claude/tests/fixture` and run against `scripted_driver` (`fail_from` 0..6, genuine cancel, D3-over-D4a) and real `run_claude_step` (`fail_from` 0..45) | `0` | `.raven/noko-adapter/review-r3-probe.log` | `scripted_driver` `fail_from` 0, 1, 2 -> `Out_Of_Memory` / `Internal` / `miko=OutOfMemory`, `1/1/1` opens/prompts/closes, `text=""`, `retry=false`; `fail_from` 3, 4 -> D5 `Out_Of_Memory`; `fail_from` 5, 6 -> `None` (`"Hello"`). Genuine cancel -> `Driver_Cancelled` / `Provider_Error` / `miko=Cancelled` (`code=17`, `unknown=true`). D3 `Host_Cancel` over D4a (`fail_from` 0..2) -> `Cancelled` / `miko=OutOfMemory` (`No_Cause` absent, `closes=1`). Real `claude.driver` + `fixture` (`fail_from` 0..45): 10 `Out_Of_Memory` (`0..9`, all `Internal`/`OutOfMemory`, `closes=0` at open OOM `0` and `closes=1` at prompt OOM `1..9`), 36 `None` (`10..45`), **0 `Driver_Cancelled`**. `TRACKING leaks=0 bad_frees=0`. |
| D4a replay mutation check | Mutate `core_oom_run.itf.json` step 8 `reason` from `"Out_Of_Memory"` to Round 2's `"Driver_Cancelled"` and run `replay` | `0` (replay exited `1` as required) | `.raven/noko-adapter/review-r3-mutation-d4a.log` | Replay rejected mutated D4a trace at step 8 (`action finish`, `STATE_MISMATCH`, `field reason: expected Driver_Cancelled actual Out_Of_Memory`). |
| Replay dependency closure | `mise exec -- python .agents/skills/odin-package-design/scripts/deps.py odin/adapter/replay --require odin/adapter --require vendor/miko/agent --require vendor/raven/quint-odin --forbid odin/cliargs` | `0` | `.raven/noko-adapter/review-r3-deps-replay.log` | Exact closure: `odin/adapter`, `odin/adapter/replay`, `vendor/miko/agent`, `vendor/miko/claude`, `vendor/raven/quint-odin`. |

### Separate Scope Accounting

- **Lean proof scope (`odin/adapter/proofs/Adapter.lean`)**:
  - SHA-256 verified against `design-review.md:18`:
    - `odin/adapter/proofs/Adapter.lean`: `3bc89c52e71c209e540d5175ef1a2b3141e44dc2cf3a46025811005079204003`
    - `odin/adapter/design.md`: `b14885623061d8a5d432e83facc8b5339c173120553701a31999a37261e0cf63`
    - `odin/adapter/design-review.md`: `edc65bbdf2142ab38eab4f0d561666f9bd4c9210cf359d39805ead14392027cf`
  - `axiom audit ok: odin/adapter/proofs/Adapter.lean (961 declarations, 414 theorems, only propext/Classical.choice/Quot.sound)` (Lean `4.36.0`, up from 893/387 in Round 2). Manual grep confirms zero `sorry`, `admit` tactic, `axiom`, or `native_decide`.
  - Proves mathematical models of T1–T9 including Round 3 T5a (`d4a`, `d4_rule`, revised `d4`, `genuine_driver_cancel`, `genuine_cancel_outcome`, `unrelated_inner_fault`, `revision_conservative`, `revision_only_cell`, `revision_cell_values`, `cause_beats_oom`, `diagKind`, `reason_matches_diag`, `diag_oom`, `diag_genuine_cancel`, `oom_rule_outcome`, plus preserved `classify_none_iff` and shell machine theorems `reachable_inv`, `join_on_done`, `cause_latched_run`, `settle_*`, `leak_settles`, `duplicate_zero_calls`, `admission_spends`).
  - Does **not** prove Odin compilation, memory ownership, Miko internals (`t.oom` before `perr` in `turn_drive`; `fatal` before `cancelled` in `machine_prompt_done`), host callback reentrancy order, or real Claude CLI behavior.
- **Quint model coverage (`odin/adapter/adapter.qnt`)**:
  - Backend: `typescript` (`quint` `0.35.0`).
  - Named runs: **25/25** `*_run` scenarios passed (`--seed=12345`) — all 21 prior runs preserved plus 4 new Round 3 runs (`core_oom_run`, `genuine_driver_cancel_run`, `core_oom_unrelated_fault_run`, `core_oom_cause_first_run`). All 25 replayed against production `machine.odin`/`plan.odin` (`leaks=0 bad_frees=0`).
  - Regression trace: `odin/adapter/tests/deadline-before-return.itf.json` replayed cleanly (`leaks=0 bad_frees=0`).
  - Targeted seed: `--seed=0x99306`, `--max-samples=1`, `--max-steps=60`, `--invariant=safe` passed (`818ms`).
  - Simulation + replay: `raven quint simulate` `100` samples × `60` steps (`seed=12345`) passed (`73485ms`) and all `100` generated traces replayed cleanly (`leaks=0 bad_frees=0`).
  - Bounded invariant gate: `quint run --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345 --backend=typescript` passed (`[ok] No violation found`, `286856ms`).
- **Native test & integration results**:
  - `odin test odin/adapter`: **77/77** tests passed in both `-debug` (`1.174656s`) and `-o:speed` (`531.143ms`) under `-vet`, `ODIN_TEST_THREADS=1`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, zero warnings, zero leaks/bad frees (up from 70 in Round 2: +1 `test_classify_core_out_of_memory_rule` in `machine_test.odin`, +6 tests in `oom_test.odin`).
  - `tests/adapter_consumer`: **14/14** offline CLI + adapter + real `claude.driver` scenarios passed in both `-o:none` and `-o:speed` with zero unexpected child spawns.
  - Independent consumer probe: verified `fail_from` 0..6 (`scripted_driver`), genuine cancellation (`scripted_driver`), D3-over-D4a (`scripted_driver`), and real `claude.driver` + offline `fixture` OOM sweep (`fail_from` 0..45) with `leaks=0 bad_frees=0`.

---

## Independent Audit: F6 & Contract Correspondence

### 1. Root Cause Confirmation on Pinned Miko (`421561a`)
Confirmed directly from `vendor/miko/agent/session.odin`, `vendor/miko/agent/machine.odin`, `vendor/miko/agent/redact.odin`, `vendor/miko/claude/frames.odin`, and `vendor/miko/claude/session.odin`:
- With `valid_req()` + `hello_events` (`"Hel"`, `"lo"`), `secrets_collect` makes 0 allocations (allowlisted `PATH`/`HOME` contain no sensitive names). The first three allocations from `a` occur inside `core_emit` -> `turn_accept_stream` on event 1 (`"Hel"`):
  1. `fail_from = 0`: `buf_append(&t.answer, "Hel")` (`session.odin:297`)
  2. `fail_from = 1`: `guard_feed(g, "Hel")` (`session.odin:313`)
  3. `fail_from = 2`: `turn_release` -> `scrub_into(&t.secrets, "Hel", &t.out)` (`session.odin:227`)
- Each failure calls `turn_fail_oom(t)` (`t.oom = true`) and returns `false` from `core_emit` without recording any adapter cause or calling the host sink.
- Both `vendor/miko/claude` (`frames.odin:174-176`, `session.odin:494-497`) and `Probe` / `scripted_driver` react to a `false` sink return by returning `inner_err = {kind = .Cancelled}`.
- In `turn_drive` (`session.odin:597-599`), `if t.oom` runs before `else if perr.kind != .None`, setting `report.fatal = true` and `t.primary = {.OutOfMemory}`. In `machine_prompt_done` (`agent/machine.odin:178-182`), `if r.fatal` runs before `if m.cancelled`, setting `m.verdict = .Failure`, so `agent.Outcome.err.kind == .OutOfMemory` with `attempts == 1`, and `d.close` still runs once.
- Allocations #4 (`fail_from = 3`) and #5 (`fail_from = 4`) occur in `turn_complete` (`dup_string` of `result_text` and `stop_reason`), where `inner_err == .None` and `core_err == .OutOfMemory` (handled by D5).
- Confirmed every other path returning `false` from `core_emit` (`t.cancelled`, `turn_poll`, `host_emit`, or `phase != .Prompting`) records an adapter cause (D3) or violation (D2) first, so `t.oom` is indeed the sole cause-less core refusal.

### 2. Correspondence Across Machine, Diagnostics, Lean, Quint, and Replay

| Layer | D4a (`inner_err == .Cancelled && core_err == .OutOfMemory`) | Diagnostic (`miko_kind`/`code`) | Precedence & Preservation |
|---|---|---|---|
| **Lean (`Adapter.lean`)** | `classifyAdmitted:417-418` returns `.outOfMemory`; `d4a`, `d4_rule`, `revision_conservative`, `revision_only_cell`, `revision_cell_values`, `oom_rule_outcome` | `diagKind:703-707` returns `.outOfMemory` whenever `innerErr = .cancelled ∧ coreErr = .outOfMemory` (regardless of `cause`); `reason_matches_diag`, `diag_oom`, `diag_genuine_cancel` | D1–D3 untouched (`cause_beats_oom`); genuine cancel preserved (`genuine_driver_cancel`, `genuine_cancel_outcome`); unrelated driver errors preserved (`unrelated_inner_fault`); `classify_none_iff` and shell machine T9 intact. |
| **Production Machine (`machine.odin`)** | `classify:549-554` matches Lean D4a verbatim before D4 (`555-557`) and D5 (`558-560`). | N/A (machine has no `miko_kind`). | Exact row-for-row match with Lean `classifyAdmitted`; D1–D3, D6–D10, close obligation, and `machine_safe` untouched. |
| **Effect Shell (`run.odin`)** | Calls `machine_finish` -> `classify`; withholds `result_text` and `usage` on all non-`None` reasons (`326-331`). | `build_outcome:353-362` checks `first.kind == .Cancelled && out.err.kind == .OutOfMemory` first and selects `out.err.kind, out.err.code` (matches `design.md` §6 and Lean `diagKind`, including under a recorded cause). | `unknown_outcome` preserves `r.prompt_diag.unknown` (`368-371`); `retry_safe` is `false` for non-`Transport_Failed` (`374`); `cleanup_failed` reflects close (`342`); pre-callback `auth.state = .In_Flight` reservation (`275-286`) untouched. |
| **Quint (`adapter.qnt`)** | `classifyS:187` matches Lean/Odin D4a verbatim; 4 new runs (`core_oom_run`, `genuine_driver_cancel_run`, `core_oom_unrelated_fault_run`, `core_oom_cause_first_run`). | Out of Quint scope (shell-level, verified natively). | `safe` invariant unchanged from Round 2 (passes 25 runs, seed `0x99306`, 100×60 sim, and 1,000×60 run). |
| **Replay (`replay/main.odin`)** | Drives production `adapter.machine_finish` / `classify` and compares `reason`, `innerErr`, `coreErr`, `cause`, `evidence`, and every observable. | Out of replay scope (shell-level). | All 25 named runs + 1 regression trace + 100 simulated traces replayed (`leaks=0 bad_frees=0`); mutation check confirmed replay rejects Round 2's `Driver_Cancelled` on `core_oom_run.itf.json` step 8. |
| **Exhaustive & Native Tests** | `machine_test.odin`: `facts_hold` updated with D4a over >1,000,000 `Facts` vectors + `test_classify_core_out_of_memory_rule`. `run_test.odin`: `test_allocation_failure_at_every_point` forbids `Driver_Cancelled` and requires `Out_Of_Memory` at `fail_from <= 2`. `oom_test.odin`: 6 targeted OOM/cancel/sweep tests. | Checked on D4a, genuine cancel, and unrelated faults in `oom_test.odin` and `run_test.odin`; checked under D3+D4a in independent probe. | All 77/77 tests pass in `-debug` and `-o:speed`; all 14/14 consumer scenarios pass in `-o:none` and `-o:speed`. |

### 3. Resolution Status of Prior Findings

| ID | Issue | Round 3 Status | Evidence |
|---|---|---|---|
| F1–F5 | Round 1–2 blockers and compiler warnings | **Remains Resolved** | 0 compiler warnings; `test:adapter` (77/77) and `test:adapter-consumer` (14/14, including `clock`, `reentrant`, `late`) pass in all modes. |
| F6 | Miko core `.OutOfMemory` inside `core_emit` masked as `Driver_Cancelled` (`Provider_Error`) | **Resolved** | Opus-approved D4a + `diagKind` rule 1 implemented in `machine.odin`, `run.odin`, `adapter.qnt`; verified via Lean (`961` decls / `414` theorems), Quint (25 runs + 1,000×60), replay + D4a mutation check, `oom_test.odin` + `run_test.odin` (`-debug` & `-o:speed`), and independent `scripted_driver` + real `claude.driver` OOM probe. |
| F7 & R2 S10 tightening | Low-priority hardening items | **Deferred (Non-Blocking)** | Unchanged from Round 2; none breaks any invariant or gate. |

---

## Prioritized Non-Blocking Findings and Fixes

No blocking or medium defects remain. The following low-priority items are noted for optional future hardening:

1. **R3-1 (Low, non-blocking) — `oom_test.odin` does not exercise simultaneous D3 + D4a (`build_outcome` Diagnostic kind rule 1 under a recorded cause) or `scripted_driver` under OOM**:
   - **Location**: `odin/adapter/oom_test.odin:162-199` (`test_recorded_causes_outrank_the_oom_rule`), `odin/adapter/oom_test.odin:205-242` (`test_oom_sweep_never_reports_driver_cancelled`).
   - **Observation**: `test_recorded_causes_outrank_the_oom_rule` runs exclusively with a working allocator (`run_probe` on `context.allocator`), so Miko never reports `.OutOfMemory` in that test. In `test_oom_sweep_never_reports_driver_cancelled`, `Host_Cancel` mode uses `cancel_after = 1`, which never fires at `fail_from = 0..2` because event 1 is refused by `core_emit` (`p.emitted == 0`). Thus `oom_test.odin` does not directly assert the `design.md` §6 rule that under a recorded cause combined with D4a facts, `reason` comes from D3 while `miko_kind` is `.OutOfMemory`. (Our independent probe `.raven/noko-adapter/review-r3-probe.log` confirmed production `run.odin` already implements this correctly.)
   - **Fix**: Add a case in `test_recorded_causes_outrank_the_oom_rule` with `fail_from = 0..2` and `cancel_at_end = true` (asserting `out.reason == .Cancelled`, `out.miko_kind == .OutOfMemory`, `.No_Cause not_in out.evidence`, `out.counts.closes == 1`), and optionally a `scripted_driver` OOM check matching `design.md` §10 row "Core out of memory (F6)".

2. **R3-2 (Low, non-blocking) — Minor comment drift on `miko_kind`**:
   - **Location**: `odin/adapter/types.odin:198` (`// first Miko error observed, else .None`) and `odin/adapter/run.odin:350` (`// Diagnostic kind rule 1 ... a cause-less driver .Cancelled over Miko's own .OutOfMemory ...`).
   - **Observation**: `types.odin:198` still carries the Round 2 comment rather than referencing `design.md` §6 "Diagnostic kind"; `run.odin:350` says "cause-less" even though the code (`case first.kind == .Cancelled && out.err.kind == .OutOfMemory:`) intentionally applies rule 1 regardless of whether a cause was recorded (matching `design.md` §6 lines 429–431 and Lean `diagKind`).
   - **Fix**: Align both comments with `design.md` §4/§6.

3. **R3-3 (Low, non-blocking) — Retained Round 2 follow-ups**:
   - **S10 `latchLegal` tightening**: Add `and i.flag` / `&& a.flag` to `adapter.qnt:300-305` and `replay/main.odin:444-455`; use `phase: "Prompting"` in the negative `promptDone("None")` assertion at `adapter.qnt:728-730`.
   - **F7 deferred hardening**: Exact integer nanosecond/millisecond math in `run.odin:71` (`read_clock`), nil guards on `auth` (`run.odin:275`) and `outcome` (`types.odin:213`), overflow-free length check in `plan.odin:86` (`prompt_valid`), `@(private)` visibility on test fixtures and `plan.odin:72` (`identity_valid`), explicit cast range bounds in `replay/main.odin:286-292, 413`, and additional offline `claude_test.odin` scenarios (`deny_tool`/`control_request`, `stall`, and real-Claude OOM sweep).

---

## Remaining Limitations & Documented Assumptions

- **Miko pin `421561a` internal ordering**: Fact 13 and D4a depend on `turn_drive` checking `t.oom` before `perr` (`vendor/miko/agent/session.odin:597`) and `machine_prompt_done` checking `r.fatal` before `m.cancelled` (`vendor/miko/agent/machine.odin:178`). Updating the Miko pin requires re-checking both sites.
- **Injected driver returning non-`.Cancelled` after core OOM**: By design (D4 > D5), an injected driver that ignores a refused emit and returns `.Process`/`.Transport`/`.Protocol` retains its own reason and `miko_kind`. The shipped `claude` driver always latches `.Cancelled` on a false emit.
- **`sanitize_error` imprecision (`design.md` §6)**: Accepted in the design; note that because `run.odin:62` (`plain_error`) strips `Agent_Error.message` to `""` before returning driver errors to Miko, `sanitize_error` performs zero allocations on wrapped driver errors (`vendor/miko/agent/redact.odin:282-283`), so this imprecision cannot trigger on wrapped driver cancellations in the current implementation.
- **Offline-only Claude CLI verification**: Real Claude Code binary behavior and `stop_reason` presence are unverified offline; a real CLI build emitting a null/missing `stop_reason` on a successful frame will map to `Reason.Unverified` per the Riela rule.
- **Host obligations & non-claims**: Callers must serialize use of an `Authorization` and never copy a `.Fresh` value (Odin cannot prevent struct copies); cancellation is cooperative (an injected driver that never polls and never returns blocks `run_step`); Claude CLI flags are not an OS sandbox; model output text is not secret-scrubbed.
- **Stale pre-execution Round 3 handoff notes**: `odin/adapter/implementation-r3.md` and `odin/adapter/tests-r3.md` report that no commands ran due to sandbox shell restrictions; this review (`odin/adapter/review-r3.md`) supplies the executed foreground verification evidence and complete logs.
