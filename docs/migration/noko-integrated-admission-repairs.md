# Integrated Control CLI, Runhost Driver, and Provider Transport Admission Repairs

Status of this document is design revision awaiting independent Neon approval before any source edit. Base is the independent candidate at `87cbcbec` with the pinned Hako SQLite and `odin-graphql` dependencies. Noko uses SQLite with no Turso dependency. Historical Rust references are inspected via `git show a5e62e1a:<path>`.

This design repairs four integrated regressions found after combining the ten-feature candidate with the manager and console corrections. Every existing feature, public boundary, historical test, count expectation, proof, and refusal contract stays intact.

## Scope and File Boundaries

Implementation edits are restricted to the following paths.

| Path | Role |
| --- | --- |
| `docs/migration/noko-integrated-admission-repairs.md` | This reviewed design specification |
| `docs/migration/noko-transport-launch.md` | Darwin trust launch contract including CoreFoundation initializer env rule |
| `odin/cmd/noko/control_serve_darwin.odin` | Preserved control serve help, usage, and parser |
| `odin/cmd/noko/control_server_darwin_test.odin` | Pinned help, usage, and session mutation parser tests |
| `odin/operator/tests/check.py` | Independently authored control help, usage, and mutation tail checks |
| `tests/serve_selection/check.py` | Independent `--control` help check and selection coverage |
| `odin/cmd/noko/serve_selection_test.odin` | Preserved exclusive serve selection unit tests |
| `odin/runhost/cuts_darwin.odin` | Driver binding state handling, exhaustive `cut_record`, arm validation |
| `odin/runhost/` (driver test file) | Unit tests for `cut_op_name`, `cut_op_valid`, and `cut_clock_apply` |
| `tests/progress_cuts/check.py` | Out-of-process exit-45 checks for malformed cut arm op names and `.Invalid` bindings |
| `odin/providertransport/launch_darwin.odin` | Locked `slot_drain_live`, atomic `job_release`, prompt `source` close, locked `timing` |
| `odin/providertransport/launch_helper_darwin.odin` | Strict `helper_inventory()` CoreFoundation single-entry env validator |
| `odin/providertransport/trust_super_darwin.odin` | Mutex-protected `job_retained`, `drain_decide`-backed `trust_slot_reap`, `trust_teardown` violation latch |
| `odin/providertransport/launch_darwin_test.odin` | Concurrency, lifetime, ECHILD, prompt-EOF, env validator, retained-PID, and Quint replay tests |
| `tests/provider_transport/launch/host/main.odin` | Updated `scenario_sentinels` comment matching the CoreFoundation env contract |
| `tests/provider_transport/launch/check.py` | Early-exit-safe `direct()` send/shutdown cleanup and `NOKO_SECRET_MARKER` negative case |
| `tests/provider_transport/SlotOwnership.lean` | Lean 4 proof of slot drain, job release, violation latch, and poison invariants |
| `tests/provider_transport/SlotOwnership.qnt` | Quint model with violation latch, retained-PID supervisor reap actions, and deterministic ITF witnesses |
| `tests/provider_transport/gate/run.py` | Existing `slot_ownership` proof, witness replay, and mutation control checks |
| `tests/provider_transport/loopback_tls/adapter-manifest.json` | Deferred to a separate one-time review after native launch passes |
| `mise.toml` | Wire new proof and replay checks into `verify:provider-transport` and `test` |

No new non-test `.odin` files may be added under `odin/providertransport/`. That directory must remain at exactly 16 non-test `.odin` files so the loopback TLS adapter file-set invariant (`EXPECTED_FILE_COUNT = 16`) holds without weakening.

---

## Repair 1. Control CLI Help, Usage, and Session Mutation Tails

### Root Cause

`odin/cmd/noko/control_serve_darwin.odin` documents both the legacy workflow control mutations (`cancel`, `resume`, `continue`) and the public session mutations (`stopSession`, `resumeSession`, `continueSession`) inside `CONTROL_SERVE_HELP` (lines 33 to 65). The independently authored `CONTROL_HELP` literal in `odin/operator/tests/check.py` (lines 1519 to 1537) omits the session mutation section, causing `odin/operator/tests/check.py` to fail on `workflow serve --control --help`. Meanwhile, `tests/serve_selection/check.py` reads `CONTROL_SERVE_HELP` directly from Odin source rather than checking an independently authored expectation, and `odin/cmd/noko/control_server_darwin_test.odin` does not yet pin `CONTROL_SERVE_HELP`, `CONTROL_SERVE_USAGE`, or the session mutation parser cases.

### Invariants

