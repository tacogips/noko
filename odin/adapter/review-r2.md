# Noko adapter implementation review — Round 2

## Verdict: APPROVED

All Round 1 blocking defects (`F1`–`F4`), the Round 1 dangling-pointer warnings (`F5`), and both Round 2 regressions (reentrant clock/cancel callbacks and the Quint S10 deadline-before-return counterexample) are resolved and independently verified. Both required gates — `mise run test:adapter` and `mise run test:adapter-consumer` — pass with exit status `0`, zero compiler warnings, zero memory leaks, and zero bad frees.

Opus-approved `odin/adapter/design.md`, `odin/adapter/design-review.md`, and `odin/adapter/proofs/Adapter.lean` remain strictly immutable (SHA-256 verified against `design-review.md`). No file outside `odin/adapter/` was edited by this review; this review writes only `odin/adapter/review-r2.md`.

Non-blocking follow-ups retained for future rounds / Opus disposition:
- **F6 (for Opus, non-blocking in Round 2)**: Miko core `.OutOfMemory` raised inside `core_emit` is masked as `Reason.Driver_Cancelled` (D4 > D5 per approved `design.md` §6 and `Adapter.lean` `classifyAdmitted`). Left untouched in Round 2 because design and Lean are immutable; documented for Opus review.
- **F7 + two minor Round 2 tightening notes (low, non-blocking)**: Deferred hardening items from Round 1 plus two minor tightening opportunities in `latchLegal` / `deadline_after_success_run`.

---

## Verification Evidence

All commands were executed from `/Users/taco/gits/tacogips/noko` and polled to terminal exit with complete logs retained under `.raven/noko-adapter/`.

| Check | Command | Exit | Complete Log | Summary |
|---|---|---:|---|---|
| Adapter gate (full) | `mise run test:adapter` | `0` | `.raven/noko-adapter/review-r2-test-adapter.log` | `verify:packages` OK; `verify-design.sh` OK (`893` decls, `387` theorems, SHA-256 OK); `odin check` & `odin build replay` 0 warnings; `quint test` **21/21** `_run` passed; replayed 21 traces (`leaks=0 bad_frees=0`); rejected `mutated-opens.itf.json`; replayed `tests/deadline-before-return.itf.json` (`leaks=0 bad_frees=0`); `quint run` seed `0x99306` OK; `raven quint simulate` 100×60 (seed `12345`) OK + replayed 100 traces (`leaks=0 bad_frees=0`); `quint run` 1,000×60 (seed `12345`) OK; `odin test` **70/70** passed in `-debug` (`985.771ms`) and `-o:speed` (`109.77ms`) with `ODIN_TEST_THREADS=1` & `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`. |
| Consumer integration gate | `mise run test:adapter-consumer` | `0` | `.raven/noko-adapter/review-r2-test-adapter-consumer.log` | Built `tests/adapter_consumer` with `-vet -vet-packages:main` in `-o:none` and `-o:speed`; passed **14/14** offline scenarios in both modes (including `late`, `clock`, `reentrant`, `ok`, `unknown`, `truncated`, `tools`, `cancel`, `blank`) with zero unexpected child launches. |
| Package dependency closure | `mise run verify:packages` | `0` | `.raven/noko-adapter/review-r2-verify-packages.log` | `vendor/miko/agent` free of `vendor/miko/claude`; `odin/cliargs` free of `vendor/miko` & `odin/adapter`; `odin/adapter` depends only on `vendor/miko/agent` + `vendor/miko/claude` (darwin-only `claude_darwin.odin`) and is free of `odin/cliargs`. |
| Replay dependency closure | `mise exec -- python .agents/skills/odin-package-design/scripts/deps.py odin/adapter/replay --require odin/adapter --require vendor/miko/agent --require vendor/raven/quint-odin --forbid odin/cliargs` | `0` | `.raven/noko-adapter/review-r2-deps-replay.log` | Exact closure: `odin/adapter`, `odin/adapter/replay`, `vendor/miko/agent`, `vendor/miko/claude`, `vendor/raven/quint-odin`. |
| Seed `0x99306` trace audit | `mise exec -- quint run odin/adapter/adapter.qnt --invariant=safe --max-samples=1 --max-steps=60 --seed=0x99306 --backend=typescript --verbosity=2 --out-itf .raven/noko-adapter/review-r2-seed-0x99306-{seq}.itf.json` | `0` | `.raven/noko-adapter/review-r2-seed-0x99306.log` | Passed `safe` (`61` states). Independently confirmed state `60` still hits the exact `(op="promptDone", phase="Prompted", cause="Deadline", promptOk=true, deadlineLegal=true)` counterexample path without dropping actions or shifting sampling. |
| Ghost-var replay mutation check | Build `odin/adapter/replay` to `.raven/noko-adapter/review-r2-replay` and replay `.raven/noko-adapter/review-r2-mutated-deadlineLegal.itf.json` (`deadlineLegal` flipped to `false` at step 60) | `0` (replay exited `1` as required) | `.raven/noko-adapter/review-r2-mutation-deadlineLegal.log` | Replay rejected mutated trace with `STATE_MISMATCH` on step `60` (`field deadlineLegal: expected false actual true`), confirming `replay/main.odin` computes `deadline_legal` independently on production state rather than copying expected fields. |

