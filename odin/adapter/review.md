# Noko adapter implementation review

## Verdict: CHANGES REQUESTED

`mise run test:adapter` fails with exit status `1` at `odin check odin/adapter` (and `mise run test:adapter-consumer` fails with exit status `1` for the same reason). Independent audit and scratch verification under `.raven/noko-adapter/review-probe/` (leaving every repository file untouched) identified **four blocking defects**:

1. **Build blocker (`claude_test.odin:21`)**: slicing compile-time constant `FIXTURE` with a runtime index breaks `odin check`, `deps.py`, `replay`, `odin test`, and `tests/adapter_consumer`.
2. **Critical security / single-use authorization defect (`run.odin:269-278`)**: `run_step_core` invokes caller callbacks (`clock.now_ms` and Check 18 `cancel.requested`) *before* moving `auth.state` from `.Fresh` to `.In_Flight`, allowing reentrant callbacks to dispatch a real child process with the same authorization (`tests/adapter_consumer` `clock` and `reentrant` scenarios both fail with `calls=1`).
3. **Quint invariant defect (`adapter.qnt:499`)**: `cause != "Deadline" or not(promptOk)` is falsified by `quint run` (`seed=0x99306`, matching `odin/adapter/tests/deadline-before-return.itf.json`) when a deadline expires during `Prompting` and the driver later returns `.None` (`turn_completed = true`).
4. **Unverified handoff (`implementation.md`)**: records unbuilt/unverified status with no gate logs and omits the checked-in regression trace `odin/adapter/tests/deadline-before-return.itf.json`.

No production, proof, model, replay, test, vendor, CLI, or `mise.toml` file was modified by this review.

---

## Verification Evidence

All commands were executed in the foreground from `/Users/taco/gits/tacogips/noko` with complete logs retained under `.raven/noko-adapter/`.