1. `CONTROL_SERVE_HELP` in `odin/cmd/noko/control_serve_darwin.odin` preserves the full legacy section and the documented session mutation section verbatim.
2. `noko workflow serve --control --help` exits 0, writes the exact `CONTROL_SERVE_HELP` bytes to stdout, writes nothing to stderr, consumes no stdin bytes, and produces no store, scratch, socket, or process side effects.
3. Top-level `noko serve --control --help` stays routed to the web host CLI (`webcli`), exiting 2 on the unknown flag with no input consumption and no side effects. The two command trees never cross-route.
4. Any malformed `workflow serve --control` tail exits 2 with exact `CONTROL_SERVE_USAGE` on stderr, empty stdout, no stdin read, no secret echo, and no side effects.
5. Every valid legacy and session mutation tail passes `control_serve_parse` and proceeds to post-parse refusal (empty stdin token or missing store) without printing usage, printing an endpoint, launching a provider, or modifying scratch state.

### Planned Changes

1. Keep `CONTROL_SERVE_USAGE` and `CONTROL_SERVE_HELP` in `odin/cmd/noko/control_serve_darwin.odin` intact. Do not remove the session mutation section or alter `control_serve_parse` refusal rules.
2. In `odin/operator/tests/check.py`, update `CONTROL_HELP` to include the exact documented session mutation section authored independently of the Odin source.
3. In `odin/operator/tests/check.py`, expand `USAGE_REJECTED` and `VALID_TAILS` to cover session mutations across all four input dimensions.
   - **Grants** reject `stopSession` with any grant tail, reject `continueSession` with `--question-id Q` and no grant, and reject reserved flags (`--once`, `--runtime`, `--answer`, `--workflow-id`) inside a grant tail.
   - **Question** reject `--question-id` on `stopSession` or `resumeSession`, reject empty, short, or uppercase `--question-id` on `continueSession`, and reject a dangling `--question-id` without a value.
   - **Revision** reject revisions `0`, `4097`, and leading-zero decimals such as `03` on `stopSession`, `resumeSession`, and `continueSession`.
   - **Workflow** reject missing `--workflow-id`, invalid workflow names rejected by `typedrun.name_valid`, duplicate `--workflow-id`, and `--workflow-id` passed to legacy `cancel`, `resume`, or `continue`.
   - **Valid tails** accept `stopSession` without grant, `resumeSession` with and without grant, `continueSession` with and without grant, and `continueSession` with `--question-id Q` and grant, verifying each refuses only after parsing with no endpoint, no launch, and no scratch change.
   - **Command separation** check `noko serve --control --help` with held-open stdin and verify exit 2, empty stdout, and unchanged scratch tree.
4. In `tests/serve_selection/check.py`, add an independently authored `CONTROL_HELP` expectation for `workflow serve --control --help` (comparing the live binary output against the independent literal as well as verifying selection) and include valid and invalid session mutation tails in the selection checks.
5. In `odin/cmd/noko/control_server_darwin_test.odin`, pin both `CONTROL_SERVE_HELP` (including the session mutation section) and `CONTROL_SERVE_USAGE` directly, and extend `control_parse_accepts_only_the_exact_forms` (or add a dedicated sibling test preserving all existing `@(test)` names) to cover valid and invalid session mutation tails for grants, question, revision, and workflow.

---

## Repair 2. Runhost Driver Build and Progress Cut Names

### Root Cause

Building `odin/cmd/noko` with `-define:RUNHOST_DRIVER=true` fails to compile in `odin/runhost/cuts_darwin.odin`.
1. At line 179, `cut_clock_now` unpacks three return values (`start, _, found := driver_header()`), while `driver_header` in `odin/runhost/driver_darwin.odin` (line 167) now returns two values `(header: rs.Header, state: Driver_Binding)` with `Driver_Binding :: enum u8 {Absent, Invalid, Valid}`.
2. At line 199, `cut_record` switches over `record.event.op` (`rs.Operation`) without cases for `.Reconcile`, `.Loss`, `.Prompt_Reject`, and `.Prompt_Retry`.
3. In `cut_init` (lines 152 to 167), `RH_CUT_ARM` rows do not validate `arm.op` against the canonical cut op names or reject `arm.occur == 0`.

### Invariants

1. Every declaration in `odin/runhost/cuts_darwin.odin` stays strictly inside `when RUNHOST_DRIVER` so release binaries contain zero driver symbols or strings.
2. `cut_clock_now` handles all three `Driver_Binding` states explicitly and never silently substitutes native time for an `.Invalid` binding.
3. `cut_op_name` maps every `rs.Operation` variant exhaustively with no `#partial` switch, so any future enum addition fails to compile until assigned a cut name.
4. `cut_init` accepts only `"-"` and canonical names from `cut_op_name` with positive occurrence counts, exiting 45 (`cut_fail`) on any malformed arm.

### Planned Changes