### Separate Scope Accounting

- **Lean proof scope (`odin/adapter/proofs/Adapter.lean`)**:
  - Unchanged from Opus approval: `shasum -a 256` = `913f793eddd017994680e53fb757feedff5d20a2f8b8a26302030da98f99ca72` (matches `design-review.md:16`), `design.md` = `6cfaf1087ee3afa8d1da5c1e9d7240e21ba40dc9f7b1411b2df5d40e6910a57d`, `design-review.md` = `6dd9022ce6d50161a37ca1639267d1d06828bc2965d8919d2136f077191990f7`.
  - `axiom audit ok: odin/adapter/proofs/Adapter.lean (893 declarations, 387 theorems, only propext/Classical.choice/Quot.sound)` (Lean `4.36.0`).
  - Covers mathematical models of T1–T9 (`budgetAccept`, `satInc`, `deadlineAt`, `admitPermission`, `authRun`, `classify`, and the 13-operation shell `step`). Does **not** prove Odin compilation, memory safety, host callback reentrancy order in `run.odin`, Miko internals, or live Claude CLI behavior.
- **Quint model coverage (`odin/adapter/adapter.qnt`)**:
  - Backend: `typescript` (`quint` `0.35.0`).
  - Named runs: **21/21** `*_run` scenarios passed (`--seed=12345`) — all 19 original runs preserved plus `deadline_late_success_run` and `deadline_after_success_run`. All 21 replayed against production `machine.odin`/`plan.odin` (`leaks=0 bad_frees=0`).
  - Regression trace: `odin/adapter/tests/deadline-before-return.itf.json` (7 states, minimized from 61) replayed cleanly (`leaks=0 bad_frees=0`).
  - Targeted seed: `--seed=0x99306`, `--max-samples=1`, `--max-steps=60`, `--invariant=safe` passed (`61` states, hits `(cause="Deadline", promptOk=true)` at state 60).
  - Simulation + replay: `raven quint simulate` `100` samples × `60` steps (`seed=12345`) passed and all `100` generated traces replayed cleanly (`leaks=0 bad_frees=0`).
  - Bounded invariant gate: `quint run --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345 --backend=typescript` passed (`[ok] No violation found`, `161628ms`).
- **Native test & integration results**:
  - `odin test odin/adapter`: **70/70** tests passed in both `-debug` (`985.771ms`) and `-o:speed` (`109.77ms`) under `-vet`, `ODIN_TEST_THREADS=1`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, zero compiler warnings, zero leaks/bad frees. Includes exhaustive `Facts` classification (>1,000,000 combinations), panicking-allocator checks, 80-point OOM injection, reentry regressions, late-success-after-deadline tests, and the real `vendor/miko/claude` driver against `vendor/miko/claude/tests/fixture`.
  - `tests/adapter_consumer`: **14/14** offline CLI + adapter + real `claude.driver` scenarios passed in both `-o:none` and `-o:speed` with zero unexpected child spawns.

---

## Resolution Status of Round 1 Findings & Round 2 Regressions

