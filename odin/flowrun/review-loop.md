REJECTED

# Implementation review: `odin/flowrun` (`noko workflow run`)

Independent review of the current `odin/flowrun` and `odin/cmd/noko` implementation
against `odin/flowrun/design.md` (approved SHA-256 `418962ce…`),
`odin/flowrun/design-review.md`, `odin/flowrun/proofs/Flowrun.lean` (approved
SHA-256 `71c6ac4c…`), the Rust reference snapshot
`.raven/noko-flowrun-reference/crates/core` (`3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`),
`odin/flowrun/check.py`, `odin/flowrun/tests/check.py`, and
`.raven/noko-flowrun-check.log`. No prior `odin/flowrun/review.md` existed in
this checkout.

## Verdict

`approved: false` — Five blocking issues must be repaired before approval:
two empirically reproduced functional/validation bugs violating `design.md`,
one reusable-API preflight/proof-correspondence gap, missing `tests.md` and
incomplete/overwritten negative-control logs, and multiple missing acceptance
tests explicitly mandated by `design.md` items 2–6.

## What passed review

- **Narrow CLI routing (`odin/cmd/noko/main.odin:23-32`):** Exact
  `len(args) >= 3 && args[1] == "workflow" && args[2] == "run"` dispatch before
  the `workflow` fallback cleanly preserves `workflow serve`, `workflow inspect`,
  `pdf`, `ai`, `--version`, and `DISCOVERY`.
- **Lean/Quint/Odin scheduler core (`odin/flowrun/machine.odin`, `flowrun.qnt`, `replay/main.odin`):**
  `sched_init`, `sched_issue`, `sched_settle_success`, `sched_settle_fail`, and
  `sched_stop` closely mirror `Flowrun.lean`'s `schedStep` (monotone `u32`
  serials, batch-open guard `b <= limit - used`, disjoint item states, exact
  live-ticket equality, terminal absorption). External ITF replay in
  `replay/main.odin` drives the production procedures without deriving actual
  state from expected fields, and `.raven/noko-flowrun-check.log` confirms
  7 directed + 120 random traces (`seed 12345`, `--backend rust`) replayed in
  both debug and `-o:speed` with `leaks=0 bad_frees=0`.
- **Approved design/proof integrity and package isolation:**
  `verify-design.sh flowrun recheck` exited `0` with clean axiom audit
  (`712 declarations, 379 theorems, only propext/Classical.choice/Quot.sound`).
  `deps.py` confirmed `odin/flowrun` imports only `odin/flowgraph`,
  `odin/adapter`, and `vendor/miko/agent` (transitively `claude`/`process`/`wire`)
  and forbids `cmd`, `flowapi`, `aicli`, `pdfcli`, and `cliargs`.
- **Single-writer runner & Darwin host concurrency (`odin/flowrun/run.odin`, `host_darwin.odin`):**
  Alternating `196,633`-byte buffers avoid `Pass`/join aliasing; workers touch
  only their dedicated `Job` record and publish via atomic `.Release` store
  observed by `.Acquire` load plus `thread.join`; `drain()` joins all started
  jobs before freeing `Runner`; `snap.backing` is zeroed and freed immediately
  after `plan_compile`; agent dispatch uses per-attempt fresh
  `adapter.Authorization` (`.Claude_Code`, `.Deny_All`, `.NoTools`, fixed
  `PATH=/usr/bin:/bin`, caller `HOME`, no workflow-supplied launcher/env/tools)
  and frees `Step_Outcome` with the originating allocator.
- **Rust parity scope:** Simplifications relative to
  `.raven/noko-flowrun-reference/crates/core` (`noko-workflow`, `noko-runner`:
  closed `noko-local-v1` dialect, exact byte `equals`/`otherwise` routing,
  1..8 literal fanout items with concurrency 1..2, nonrenewable shared step
  budget, fail-fast single invocation, no shell/resume/persistence/network)
  match the approved capability map in `design.md`.

## Blocking findings and required repairs

### 1. CLI parser accepts options after `FILE` (`odin/flowrun/decide.odin:88-96`, `odin/flowrun/flowrun_test.odin:634`)

- **Contract (`design.md` line 40):** *"Options precede exactly one file."*
- **Defect:** `decide()` only checks `if have_file` inside `if a[0] != '-'`, so
  options following the file operand are accepted. `test_decide_argv`
  (`flowrun_test.odin:634`) even asserts `{{"f.json", "--max-steps", "256"}, .None}`.
- **Evidence:** Running `.raven/noko-flowrun/check.3ms9h8un/noko-debug workflow run <tmp>/ex.json --max-steps 1`
  returned `exit 0` with stdout `go\n` instead of `exit 2` with stderr
  `noko: workflow run: usage\n`.