1. In `odin/runhost/cuts_darwin.odin`, add `origin_set: bool` to `Cut_State` so a valid `header.start_ms` of any value (including `0`) is latched once.
2. Factor the binding-state and clock calculation into a pure helper `cut_clock_apply(c: ^Cut_State, header: rs.Header, state: Driver_Binding) -> (ms: u64, ok: bool, handled: bool, fail: bool)` inside `when RUNHOST_DRIVER`, switching exhaustively on `state` when `!c.origin_set`.
   - `.Absent` returns `0, false, false, false` so the fresh-run bootstrap uses native time before the binding file exists.
   - `.Invalid` returns `0, false, true, true` without mutating `c`.
   - `.Valid` sets `c.origin = header.start_ms` and `c.origin_set = true`, then returns `c.origin + max(c.wall, c.elapsed), true, true, false` (or `0, false, true, false` on `u64` overflow).
   In `cut_clock_now` (around line 179), replace the stale three-value call by calling `driver_header()` when `!cut.origin_set`, invoking `cut_clock_apply(&cut, header, state)`, and calling `cut_fail()` (exit 45) whenever `fail` is true.
3. Add a pure helper `cut_op_name(op: rs.Operation) -> string` with an exhaustive switch covering all 15 variants.

| `rs.Operation` | Cut Name |
| --- | --- |
| `.Reserve` | `"reserve"` |
| `.Dispatch` | `"dispatch"` |
| `.Complete` | `"complete"` |
| `.Poll` | `"poll"` |
| `.Progress` | `"progress"` |
| `.Stop` | `"stop"` |
| `.Recover` | `"recover"` |
| `.Replace_Reserve` | `"replace"` |
| `.Park` | `"park"` |
| `.Answer_True`, `.Answer_False` | `"answer"` |
| `.Reconcile` | `"reconcile"` |
| `.Loss` | `"loss"` |
| `.Prompt_Reject` | `"prompt_reject"` |
| `.Prompt_Retry` | `"prompt_retry"` |

4. Add `cut_op_valid(op: string) -> bool` returning true only for `"-"` and the 14 distinct names in the table above. In `cut_init`, validate `cut_op_valid(arm.op)` and `arm.occur > 0` before storing each arm, calling `cut_fail()` on any violation.
5. Call `cut_op_name(record.event.op)` inside `cut_record`.
6. Add driver-guarded unit tests in `odin/runhost/` verifying `cut_op_name` for every `rs.Operation` value, `cut_op_valid` positive and negative names, and `cut_clock_apply` behavior across `.Absent`, `.Invalid` (asserting `fail == true` in-process without terminating the test runner), `.Valid` (including `start_ms == 0`), and `u64` overflow.
7. Add out-of-process negative controls in `tests/progress_cuts/check.py` verifying that both an unknown op name in `RH_CUT_ARM` and an `.Invalid` binding (corrupt binding or invalid `RH_RUN_ID` with `RH_CLOCK` pinned) cause the driver to exit 45.
8. Verify `tests/answer_cross/check.py`, `odin/runhost/tests/plan_question_check.py`, `tests/launch_profiles/check.py`, and `tests/progress_cuts/check.py` against the freshly built `noko` and `noko-driver` binaries.

---

## Repair 3. Provider Transport Reservation, Slot Drain, and Worker Lifetime

### Root Causes

Four concrete defects and two formal-verification gaps exist in `odin/providertransport/` and `tests/provider_transport/`:

1. **Unlocked PID copy in `slot_drain_live` (`launch_darwin.odin:148-154`)**
   `slot_drain_live` copies `pid := s.live` under `s.mu`, releases `s.mu`, and calls `slot_drain(s, pid, end_ns)`. During an unused reservation release (`release` -> `reservation_drop` -> `launch_drain_abort`), the owner sets `j.abort = 1` and calls `slot_drain_live`, while `launch_guard` observes `j.abort != 0`, transitions `j.state` from `JOB_READY` to `JOB_ENDED`, and also calls `slot_drain_live`. Both threads can copy the same `pid`. One reaps it and sets `s.live = 0`. The other calls `slot_reap_pid(s, pid, true)` on the already-reaped PID, receives `ECHILD` (`.Lost`), sets `s.poisoned = 1` and `s.violation = 1`, and leaves `s.busy = 1` permanently. This is the root cause of `simultaneous_reservations_admit_exactly_one` failing with `slot.busy == 1` and of downstream slot reuse failures.