| Check | Command (foreground) | Exit | Complete Log | Summary |
|---|---|---:|---|---|
| Adapter gate | `mise run test:adapter` | `1` | `.raven/noko-adapter/review-test-adapter.log` | Design + Lean proof gate passed (`893` decls, `387` theorems); failed at `odin check` on `claude_test.odin(21:9)` (+ 5 warnings in `run_test.odin`). |
| Consumer gate | `mise run test:adapter-consumer` | `1` | `.raven/noko-adapter/review-test-adapter-consumer.log` | Failed building `tests/adapter_consumer` on `claude_test.odin(21:9)` (+ 5 warnings in `run_test.odin`). |
| Standalone Quint / deps / replay | `deps.py`, `odin build replay`, `raven quint check`, `quint test`, `raven quint simulate`, `quint run` | `1` (deps, replay, `quint run`) / `0` (check, test, sim) | `.raven/noko-adapter/review-quint-replay.log` | `quint check` OK; `quint test` 19/19 `_run` passed; `raven quint simulate` 100×60 (seed `12345`) OK; `quint run --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345` **violated `safe` at `--seed=0x99306`**. |
| Quint counterexample repro | `quint run odin/adapter/adapter.qnt --invariant=safe --max-samples=1 --max-steps=60 --seed=0x99306 --backend=typescript --verbosity=2` | `1` | `.raven/noko-adapter/review-quint-seed.log` | Reproduced `safe` violation at step 6 (`clock(true)` in `Prompting` -> `cause = "Deadline"`, followed by `promptDone("None")` -> `promptOk = true`). |
| Scratch probe (read-only copy with `claude_test.odin:21` patched only) | `odin check`, `odin build replay`, `quint test` + replay 19 `_run` + `check-replay-mutation.py` + replay `deadline-before-return.itf.json` + replay 100 simulated traces + `odin test` (`-debug` & `-o:speed`) + `tests/adapter_consumer` | `0` (all except `adapter_consumer` = `1`) | `.raven/noko-adapter/review-probe.log` | Uncovered downstream status: replay passed 19 + 1 + 100 traces (`leaks=0 bad_frees=0`) and rejected `mutated-opens.itf.json`; `odin test` passed **67/67** tests in `-debug` (643.8ms) and `-o:speed` (66.5ms) with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`; `adapter_consumer` **failed `clock` and `reentrant` with `calls=1`**. |

### Separate Scope Accounting
- **Lean proof scope (`odin/adapter/proofs/Adapter.lean`)**: `axiom audit ok` (`893` declarations, `387` theorems, only `propext`/`Classical.choice`/`Quot.sound`), Lean `4.36.0`, SHA-256 matched `design.md` / `design-review.md` / `proofs/Adapter.lean`. Covers mathematical models of T1–T9 (`budgetAccept`, `satInc`, `deadlineAt`, `admitPermission`, `authRun`, `classify`, shell `step`). Does not prove Odin compilation, memory safety, reentrant callback ordering in `run.odin`, Miko internals, or real CLI behavior.
- **Quint model coverage (`odin/adapter/adapter.qnt`)**: `quint` `0.35.0` (`typescript` backend): 19/19 named `*_run` scenarios pass (`seed=12345`); `raven quint simulate` passed 100 samples × 60 steps (`seed=12345`); `quint run` (1000 samples × 60 steps, `seed=12345`) **fails `safe` at `seed=0x99306`** (Finding F3).
- **Odin unit & fixture tests**: Blocked on unpatched tree by F1. In the scratch probe with only F1 patched, 67/67 tests passed in `-debug` and `-o:speed` (`ODIN_TEST_THREADS=1`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, zero leaks), including the real Miko Claude driver against `vendor/miko/claude/tests/fixture`.
- **External consumer (`tests/adapter_consumer`)**: Blocked on unpatched tree by F1; in the scratch probe with F1 patched, 12/14 scenarios passed (including `late`, `ok`, `unknown`, `truncated`, `tools`, `cancel`, `blank`) and **2/14 (`clock`, `reentrant`) failed** due to F2.

---

## Prioritized Concrete Findings and Fixes

### Blocking

#### F1. Compile error in `claude_test.odin:21` blocks all Odin builds, checks, replay, and tests
- **Location**: `odin/adapter/claude_test.odin:14-22`.
- **Defect**: `FIXTURE :: #config(NOKO_ADAPTER_FIXTURE, "")` is a compile-time constant string. `return FIXTURE[:i]` fails Odin type-checking with `Error: Cannot slice 'FIXTURE' with non-constant indices`. Because Odin compiles `*_test.odin` files as part of `package adapter` on non-test builds as well, this single error breaks `odin check`, `deps.py`, `odin build odin/adapter/replay`, `odin test`, `mise run test:adapter`, and `mise run test:adapter-consumer`.
- **Fix (Sonnet)**: Bind `FIXTURE` to a runtime local before slicing:
  ```odin
  fixture_dir :: proc() -> string {
      path := FIXTURE
      i := strings.last_index_byte(path, '/')
      if i < 0 {
          return ""
      }
      return path[:i]
  }
  ```

#### F2. Authorization is not transitioned to `.In_Flight` before invoking `clock.now_ms` and pre-admission `cancel.requested` (single-use / reentrancy violation)
- **Location**: `odin/adapter/run.odin:268-278`.
- **Defect**: `run_step_core` executes:
  1. `r.deadline_ms = deadline_at(read_clock(&r), resolved.deadline_ms)` (line 269), invoking `clock.now_ms` *before* Check 1 (`auth.state == .Fresh`) and Check 2 (`auth.state = .In_Flight`).
  2. `preflight = admission_reason(driver, step, auth, launch, limits, cancel)` (line 274), invoking `cancel.requested` (Check 18) while `auth.state` is *still* `.Fresh`.
  3. Only afterward does `machine_admit(&r.m, &auth.state, preflight)` (line 278) move `auth.state` to `.In_Flight`.