| ID | Issue | Round 2 Status | Independent Evidence |
|---|---|---|---|
| F1 | `claude_test.odin:21` constant slicing build error | **Resolved** | `claude_test.odin:16-23` binds `path := FIXTURE` and slices `path[:i]`. `odin check`, `deps.py`, `replay`, `odin test`, and `tests/adapter_consumer` all build cleanly with 0 warnings. |
| F2 / R2-1 | Reentrant `clock.now_ms` / pre-admission `cancel.requested` observed `.Fresh` and dispatched nested worker | **Resolved** | `run.odin:275-286, 320-323` reserves `auth.state = .In_Flight` before either callback, executes `machine_admit`/`machine_finish` against private `machine_auth`, and skips both callbacks + writes nothing on duplicates. `tests/adapter_consumer` `clock` and `reentrant` pass (`calls=0`); `run_test.odin:790-838` (`test_reentrant_clock_and_cancel_launch_nothing` + `test_duplicate_invokes_no_callback`) passes all cases. |
| F3 / R2-2 | Quint `safe` over-constrained S10 (`cause != "Deadline" or not(promptOk)`), failing seed `0x99306` | **Resolved** | `adapter.qnt:300-304, 517-518` encodes S10 as transition property `latchLegal` accumulated into `deadlineLegal`, adds `deadline_late_success_run` and `deadline_after_success_run` (21 total runs), keeps `tests/deadline-before-return.itf.json` replayable, checks `deadline_latch_legal` on production state in `replay/main.odin:444-464`, passes seed `0x99306` and 1,000-sample gate, and adds production shell tests in `run_test.odin:362-387, 418-444`. |
| F4 | `implementation.md` unverified handoff | **Resolved** | `implementation-r2.md` accurately documents Round 2 changes, Opus escalations, and shell-policy gate handoff; this review executed and logged all gates. |
| F5 | Five dangling stack-pointer compiler warnings in `run_test.odin` | **Resolved** | Package-level pointer globals removed; `Collector` (`helpers_test.odin:184-198`) and `Reentry` (`run_test.odin:703-714`) live on the test stack. Zero compiler warnings across all builds. |
| F6 | Miko core `.OutOfMemory` inside `core_emit` masked as `Driver_Cancelled` (D4 > D5) | **Open (Non-Blocking — For Opus)** | Confirmed by `.raven/f6-observed.log` (`fail_from=0,1,2` -> `Driver_Cancelled`). Correctly left untouched in Round 2 because D4 > D5 is formalized in immutable `design.md` §6 and `Adapter.lean`. |
| F7 | Low-priority hardening items (integer clock math, nil pointer guards, overflow-free prompt sum, test helper visibility, replay cast bounds, extra offline fixture cases) | **Deferred (Non-Blocking)** | Explicitly deferred in `implementation-r2.md`; none breaks current invariants or gates. |

---

## Independent Audit Details

### 1. Sequential Ownership Under Reentrant Callbacks (`odin/adapter/run.odin`)
- Lines `275-286` snapshot `machine_auth := auth.state` and `was_fresh := machine_auth == .Fresh`.
- When `was_fresh`:
  1. `auth.state` transitions immediately to `.In_Flight` **before** `read_clock(&r)` and **before** `admission_reason(...)` (Check 18 `cancel.requested`).
  2. `admission_reason` only inspects `auth.identity`, `auth.route`, and `auth.permission` (`plan.odin:176-186`), never `auth.state`, so reserving `.In_Flight` does not disturb admission checks.
  3. Any reentrant call from `clock.now_ms`, pre-admission `cancel.requested`, driver/sink callbacks, or the post-`core` final `cancel.requested` (`run.odin:303`) reads `auth.state == .In_Flight` (`was_fresh == false`), invokes **no** clock read, **no** cancel poll, and **no** driver callback, leaves `auth.state` untouched (`.In_Flight`), and returns `Reason.Duplicate_Dispatch` with zero counts.
  4. `machine_admit(&r.m, &machine_auth, preflight)` and `machine_finish(&r.m, &machine_auth, report)` run unchanged on the private `machine_auth`, preserving exact correspondence with `machine.odin`, `replay/main.odin`, and Lean `authBegin`/`authFinish`/`step .admit`/`.finish`.
  5. Line `320-323` sets `auth.state = .Spent` unconditionally when `was_fresh`, even if admission was refused or `machine_finish` rejected an unexpected state; a non-fresh duplicate writes nothing to `auth.state`.
- Verified both from inside `package adapter` (`run_test.odin:685-853`) and from the external consumer binary (`tests/adapter_consumer/main.odin` `clock` and `reentrant` cases, `calls=0`).