2. **Concurrent `job_release` and missing `job_retained` ownership (`trust_super_darwin.odin:125-134, 193-198` and `launch_darwin.odin:166-181, 401-404`)**
   `trust_slot_reap` treats any non-idle job with `j.abort != 0` as abandoned and invokes `job_release(s, 0)` outside `s.mu`. While the owner is actively inside `launch_drain_abort`, a concurrent `launch_reserve` or `supervise` call can enter `job_release` at the same time, risking double `thread.join`/`thread.destroy` and double `c_close(fd)`. Conversely, when `trust_teardown` misses its `job_release` bound after a claimed launch, it does not latch `s.violation = 1` or mark the job retained for later supervision. In addition, `s.timing` fields are written without `s.mu` while `native_timing()` reads `s.timing` under `s.mu`.
3. **Parent retains child socketpair end `source` across spawn (`launch_darwin.odin:273-299`)**
   `source` (duped from `sv[1]`) is closed only via `defer _ = c_close(source)` at function exit instead of immediately after `j.seam` or `spawn_helper` returns. This violates `docs/migration/noko-transport-launch.md` line 92 and prevents `startup_exchange` from observing prompt EOF when a child exits early without replying, causing it to stall until `startup_end`.
4. **CoreFoundation `__CFInitialize` environment injection breaks real native helper startup (`launch_helper_darwin.odin:75-78`)**
   Although `spawn_helper` (`launch_image_darwin.odin:390`) passes a genuinely empty `envp := [1]cstring{nil}`, the native fixture (`host-none` / `host-speed`) links `CoreFoundation.framework` and `Security.framework`. On Darwin, loading `CoreFoundation.framework` runs `__CFInitialize` before `main()`, injecting a single entry `__CF_USER_TEXT_ENCODING=0x<hex>:0x<hex>:0x<hex>` into `environ` while descriptors `4..255` remain `EBADF`. `helper_inventory()` (`launch_helper_darwin.odin:76-77`) previously asserted `env^[0] == nil`, causing every real `posix_spawn` helper to exit with code 3 before startup challenge/ack. Path length, volume-path spaces, argv, stale fixture, Stat/POSIX constants, and open fds `>= 4` were ruled out; package tests passed earlier because they used forked seam children rather than real `posix_spawn` of a CoreFoundation-linked binary. In addition, `direct()` in `tests/provider_transport/launch/check.py:302-304` did not guard `mine.sendall(data)` / `mine.shutdown(socket.SHUT_WR)` against `OSError` on early child exit, preventing clean reporting of the child's actual exit code.
5. **Formal model gaps from prior review (`SlotOwnership.lean` and `SlotOwnership.qnt`)**
   - `SlotOwnership.lean` omitted `violation : Bool` from `Slot`, leaving the documented violation-latch invariant (`retained`, `jobRetained`, or `poisoned` implies `violation`, and `violation` is monotone/sticky) unproved.
   - `SlotOwnership.qnt` modeled `drain_retained` (setting `retained' = true`) but lacked supervisor reap actions for a retained child PID (`trust_slot_reap` handling `s.retained != 0`), lacked witness traces exercising `"Retain"` and supervisor reaping of a retained child, and `trust_slot_reap` did not route its retained-PID reap decision through `drain_decide` or latch `s.violation = 1` on retained `.Lost`.

### Invariants

1. **Single reap per owned PID** every `waitpid` and `kill` on `s.live` or `s.retained` occurs while holding `s.mu` after reading the PID inside that same critical section. A zero PID never invokes `waitpid` or `kill`.
2. **Genuine loss still poisons** an `ECHILD` or ambiguous `waitpid` error on a non-zero owned `s.live` or `s.retained` sets `s.poisoned = 1` and `s.violation = 1` and keeps `s.busy = 1` permanently.
3. **Sticky violation latch** any missed drain/join bound (`s.retained != 0` or `s.job_retained`) or lost child (`s.poisoned != 0`) latches `s.violation = 1`. Once latched, `s.violation` is never cleared by subsequent supervision, cleanup, or slot reuse.
4. **Exclusive job release and ABA prevention** `trust_slot_reap` only claims and releases a job when `s.job_retained` is true and `sync.atomic_load(&s.job.done) != 0` inside the same `s.mu` critical section, never merely because `j.abort != 0` and never after dropping `s.mu`. Both `job_release` and `trust_slot_reap` extract `thread` and `sock`, clear non-atomic fields, reset all atomic `Launch_Job` fields via atomic stores (`state`, `abort`, `done`, `sock`, `detect_ns`), and set `s.job_retained = false` while holding `s.mu`, then perform `thread.join`, `thread.destroy`, and `c_close` outside `s.mu`. This prevents double-join, double-close, ABA generation-steal across concurrent reapers, and non-atomic writes racing with atomic loads.
5. **No premature slot reuse** `slot_try_free` clears `s.busy = 0` under `s.mu` only when `s.retained == 0`, `s.live == 0`, `!s.job_retained`, `s.poisoned == 0`, and `s.job.state == JOB_IDLE`.
6. **Race-free timing** every write to `s.timing` in `launch_darwin.odin` and `trust_super_darwin.odin` holds `s.mu`.
7. **Prompt child-end close** `source` in `launch_start` is closed immediately after `j.seam` or `spawn_helper` returns, before `barrier(.After_Spawn)` and `startup_exchange`.
8. **Strict helper environment boundary** `spawn_helper` always passes a truly empty `envp := [1]cstring{nil}`. `helper_inventory()` accepts `environ` only when it is empty or contains at most one entry (`env^[1] == nil`) strictly matching `__CF_USER_TEXT_ENCODING=0x<hex>:0x<hex>:0x<hex>` (three colon-separated `0x` + `1..16` ASCII hex digit fields, exact end). Any second entry, any `DYLD_*`, any other variable, or any malformed value is refused with exit code 3. No hardcoded user/machine IDs, no general-purpose allowlist, and no semantic reading, forwarding, or logging of any environment value.