- **Repair:**
  1. In `odin/flowrun/decide.odin`, reject any argument once `have_file` is
     true (`if have_file { return {}, .Usage }` at the start of the `for` loop).
  2. Update `odin/flowrun/flowrun_test.odin:634` to expect `.Usage` for
     `{"f.json", "--max-steps", "256"}` (and any option after `FILE`).
  3. Add a production CLI test in `odin/flowrun/tests/check.py` asserting that
     options after `FILE` fail with `usage` (exit 2), empty stdout, and zero launches.

### 2. Preflight graph validation allows `.Join` steps to target `.Worker` or `.Join` steps (`odin/flowrun/plan.odin:882-899`)

- **Contract (`design.md` lines 89–90):** *"Its worker step must have no outgoing
  transitions and be exclusive to this target. Join is a distinct ordinary pass
  or agent step with this single incoming wave."*
- **Defect:** In `build()` (`plan.odin:885-895`), the check verifying that
  `.Local` and `.Branch` targets have `role == .Ordinary` is placed inside
  `case .Ordinary:` only and is skipped when `st.role == .Join`.
- **Evidence:** Reproduced against `.raven/noko-flowrun/check.3ms9h8un/noko-debug`:
  - A plan with `start -> branch(s1, s2)`, `s1 -> fanout(w1, j1)`,
    `s2 -> fanout(w2, j2)`, and `j1 -> local -> w2` compiled and executed
    (`exit 0`, stdout `["x"]\n`), entering wave 2's worker `w2` as an ordinary sink.
  - Replacing the last edge with `j1 -> local -> j2` likewise compiled and
    executed (`exit 0`, stdout `["x"]\n`), giving join `j2` a second incoming
    edge outside its wave.
- **Repair:**
  1. In `odin/flowrun/plan.odin`, move the `if st.succ == .Local || st.succ == .Branch`
     target-role check out of `case .Ordinary:` so it runs for every step
     (including `.Join`).
  2. Add negative preflight tests in `odin/flowrun/flowrun_test.odin` and
     `odin/flowrun/tests/check.py` for `join -> local -> worker`,
     `join -> local -> join`, and `join -> branch -> worker/join`.

### 3. Reusable `run()` API skips typed `Grant` validation; public `remaining_ms` misses upper budget bound (`odin/flowrun/run.odin:489-509`, `odin/flowrun/machine.odin:289-298`)

- **Contract (`design.md` lines 9, 45–46, 117 & `Flowrun.lean:218-226`):**
  *"No node effect until the complete immutable plan, all possible routes,
  payloads, bounds and caller authority pass."* *"Validate typed options as well
  as argv."* `Flowrun.lean` defines `remainingU64` with `1 <= budget <= MAX_DEADLINE_MS_U64`.
- **Defect:**
  - `run()` validates `cfg.deadline_ms`, `cfg.max_steps`, and
    `plan.agents > 0 && cfg.grant == nil`, but never validates `cfg.grant`'s
    fields (`executable`, `working_dir`, `home`, optional `model`) when
    `cfg.grant != nil`. An API caller passing an invalid `Grant` (e.g.,
    relative path, oversize `working_dir > 1023`, NUL, invalid UTF-8, or bad
    `model`) passes preflight and runs non-agent nodes before failing later.
  - Public `remaining_ms(start, now, budget)` in `machine.odin:289-298` does not
    reject `budget > MAX_DEADLINE_MS` (returning `ok = true` outside the
    `remainingU64` domain).
- **Repair:**
  1. In `odin/flowrun/run.odin`, when `cfg.grant != nil`, validate
     `abs_path_ok(g.executable, MAX_PATH_BYTES)`,
     `abs_path_ok(g.working_dir, MAX_WORKDIR_BYTES)`,
     `abs_path_ok(g.home, MAX_HOME_BYTES)`, and
     `len(g.model) == 0 || model_ok(g.model)` before allocating `Runner` or
     issuing any effect (return `.Usage` on failure).
  2. In `odin/flowrun/machine.odin`, guard `if budget < 1 || budget > MAX_DEADLINE_MS { return 0, false }`
     in `remaining_ms` to match `Flowrun.lean:remainingU64` unconditionally.
  3. Add native unit tests for invalid typed `Grant` fields passed to `run()`
     (asserting zero effects) and `remaining_ms` with `budget == 0` and
     `budget == MAX_DEADLINE_MS + 1`.

### 4. Missing required `odin/flowrun/tests.md` and overwritten/unrecorded negative-control logs (`odin/flowrun/check.py:113-117, 296-399`)

- **Contract (`design.md` lines 245, 288–294):** *"Keep exact commands, seeds,
  coverage counts, complete log paths and final statuses in tests.md."*
  *"Before each negative control run its exact pristine case to completion and
  check its full oracle ... Record the clean and mutant logs."*