### 2. Proof, Quint, and Production Correspondence
- **Lean <-> `machine.odin`**: `machine.odin` was not altered in Round 2 and continues to match Lean `Adapter.lean` (`budgetAccept`, `satInc`, `deadlineAt`, `admitPermission`, `authRun`, `classify`, and the 13-operation shell machine with the `Closing` close obligation).
- **Lean <-> Quint S10**:
  - Lean `deadline_closed_after_prompt` proves `clockTick` is a no-op once `deadlineLive m.phase = false`.
  - Lean `prompt_success_not_timed_out` proves `promptDone true e` does not latch a deadline when `m.cause = .none` and closes `deadlineLive`.
  - Lean `cause_latched` / `cause_latched_run` + `settle_cancel_mid_prompt` + `deadline_is_timeout` prove that a `Deadline` recorded *before* `promptDone true e` survives `promptDone`, `close`, and `finish`, yielding `Timed_Out` (never `.none`).
  - Quint `adapter.qnt` now matches this exact temporal semantics: `latchLegal` requires every `None -> Deadline` transition to occur via `clock` in `liveWindow(p.phase)` with `not(p.promptOk)`, or via `promptDone` in `Prompting` with `i.kind != "None"`. `safe` asserts `deadlineLegal`, `not(cause == "Deadline" and promptOk) or (prompts == 1 and turnCompleted)`, S4 (`reason == "None" <=> evidence == ALL9`), and S6 (`phase == "Done" and cause != "None" => reason != "None"`).
  - No action was dropped or weakened in `step`, confirmed by seed `0x99306` still hitting `(cause="Deadline", promptOk=true)` at step 60.
- **Quint <-> `replay/main.odin` <-> Production Shell**:
  - `replay/main.odin:444-464` independently snapshots `before := s.m`, applies the production `adapter.machine_*` transition, evaluates `deadline_latch_legal(before, s.m, a)`, and compares `s.deadline_legal` against the trace's `deadlineLegal` (verified non-tautological by rejecting a mutated `deadlineLegal: false` trace).
  - `run_test.odin:418-444` (`test_late_success_after_a_deadline_is_timed_out_and_withheld`) and `run_test.odin:362-387` (`test_deadline_during_a_delay`) confirm end-to-end on the real Miko core that late success after timeout yields `Timed_Out`, `result_text == ""`, `turn_completed == true`, `closes == 1`, `No_Cause` absent, and zero late text delivered to the host sink (`c.events == 0`/`c.text_bytes == 0` in the first test; `c.events == 1`, `last_text == "a"`, `out.counts.events == 2`, `p.emitted == 1`, `p.refused == 1`, `out.counts.delivered == 1` in the second).

### 3. Compiler Dependency Closure & Package Boundaries
- `odin/adapter` production files import only `core:*` (`mem`, `time`, `unicode/utf8`, `strings`), `../../vendor/miko/agent`, and (solely in `#+build darwin` `claude_darwin.odin`) `../../vendor/miko/claude`.
- `odin/adapter` has zero dependency on `odin/cliargs` or `vendor/raven`.
- `odin/adapter/replay` imports only `core:*`, `..`, `../../../vendor/miko/agent`, and `../../../vendor/raven/quint-odin`, with zero dependency on `odin/cliargs`.
- Confirmed by both `deps.py` (`verify:packages` + replay `deps.py`) and direct `import` inspection across all `.odin` files.

---

## Non-Blocking Follow-Ups (For Opus / Later Hardening)

1. **F6 (Design/Lean follow-up for Opus)**: When Miko hits `.OutOfMemory` inside `core_emit`, the driver sees `sink.emit() == false` and returns `inner_err = .Cancelled`, which outranks `core_err = .OutOfMemory` under D4 > D5 (`design.md` §6, `Adapter.lean` `classifyAdmitted`), reporting `Driver_Cancelled` (`Provider_Error`) instead of `Out_Of_Memory` (`Internal`). Decide whether to keep D4 > D5 as documented or promote `core_err == .OutOfMemory` over `inner_err == .Cancelled` in a future design/proof revision.
2. **S10 `latchLegal` tightening (Low, non-blocking)**:
   - `adapter.qnt:300-304` (`latchLegal`) and `replay/main.odin:444-455` (`deadline_latch_legal`) could additionally require `and i.flag` / `&& a.flag` so that a buggy `Deadline` latch on `expired = false` would also fail `deadlineLegal` (currently caught by direct `cause` comparison in replay and unit tests).
   - In `adapter.qnt:727-729` (`deadline_after_success_run`), the second negative assertion uses `phase: "Prompted"` for `promptDone("None")`, which tests both wrong phase and `kind == "None"`; changing `before.phase` to `"Prompting"` isolates the `i.kind != "None"` guard specifically.
3. **F7 deferred hardening (Low, non-blocking)**: Integer nanosecond/millisecond math in `run.odin:71` (`read_clock`), nil guards on `auth` (`run.odin:275`) and `outcome` (`types.odin:213`), overflow-free subtraction in `plan.odin:86` (`prompt_valid`), `@(private)` visibility on test fixtures and `identity_valid`, range checks before `u8`/`u32` casts in `replay/main.odin:286-292, 413`, and additional offline `claude_test.odin` scenarios (`deny_tool`/`control_request`, `stall`).