### Planned Changes

1. **Rewrite `slot_drain_live` (`odin/providertransport/launch_darwin.odin:148-154`)**
   Loop acquiring `s.mu` on each iteration and reading `pid := s.live` inside the lock.
   - If `pid == 0`, compute `ok := s.retained == 0 && sync.atomic_load(&s.poisoned) == 0`, unlock `s.mu`, and return `ok`.
   - If `pid != 0`, call `slot_reap_pid(s, pid, true)` while holding `s.mu`.
   - On `.Reaped`, set `s.live = 0`, record `s.timing.reap_ns = tick_ns()` if zero, compute `ok := s.retained == 0 && sync.atomic_load(&s.poisoned) == 0`, unlock, and return `ok`.
   - On `.Lost`, set `s.live = 0`, store `s.poisoned = 1` and `s.violation = 1`, unlock, and return `false`.
   - On `.Live`, if `tick_ns() >= end_ns`, set `s.live = 0`, set `s.retained = pid`, store `s.violation = 1`, unlock, and return `false`. Otherwise unlock `s.mu` and sleep 1 ms via `c_poll(nil, 0, 1)` before the next iteration.
   - Keep `slot_drain(s, pid, end_ns)` exclusively for single-owner `trust_teardown`.
2. **Add `job_retained` and lock `job_release` (`trust_super_darwin.odin` and `launch_darwin.odin`)**
   - Add `job_retained: bool` to `Trust_Slot` (`trust_super_darwin.odin:52-62`), protected by `s.mu`.
   - In `launch_drain_abort` (`launch_darwin.odin:401-404`), when `!ok`, lock `s.mu`, set `s.job_retained = true` if `sync.atomic_load(&s.job.state) != JOB_IDLE`, unlock, latch `s.violation = 1`, and set `st.facts.cleanup_failed = true`.
   - In `trust_teardown` (`trust_super_darwin.odin:193-198`), if `job_release` returns `false` or `!ok` with a non-idle job, lock `s.mu`, set `s.job_retained = true`, unlock, and latch `sync.atomic_store(&s.violation, 1)`.
   - Add two locked helpers in `launch_darwin.odin` called only while holding `s.mu`. First, `job_reset_locked(j: ^Launch_Job)` clears non-atomic fields (`gen`, `startup_end`, `prepared_ns`, `expire_ns`, `thread`, `seam`, `seam_ctx`, and test-only `seam_exchange`) and resets every atomic field using `sync.atomic_store` (`state = JOB_IDLE`, `abort = 0`, `done = 0`, `sock = -1`, `detect_ns = 0`). Also initialize `s.job` in `launch_reserve` under `s.mu` using atomic stores for those atomic fields so no non-atomic struct assignment ever races with concurrent atomic loads. Second, `job_claim_locked(s: ^Trust_Slot, require_retained: bool) -> (th: ^thread.Thread, fd: c.int, claimed: bool, idle: bool)` checks `sync.atomic_load(&s.job.state) == JOB_IDLE` (returning `idle = true`), checks `(!require_retained || s.job_retained) && sync.atomic_load(&s.job.done) != 0`, and when satisfied extracts `th := s.job.thread` and `fd := sync.atomic_exchange(&s.job.sock, -1)`, calls `job_reset_locked(&s.job)`, sets `s.job_retained = false`, and returns `claimed = true`.
   - In `job_release` (`launch_darwin.odin:166-181`, used by single-owner `launch_drain_abort` and `trust_teardown`), wait for `sync.atomic_load(&j.done) != 0` until `end_ns` (returning `false` on timeout). Once done, acquire `s.mu`, call `th, fd, claimed, idle := job_claim_locked(s, false)`, and unlock `s.mu`. If `idle`, return `true`. If `!claimed`, return `false`. Outside `s.mu`, call `thread.join(th)`, `thread.destroy(th)`, and `c_close(fd)` when present, and return `true`.
   - In `slot_try_free`, check `s.job_retained` alongside `s.retained`, `s.live`, `s.poisoned`, and `s.job.state`.
   - In `trust_slot_reap` (`trust_super_darwin.odin:125-134`), while still holding `s.mu`, check `if s.job_retained`. If true, call `th, fd, claimed, _ := job_claim_locked(s, true)` inside the same `s.mu` critical section, unlock `s.mu`, and if `!claimed` return `false` (worker still running). When `claimed`, join and destroy `th` and close `fd` outside `s.mu`, then return `slot_try_free(s)`. If `s.job_retained` is false, read `owns_job := sync.atomic_load(&s.job.state) != JOB_IDLE`, unlock `s.mu`, and return `slot_try_free(s)` only when `had_retained && !owns_job`. Never release on `j.abort != 0` during an active owner drain, and never release a newly admitted job after unlocking `s.mu`.
   - Wrap all writes to `s.timing` (`admit_ns`, `spawn_return_ns`, `worker_done_ns`, `detect_ns`, `invalidate_ns`, `return_ns`) under `s.mu`.