- **Security / contract impact**:
  - Violates `design.md` §5 Check 1–2 ("From here on `auth.state` becomes `.In_Flight` and ends `.Spent`, whatever happens") and breaks the single-use assumption behind Lean `auth_at_most_once`.
  - A reentrant `run_step` / `run_claude_step` invoked from `clock.now_ms` or from Check 18 `cancel.requested` observes `auth.state == .Fresh` instead of `.In_Flight` and **actually dispatches a child process**. The outer call then sees `auth.state == .Spent` and returns `Duplicate_Dispatch`.
  - Empirically confirmed in `.raven/noko-adapter/review-probe.log` (`tests/adapter_consumer`):
    - `clock failed: exit=0, calls=1, expected 'In_Flight Duplicate_Dispatch\nNone 1 1 1', stdout='Fresh None\nDuplicate_Dispatch 0 0 0\n'`
    - `reentrant failed: exit=0, calls=1, expected 'In_Flight Duplicate_Dispatch\nCancelled 0 0 0', stdout='Fresh None\nDuplicate_Dispatch 0 0 0\n'`
  - Additionally, a non-fresh (`Duplicate_Dispatch`) call unnecessarily invokes `clock.now_ms` before Check 1.
- **Fix (Sonnet)**:
  1. Enforce Check 1 and Check 2 *before* calling `read_clock(&r)` or `admission_reason(...)`:
     - If `auth.state != .Fresh`, call `machine_admit(&r.m, &auth.state, .None)` immediately (zero clock reads, zero preflight callbacks, `auth.state` unchanged, `Reason.Duplicate_Dispatch`).
     - Otherwise, immediately transition `auth.state = .In_Flight` (e.g., via a pure `machine_claim_auth` + `machine_admit_preflight` pair in `machine.odin` while keeping `machine_admit` as a wrapper for replay/tests, or claiming `auth.state = .In_Flight` before reading the clock and running `admission_reason`, then completing admission on `r.m`).
     - Then read the clock once (`read_clock(&r)`), compute `r.deadline_ms`, run `admission_reason(...)`, and advance the machine (`Admitted` or `Closed` -> `machine_finish` setting `auth.state = .Spent`).
  2. Add unit tests in `odin/adapter/run_test.odin` exercising reentrant `run_step` calls from both `clock.now_ms` and pre-admission `cancel.requested`, verifying the nested call sees `auth.state == .In_Flight`, returns `Duplicate_Dispatch` with `0` opens/prompts/closes, and the outer call completes (`None` for clock reentry; `Cancelled` for cancel reentry) with `auth.state == .Spent`.
  3. Verify `mise run test:adapter-consumer` passes all 14/14 cases with exit `0`.

#### F3. Quint invariant `safe` (`adapter.qnt:499`) over-constrains S10 and fails `quint run` on valid deadline-before-return traces
- **Location**: `odin/adapter/adapter.qnt:498-499`.
- **Defect**:
  ```quint
  // S10 a deadline never follows a successful prompt
  cause != "Deadline" or not(promptOk),
  ```
  This state predicate forbids `cause == "Deadline"` and `promptOk == true` from ever holding simultaneously. However, when the deadline expires **during** `Prompting` (`clock(true)` while `liveWindow("Prompting")` is true -> `cause = "Deadline"`) and the inner driver subsequently returns `.None` (`promptDone(kind = "None")`), `promptOk` legitimately becomes `true` (`turnCompleted == true`, per `design.md` §6 Review R3) while `cause` remains `"Deadline"` (first-cause-wins, S6).
- **Impact**:
  - `quint run odin/adapter/adapter.qnt --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345 --backend=typescript` fails with `❌ safe` at `--seed=0x99306` (`.raven/noko-adapter/review-quint-replay.log`, `.raven/noko-adapter/review-quint-seed.log`).
  - The checked-in regression trace `odin/adapter/tests/deadline-before-return.itf.json` records this exact valid sequence, and production `machine.odin` + `machine_safe` + `proofs/Adapter.lean` (`prompt_success_not_timed_out` requires `m.cause = .none`) + `tests/adapter_consumer` (`late` scenario) all agree it is legal and safe (`Timed_Out`, `turn_completed = true`).