- **Defect:**
  - `odin/flowrun/tests.md` is missing from the repository.
  - In `odin/flowrun/check.py`, `ok()` (`line 114`) overwrites
    `{stage}.note.log` on every call, so `.raven/noko-flowrun/check.3ms9h8un/replay-negative.note.log`
    contains only the last line (`malformed trace 'trailing-junk' rejected (exit 1)`).
    `replay_once()` (`lines 296-302`) never writes the pristine or mutant replay
    command output to any log file.
  - For the six malformed trace controls (`check.py:369-398`) and the CLI oracle
    controls (`tests/check.py:366-388`), the pristine case is run once before
    the batch rather than before each negative control.
- **Repair:**
  1. In `odin/flowrun/check.py`, record distinct clean and mutant log files for
     every negative control (recording command, exit status, and full output),
     stop overwriting `{stage}.note.log` (append or use per-item log names), and
     run the pristine case before each negative control (including each
     malformed-trace control and each CLI/launch oracle mutant in `tests/check.py`).
  2. Write `odin/flowrun/tests.md` containing the exact commands, seeds,
     coverage counts, complete log paths (including clean and mutant logs), and
     final exit statuses from a fresh green foreground run.

### 5. Missing acceptance-test coverage required by `design.md` items 2–6 (`odin/flowrun/flowrun_test.odin`, `odin/flowrun/tests/check.py`, `odin/flowrun/tests/claude_fixture.py`, `odin/flowrun/check.py`)

- **Item 2 (`design.md:259-262`):**
  - Missing tests for **maximum 4096-byte text** (accepted) and **4097-byte text**
    (rejected in plan and in agent result), **empty (`""`)** and **non-UTF-8 / NUL**
    dynamic agent results, and **short reads / short writes** (add injected
    short-read/short-write host tests or pipe/partial-write tests in addition to `EPIPE`).
- **Item 3 (`design.md:269`):**
  - Missing **cleanup error** test (`outcome.cleanup_failed == true` must fail
    without publishing or leaking output). Add a test exercising cleanup failure
    (e.g., via an adapter-level test helper for `agent_job` outcome mapping and/or
    a fixture case that triggers nonzero/unclean teardown after emitting a result).
- **Item 4 (`design.md:273-275`):**
  - Missing **held pipes** test (fixture spawning a grandchild holding
    stdout/stderr open that must be terminated with its process group).
  - `gone(pid)` in `odin/flowrun/tests/check.py:194-207` only checks
    `os.kill(pid, 0)` and never checks the **fixture process group**
    `os.kill(-pid, 0)` (unlike `odin/aicli/tests/check.py:141`). Update `gone()`
    to verify the entire process group is gone.
  - Missing **stable descriptor count** assertion (section 7 of
    `odin/flowrun/tests/check.py:585-602` is titled *"descriptor hygiene"* but
    never checks open FD counts) and **no pending threads** verification across
    repeated runs (e.g., check `/dev/fd` count stability and worker thread
    teardown in a native Darwin host test and/or CLI loop).
- **Item 5 (`design.md:281`):**
  - `stage_preserve` in `odin/flowrun/check.py:458-462` only asserts
    `bool(proc.stdout)` for `noko workflow serve --help` instead of comparing
    exact bytes against an independent golden. Add exact byte goldens for
    `workflow serve --help`, `workflow inspect`, `ai --help`, `pdf --help`, and
    `--version` (or assert exact golden bytes directly in `stage_preserve`).
  - Add CLI denial tests for relative/over-limit `--workdir` (>1023),
    relative/over-limit `--home` (>4096), and over-limit `--claude` (>4096).
- **Item 6 (`design.md:282-287`):**
  - Add native tests (prefer an external-package test or dedicated API test)
    that:
    1. **poison and free** the input JSON byte slice immediately after
       `plan_compile`, then execute `run()` and verify exact output;
    2. **poison** completion byte buffers immediately after `job_complete` /
       `settle` and verify stored wave/final bytes are unaffected;
    3. inject **worker creation failure (`host.start == false`) with a live sibling**
       (`AGENT_WAVE` with `fail_start_at = 2`), verifying sibling stop/join
       (`f.joins == 1`), `res.used == 3`, `code == .Internal`, no join launch,
       and zero leaks;
    4. test **cancellation racing a completed success** (a finished `.Ok` job
       with `done == 1` when `cancelled()` is true at `reap()`'s boundary must
       settle as `.Cancelled` with `output == nil`, not `.None`);
    5. fix `flowrun_test.odin:205` (`"escaped duplicate key"`) to actually use
       an escaped key such as `"\u0069d":"x"`.

## Non-blocking hygiene note

- Mark internal parser structs `Raw_Step` and `Raw_Trans` in
  `odin/flowrun/plan.odin:153-169` as `@(private)` so they are not exported in
  the public `flowrun` package surface.