3. **Close `source` immediately after spawn (`odin/providertransport/launch_darwin.odin:273-299`)**
   - Change line 277 to `defer if source >= 0 { _ = c_close(source) }`.
   - Immediately after `j.seam` / `spawn_helper` returns (before `barrier(.After_Spawn)` and `startup_exchange`), execute `_ = c_close(source); source = -1`.
   - Keep every `ODIN_TEST` reference strictly inside `odin/providertransport/launch_darwin.odin` so `tests/provider_transport/gate/evidence.py` (`source_hooks`) continues to pass with zero modifications to `odin/providertransport/fd_darwin.odin`. Under `when ODIN_TEST` inside `launch_darwin.odin`, add `seam_exchange: bool` to `Reservation` and `Launch_Job`, copy `n.reservation.seam_exchange` into `j.seam_exchange` during `launch_reserve`, and run `startup_exchange(j, pid)` in `launch_start` when `use_seam && j.seam_exchange`, leaving existing sleeping stand-in seam tests unchanged.
4. **Extract pure slot-lifecycle transition helpers for formal replay**
   - Factor the pure state-transition decisions of `slot_drain_live`, `job_release`, `trust_slot_reap`, and `slot_try_free` into small pure functions inside `odin/providertransport/launch_darwin.odin` (no extra non-test `.odin` file) so Quint ITF traces can replay directly through the production decision logic.
   - Route `trust_slot_reap`'s retained-PID reap decision (`odin/providertransport/trust_super_darwin.odin:111-125`) through `drain_decide(s.retained, reap, false)` under `s.mu`: `.Reaped` clears `s.retained = 0`; `.Poison` clears `s.retained = 0`, latches `s.poisoned = 1` and `s.violation = 1`, unlocks, and returns `false`; `.Wait` unlocks and returns `false`.
5. **Tighten `helper_inventory()` for Darwin CoreFoundation initialization (`odin/providertransport/launch_helper_darwin.odin`, `tests/provider_transport/launch/host/main.odin`, `tests/provider_transport/launch/check.py`)**
   - Keep `spawn_helper` (`odin/providertransport/launch_image_darwin.odin:390`) passing `envp := [1]cstring{nil}` unchanged.
   - In `odin/providertransport/launch_helper_darwin.odin`, add a pure `@(private)` allocation-free predicate (no `ODIN_TEST` guard, no logging, no hardcoded user/machine ID) called by `helper_inventory()`:
     - Accept `env == nil || env^ == nil || env^[0] == nil`.
     - Otherwise require `env^[1] == nil` and validate `string(env^[0])` strictly against `__CF_USER_TEXT_ENCODING=0x<hex>:0x<hex>:0x<hex>` where each `<hex>` is 1 to 16 ASCII hexadecimal digits (`0-9`, `a-f`, `A-F`) with exact end-of-string and no extra characters.
     - Reject any second entry, any `DYLD_*` variable, any other variable, or any malformed value (causing `helper_main` to exit 3).
   - Update the matching comments in `odin/providertransport/launch_helper_darwin.odin` and `tests/provider_transport/launch/host/main.odin:111-113` to match `docs/migration/noko-transport-launch.md`.
   - In `tests/provider_transport/launch/check.py:302-304`, wrap `mine.sendall(data)` and `mine.shutdown(socket.SHUT_WR)` in `try/except OSError` so `p.wait(timeout=20)`, `mine.close()`, and `expect(code == want, ...)` always execute and report the child's actual exit status on early exit.
   - In `tests/provider_transport/launch/check.py` `direct()`, add a negative case passing a valid socketpair on fd 3 and `env={'NOKO_SECRET_MARKER': '1'}` expecting exit code 3 and empty reply `b""`.