- **Fix (Sonnet)**:
  1. Replace line 499 in `adapter.qnt` with an invariant that actually matches S10 ("`Deadline` is recorded only in `Admitted`, `Opening`, `Ready` or `Prompting`, or by `machine_prompt_done` for a failed prompt; a successful prompt return closes the window") without forbidding a deadline recorded *before* `promptDone("None")`:
     - E.g., track a boolean `deadlineWindowOk` (or `badDeadline`) updated on every transition whenever `cause` transitions from `"None"` to `"Deadline"` to check `(liveWindow(s.phase) and not(s.promptOk)) or (i.op == "promptDone" and s.phase == "Prompting" and i.kind != "None")`, and assert `deadlineWindowOk` in `safe` (updating `replay/main.odin` only if exposed as a state var, or keeping S10 as a pure check in `step`/invariant without breaking existing checked-in `tests/deadline-before-return.itf.json` fields — note `tests/deadline-before-return.itf.json` has fixed `vars` checked by `q.require_exact_fields` in `replay/main.odin`!).
     - **Important**: If you do not add a new state variable to `adapter.qnt`, `tests/deadline-before-return.itf.json` continues to replay cleanly as-is! Alternatively, assert `not(inp.op == "clock" and not(liveWindow(phase)) and cause == "Deadline" and ...)` — note a post-state check without a history variable cannot distinguish pre-existing `Deadline` from newly-latched `Deadline` on a post-prompt `clock` tick; if a history variable is added, regenerate/update `tests/deadline-before-return.itf.json` or check whether `safe` can assert `not(phase == "Idle" and cause != "None")` plus verify S10 directly in `deadline_run` and a new `deadline_before_return_run` scenario (testing `clock(true)` in `Prompting` -> `promptDone("None")` -> `close` -> `finish` yields `Timed_Out` with `turnCompleted == true`, `evidence == ALL9.exclude(Set("No_Cause"))`). Whichever approach is chosen, ensure `tests/deadline-before-return.itf.json` replays with exit `0` and `quint run --invariant=safe --max-samples=1000 --max-steps=60 --seed=12345` exits `0`.

#### F4. `implementation.md` reports unbuilt/unverified status and omits checked-in regression trace
- **Location**: `odin/adapter/implementation.md:9-23,141-168`.
- **Defect**: `implementation.md` states nothing was compiled or run and claims no regression trace exists under `tests/`, whereas `odin/adapter/tests/deadline-before-return.itf.json` is present.
- **Fix (Sonnet)**: After fixing F1–F3 and F5, run `mise run test:adapter` and `mise run test:adapter-consumer` in the foreground, retain complete logs under `.raven/noko-adapter/`, and update `odin/adapter/implementation.md` with exact commands, exit statuses (`0`), log paths, separate proof/model/test counts, and `tests/deadline-before-return.itf.json`.

---

### Important / Medium

#### F5. Five dangling stack-pointer compiler warnings in `run_test.odin`
- **Location**: `odin/adapter/run_test.odin:562-576, 582, 596, 609, 645-660`.
- **Defect**: `run_stub` stores stack-allocated `&p` in package-global `leak_probe` without clearing it on return, and `test_reentrant_dispatch_from_the_sink` stores `&r` and `&p2` in package-globals `reenter_req` / `reenter_probe` without clearing them on return, producing 5 Odin compiler warnings on every check/build/test invocation.
- **Fix (Sonnet)**: Add `defer leak_probe = nil` in `run_stub`, and `defer { reenter_req = nil; reenter_probe = nil }` in `test_reentrant_dispatch_from_the_sink`.