### Test, Proof, and Negative Control Obligations

1. **Odin tests (`odin/providertransport/launch_darwin_test.odin`, tested in `-o:none` and `-o:speed` with `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`)**
   - Extend `simultaneous_reservations_admit_exactly_one` to assert `poisoned == 0`, `violation == 0`, `live == 0`, `retained == 0`, `job.state == JOB_IDLE`, `job_retained == false`, and `busy == 0`.
   - Add a repeated concurrent abort-versus-`launch_guard` regression test running multiple iterations of `reserve_guarded` followed by `unreserve`/`release` across 5 ms guard-poll boundaries and failure-after-spawn paths, asserting clean slot state on every iteration.
   - Add a test confirming that a genuine `ECHILD` on a live owned PID (`s.live = 1`) still poisons the slot and keeps `busy == 1`.
   - Add a test exercising concurrent `reserve_guarded` and `trust_slot_reap` calls during an active `launch_drain_abort`, asserting no double-join, no double-close, and clean slot release.
   - Add a test where a claimed `trust_teardown` misses `job_release` (worker held behind a barrier), asserting `violation == 1`, `job_retained == true`, and that a later `trust_slot_reap` frees the slot cleanly once the worker finishes.
   - Add a test using a seam child that exits immediately without replying (with `seam_exchange = true`), asserting `reserve_guarded` fails promptly (well below `startup_end`) rather than timing out.
   - Add unit tests for the `helper_inventory()` environment predicate covering empty environ, valid `__CF_USER_TEXT_ENCODING=0x<hex>:0x<hex>:0x<hex>` triples (lowercase/uppercase/multi-digit), second-entry rejection, `DYLD_*` and `NOKO_SECRET_MARKER` rejection, and malformed value rejection (missing `0x`, non-hex, empty field, wrong field count, overlong field, trailing whitespace).
   - Add retained-PID supervision regression tests confirming: (a) a child moved to `s.retained` on a drain deadline miss latches `s.violation = 1`, keeps `s.busy == 1` across `slot_try_free` and `trust_slot_reap` while live, and frees the slot cleanly once reaped by `trust_slot_reap` while `s.violation` remains `1`; and (b) a retained PID returning `ECHILD` in `trust_slot_reap` clears `s.retained`, latches `s.poisoned = 1` and `s.violation = 1`, and keeps `s.busy == 1`.
2. **Lean 4 proof (`tests/provider_transport/SlotOwnership.lean`)**
   - Model the slot state `(busy, live, retained, poisoned, violation, jobRetained, spawned, job, reaps, joins)` and every transition (reserve, spawn, drainLive, superviseReap, finish, ownerRelease, ownerMiss, superviseRelease, tryFree).
   - Latch `violation := true` on `drain .lost`, `drain (.alive true)` (retain), `drainRetained .lost`, and `ownerMiss`, and preserve `s.violation` across all other transitions.
   - Prove with zero `sorry` and zero custom axioms (`axiom audit ok`) five properties over all reachable traces: (1) a live or retained PID is reaped at most once and never triggers false poison when concurrently drained; (2) a worker thread is joined at most once and `trust_slot_reap` never joins while an active owner is draining; (3) `busy = false` implies `live = false`, `retained = false`, `jobRetained = false`, `poisoned = false`, and `job = .idle`; (4) genuine `ECHILD` permanently poisons the slot and keeps `busy = true`; and (5) `retained = true ∨ jobRetained = true ∨ poisoned = true` implies `violation = true`, and `violation` is sticky (`Step s t → s.violation = true → t.violation = true`).
3. **Quint witnesses and Odin replay (`tests/provider_transport/SlotOwnership.qnt` and `launch_darwin_test.odin`)**
   - Maintain the independent Quint model of the slot and job lifecycle with `violation: bool` and invariants matching the Lean theorem (`retained implies violation`, `jobRetained implies violation`, `poisoned implies violation`).
   - Add actual supervisor retained-PID reap actions (`supervise_reap_live`, `supervise_reap_reaped`, `supervise_reap_lost`) routed through `drainOut(retained, reap, false)` and emitting `obs` records (`kind: "drain"`, `pid: retained`, `expired: false`).
   - Generate deterministic ITF witness traces covering concurrent owner-abort vs guard-expiry drain (`dual_drain_run`), active drain vs concurrent supervise (`active_supervise_run`), claimed teardown miss followed by supervise recovery (`teardown_miss_run`), genuine `ECHILD` poison (`echild_run`), retained-PID deadline miss followed by supervisor live-wait and reap (`retained_pid_reap_run`), and retained-PID `ECHILD` poison (`retained_pid_lost_run`).
   - Replay all six witnesses through the production Odin decision functions (`drain_decide`, `claim_decide`, `free_decide`) in `slot_witnesses_replay_through_production`, asserting every decision outcome including `"Retain"` and `"Wait"` is observed alongside `"Idle"`, `"Reaped"`, `"Poison"`, `"Claim"`, `"Refuse"`, `"Free"`, and `"Held"`.