#### F6. Miko core `OutOfMemory` inside `core_emit` is misclassified as `Driver_Cancelled` (`Provider_Error`)
- **Location**: `odin/adapter/machine.odin:549-554` (`classify` D4/D5), `odin/adapter/run.odin:128-131`, `odin/adapter/run_test.odin:718-745`.
- **Defect**: When `agent.run_turn` hits `.OutOfMemory` while buffering an event inside `core_emit` (`vendor/miko/agent/session.odin:297-304,353-355`), `core_emit` sets `t.oom = true` and returns `false`. Both the real Claude driver (`vendor/miko/claude/frames.odin:174-176`, `session.odin:494-497`) and `Probe` react to `sink.emit() == false` by returning `inner_err = {kind = .Cancelled}` (`"event sink stopped"`). Miko's `turn_drive` (`vendor/miko/agent/session.odin:597-599`) correctly prioritizes `t.oom` and returns `out.err = {kind = .OutOfMemory}`, but `adapter`'s `classify` checks D4 (`f.inner_err != .None`) unconditionally before D5 (`f.core_err != .None`), masking `core_err = .OutOfMemory` as `Reason.Driver_Cancelled` (`Category.Provider_Error`, `miko_kind = .Cancelled`) instead of `Reason.Out_Of_Memory` (`Category.Internal`, `miko_kind = .OutOfMemory`). `test_allocation_failure_at_every_point` does not catch this because it only asserts `out.result_text == ""` when `out.reason != .None`.
- **Fix / Disposition**: Because D4 > D5 is formalized in `design.md` §6 and `proofs/Adapter.lean` (`classifyAdmitted`), changing `classify` requires design/proof review (Opus) — e.g., letting `core_err == .OutOfMemory` take precedence over `inner_err == .Cancelled`, or keeping `classify` unchanged and documenting this behavior explicitly while tightening `test_allocation_failure_at_every_point` to assert `out.reason == .Out_Of_Memory || out.reason == .Driver_Cancelled` (or `.Out_Of_Memory` if precedence is updated).

---

### Low / Hardening

#### F7. Minor robustness, visibility, and test-coverage improvements
1. **Integer clock math (`odin/adapter/run.odin:67-72`)**: `u64(time.duration_milliseconds(time.tick_since(r.origin)))` converts through `f64` without clamping negative durations. Prefer exact integer math:
   ```odin
   d := time.tick_since(r.origin)
   if d <= 0 {
       return 0
   }
   return u64(d / time.Millisecond)
   ```
2. **Nil pointer guards (`odin/adapter/run.odin:271`, `odin/adapter/types.odin:213-218`)**: Guard `if outcome == nil { return }` in `free_step_outcome`, and guard `auth == nil` in `run_step_core` (returning a safe refusal such as `Authorization_Mismatch` or `Invalid_Identity` instead of crashing).
3. **Overflow-free length check (`odin/adapter/plan.odin:86`)**: Replace `len(prompt) + len(system_prompt) > MAX_PROMPT_BYTES` with `len(prompt) > MAX_PROMPT_BYTES || len(system_prompt) > MAX_PROMPT_BYTES - len(prompt)` to match T1 overflow-free subtraction style.
4. **Public API hygiene (`odin/adapter/*_test.odin`, `odin/adapter/plan.odin:72`)**: Test-only fixtures (`Probe`, `Collector`, `Fail_Alloc`, `MARKER`, `TEST_ENV`, `FIXTURE`, `valid_req`, `run_probe`, `leak_probe`, `reenter_req`, `reenter_probe`, `ADMISSION_REASONS`, etc.) and `plan.odin:identity_valid` are currently exported in `package adapter`. Marking test helpers `@(private = "file")` / `@(private)` keeps the public API surface of `package adapter` limited to `design.md` §4/§7.
5. **Replay cast bounds (`odin/adapter/replay/main.odin:281-287, 402`)**: Reject `rq.route`/`perm`/`grant`/`tools` outside `0..=255` and `a.core.attempts > i64(max(u32))` instead of silently truncating via `u8(...)` / `u32(...)` on malformed ITF inputs.
6. **Real-process negative fixture scenarios (`odin/adapter/claude_test.odin`)**: `vendor/miko/claude/tests/fixture` already implements `deny_tool`, `control_request`, `stall`, `ignore_term`, `bad_json`, and `holder_tail`. Adding offline tests for at least `deny_tool`/`control_request` (permission escalation -> `Permission_Denied`) and `stall` (short adapter deadline -> `Timed_Out` with reaped child) using scratch directories under `.raven/noko-adapter/` would verify real-process cancellation, join, and denial end-to-end.

---

## Independent Audit Summary

- **Proof & model correspondence**: `proofs/Adapter.lean` passes Raven's axiom audit (`893` declarations, `387` theorems, standard axioms only) and accurately models T1–T9 (`budgetAccept`, `satInc`, `deadlineAt`, `admitPermission`, `authRun`, `classify`, and the 13-operation shell machine with the `Closing` close obligation). Production `machine.odin` matches the Lean transitions and `machine_safe` matches `Inv` + S3/S4/S6, and `replay/main.odin` faithfully drives the real production procedures (`admission_reason`, `machine_*`, `make_session_config`) without copying expected fields (confirmed by `check-replay-mutation.py` rejecting `mutated-opens.itf.json`). The two correspondence breaks are F2 (`run.odin` invoking callbacks before transitioning `auth.state` to `.In_Flight`) and F3 (`adapter.qnt` S10 over-constraining `cause != "Deadline" or not(promptOk)`).
- **Real Miko path (`vendor/miko/agent` & `vendor/miko/claude` pin `421561a`)**:
  - `make_session_config` hardcodes `vendor = .ClaudeCode`, `protocol_version = "1.0"`, `retry = {max_attempts = 1}`, `tool_policy = .NoTools`, `permissions = .None`, `web_search = false`, and zeroed `arguments`/`extra_env`/`base_url`/`provider_name`/`api_key_env`/`vendor_session_id`/`session_reuse`/`effort`.
  - `plan.odin` admission limits (`MAX_PROMPT_BYTES = 1 MiB` -> worst-case 6× JSON escape ~6.29 MiB <= `CLAUDE_FRAME_BYTES = 8 MiB`; `MAX_WORKING_DIR_BYTES = 1023 < PATH_MAX_BYTES = 1024`; `MAX_EXECUTABLE_BYTES = 4096`, `MAX_MODEL_BYTES = 128`, 5 allowlisted env vars × 4096 B << `ARG_ENV_BYTES_LIMIT = 128 KiB`; `max_stream_bytes >= 2 * max_result_bytes` covering `claude`'s final `ResponseSnapshot`) align with shipped Miko `421561a`.
  - `claude_darwin.odin` keeps `claude.Options` on the synchronous stack with `timeout_ms <= 86_400_000` (`claude.MAX_TIME_MS`), `max_frame_bytes = 8 MiB`, `max_turn_bytes = 64 MiB` (`claude.MAX_TURN_LIMIT`).
  - `claude` fixture test (`ok` and `does-not-exist`) and `adapter_consumer` offline provider (`ok`, `unknown`, `truncated`) passed cleanly in the scratch probe.
- **Memory, allocator, error & security behavior**:
  - The adapter itself performs zero heap allocation (`Run`, `Machine`, `Session_Config`, `claude.Options`, and `leak_close`'s 4 KiB scratch arena all live on the stack; confirmed under `mem.panic_allocator()` for `context.allocator` and `context.temp_allocator`, and 0 leaks/bad frees across all 67 unit tests including 80 OOM injection points and 120 replayed traces).
  - `Step_Outcome.result_text` is moved out of `agent.Outcome` only on `reason == .None`, freed via `agent.free_outcome` on all non-`None` paths, and `free_step_outcome` is idempotent.
  - Diagnostics are fail-closed static literals (`reason_message`, `WARNING_TEXT`, `DENIED_TEXT`); `plain_error` strips driver error messages before returning to Miko; no prompt, system prompt, model, path, env value, or raw driver error string is retained in `Step_Outcome` or emitted in `Warning`/`PermissionDenied` events.
  - Package boundaries are clean (`odin/adapter` imports only `vendor/miko/agent`, plus `vendor/miko/claude` only in `#+build darwin` `claude_darwin.odin`, and does not import `odin/cliargs`).