4. **Real failure control**
   - Preserve all negative controls in `tests/provider_transport/gate/run.py` (`slot_ownership`), proving that reintroducing either `UNLOCKED_PID_COPY` or `RELEASE_ON_ABORT` violates `safe` in Quint, and mutating the production `claim_decide` guard fails witness replay.
5. **Acceptance check**
   - Verify `tests/provider_transport/launch/check.py` passes all native scenarios (`ready`, `sentinels`, `exclusion`, `blocked_before_pid`, `blocked_after_pid`, `cancel`, `stall_reply`, `stall_request`, `stall_startup`, `expiry`, and `direct` including the `NOKO_SECRET_MARKER` exit-3 case) in both `-o:none` and `-o:speed` with zero leaked processes and zero weakened bounds.
6. **Mise wiring**
   - Preserve the Lean proof and Quint witness replay checks wired into `verify:provider-transport` in `mise.toml` so they run as part of `mise run test` while preserving all existing tasks and `Session.lean` / `Session.qnt`.

---

## Repair 4. Loopback TLS Adapter Manifest Alignment (Deferred)

> Deferred to a separate one-time review after Repair 3 and native launch acceptance pass. Do not modify the reviewed TLS fixture or generate `tests/provider_transport/loopback_tls/adapter-manifest.json` in this revision.

### Root Cause

`tests/provider_transport/loopback_tls/check.py` requires `tests/provider_transport/loopback_tls/adapter-manifest.json` (checked in `require_prerequisites` at line 168) containing the reviewed SHA-256 digests of all 16 non-test files in `odin/providertransport/`, all vendored files in `vendor/odin-http-client/odin/http/`, the 4 templates, `cases.json`, and the `S1` substitution span in `resolve_darwin.odin`. That manifest file is currently absent from the checkout.

### Invariants

1. `check.py` never generates, modifies, or bypasses `adapter-manifest.json`.
2. `adapter-manifest.json` is generated only after Repair 3 edits to `odin/providertransport/` are complete and independently verified against `tests/provider_transport/loopback_tls/adapter-design.md`.
3. All 16 non-test files in `odin/providertransport/`, the vendored `http` files, the 4 templates, substitutions `S0` through `S6`, and the 24 frozen rows in `cases.json` match the design with no extra files, no symlinks, and no relaxed TLS or hostname checks.
4. All 22 checks in `selfcheck.py` and all 24 by 2 matrix cells in `check.py` pass locally on loopback `127.0.0.1` with disposable PKI and zero external network contact.

### Planned Changes

1. After Repair 3 is implemented and verified, independently audit the 16 non-test files in `odin/providertransport/`, `vendor/odin-http-client/odin/http/*.odin`, `tests/provider_transport/loopback_tls/templates/*`, substitutions `S0` through `S6`, and `cases.json` against `adapter-design.md`.
2. Run the documented review-time tool once from the repository root (`mise exec -- python -B tests/provider_transport/loopback_tls/make_manifest.py`) to produce `tests/provider_transport/loopback_tls/adapter-manifest.json` and include it in the checkout.
3. Run `tests/provider_transport/loopback_tls/selfcheck.py` under an isolated private temp directory under `.raven`, followed by `tests/provider_transport/loopback_tls/check.py`.

---

## Verification Plan

The verification step owns the following checks against the implemented Repair 3 changes (Repair 4 / TLS manifest alignment remains separate).

1. `git diff --check HEAD` and the scoped combination inventory validator.
2. `mise run --jobs 1 noko:raven`.
3. Run `slot_ownership` in `tests/provider_transport/gate/run.py` under `.raven/raven builds run` (Lean 4 proof with zero `sorry` / axiom audit ok, Quint typecheck and simulation, ITF witness generation, Odin witness replay in both `-o:none` and `-o:speed`, both Quint defect controls, and the production mutant control).
4. Run `odin test odin/providertransport -vet -thread-count:1 -define:ODIN_TEST_THREADS=1 -keep-executable -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` in both `-o:none` and `-o:speed`.
5. Run `mise exec -- python -B tests/provider_transport/launch/check.py` (passing both `-o:none` and `-o:speed` across `ready`, `sentinels`, `exclusion`, `blocked_before_pid`, `blocked_after_pid`, `cancel`, `stall_reply`, `stall_request`, `stall_startup`, `expiry`, and `direct` including the `NOKO_SECRET_MARKER` exit-3 check).
