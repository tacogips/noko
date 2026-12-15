# Noko `aicli` implementation review (`noko ai run`)

## Verdict: CHANGES REQUESTED

`mise run test:aicli` passes end-to-end with exit status `0` (verified both in coordinator log `.raven/noko-aicli/gate.log` and independently in `.raven/noko-aicli/review-test-aicli.log`), and all core safety properties — explicit `--authorize-launch` consent, single dispatch, fixed `HOME` + `PATH=/usr/bin:/bin` child environment, opaque `--` prompt handling, terminal-evidence gating, R1 late-cancel `disarm`-then-read ordering, Darwin ABI/signal handling, bounded memory with zero leaks/bad frees, and sanitized fixed diagnostics — are solidly implemented and verified against real offline processes.

However, independent source audit and adversarial probing (`.raven/noko-aicli/review-probe.log`) identified **four concrete defects** that should be repaired before sign-off:

1. **Replay decode bug (`odin/aicli/replay/main.odin:282-287`)**: `decode_expected` checks `e.prompt_len < 0 || e.deadline_ms < 0` *before* decoding `promptLen` and `deadlineMs`, making those checks dead code (reproduced: negative `promptLen`/`deadlineMs` bypass `DECODE` and fall through to `STATE_MISMATCH`).
2. **Mutable exported option tables and leaked internal symbols (`odin/aicli/decide.odin:24-34, 36-85`, `odin/aicli/render.odin:47`)**: `RUN_OPTIONS` and `TOP_OPTIONS` are mutable exported package globals (`:=`) in an importable library package, allowing an importing package to mutate CLI option specs (including `authorize-launch`) at runtime; internal helpers are also exported outside the §4 API.
3. **Missing design-required package tests (`odin/aicli/aicli_test.odin`)**: `design.md` §14 explicitly requires testing allocation failure of the stdin buffer (`run.odin:85-87, 146-148`, currently uncovered), and `design.md` §2 calls for a package test scanning direct imports for forbidden subtrees (`vendor/miko/claude`, `vendor/miko/process`, `core:os`).
4. **Signal-vs-EOF race in executable test suite (`odin/aicli/tests/check.py:391-403`)**: the stdin-wait signal test uses `proc.communicate(timeout=10)` immediately after `proc.send_signal(sig)`, which closes `proc.stdin` and races EOF (`Invalid_Prompt`, exit `2`) against signal delivery (`Cancelled`, exit `130`), unlike the stdin-deadline test directly below it (lines 409–418) which uses `proc.wait()`.

No production code, proof, model, replay, test, `mise.toml`, or file outside `odin/aicli/review.md` was edited by this review (all scratch outputs and logs live under `.raven/noko-aicli/`). None of the requested fixes require touching `design.md`, `design-review.md`, or `proofs/Aicli.lean`.

---

## Verification Evidence

### Reviewed Artifacts & Digests
Verified with `shasum -a 256` from `/Users/taco/gits/tacogips/noko`:
- `odin/aicli/proofs/Aicli.lean`: `6e2176d875ffa3efea3016b010f5d28791694eade29f277047006dbf90cda92f` (matches `design-review.md` and `.raven/noko-aicli/co-proof.log`)
- `odin/aicli/design.md`: `b7538f90387da563e2eb92e61be090f5ef05fcb46de64b81f74f22a0f48bb880`
- `odin/aicli/design-review.md`: `efce524507b1580c29db04310cc749923213562de209cdbf03afacb28f88cafb`
- All 12 implementation/model/replay/test files match `.raven/noko-aicli/co-check.log` and `.raven/noko-aicli/gate.sha256` byte-for-byte.

### Existing Coordinator Logs Inspected
- `.raven/noko-aicli/co-proof.log`: `axiom audit ok: odin/aicli/proofs/Aicli.lean (1135 declarations, 465 theorems, only propext/Classical.choice/Quot.sound)`, `exit 0`.
- `.raven/noko-aicli/co-check.log`: `32/32` Odin package tests passing, `29/29` Quint `*_run` tests passing, `Replayed 29 traces (aicli) leaks=0 bad_frees=0`, `11/11` replay mutation/invalid rejections, `533/533` `check.py` conditions with `0` failures.
- `.raven/noko-aicli/gate.log`: full `mise run test:aicli` run completed in `1239.62s` (`deps.py`, Lean audit, 29 `_run` replays, 11 mutation/invalid rejections, 100-trace simulation + replay, 1,000-sample `quint run`, 32/32 Odin tests and 533/533 `check.py` checks in both `-debug` and `-o:speed`). Note: `.raven/noko-aicli/build.log` only contains line 1 (`[build:noko] $ mkdir -p .raven/bin`) even though `.raven/bin/noko` (`424216` bytes) exists on disk.

### Independent Foreground Verification Runs

| Check | Command | Exit | Complete Log | Summary |
|---|---|---:|---|---|
| Full `aicli` gate | `mise run test:aicli` | `0` | `.raven/noko-aicli/review-test-aicli.log` | `verify:packages` + `deps.py odin/aicli/cmd` OK; `verify-design.sh` OK (`1135` decls, `465` theorems, standard axioms only, SHA-256 OK); `odin check` & `odin build replay` 0 warnings; `quint test` **29/29** `_run` passed; replayed 29 traces (`leaks=0 bad_frees=0`); rejected `mutated-launches.itf.json`, `marker.itf.json`, and 9 `invalid-*.itf.json`; `raven quint simulate` 100×60 (seed `12345`) OK + replayed 100 traces (`leaks=0 bad_frees=0`); `quint run --invariant=safe` 1,000×60 (seed `12345`) OK; `odin test` **32/32** passed in `-debug` (`79.716ms`) and `-o:speed` (`10.971ms`) with `-vet`, `ODIN_TEST_THREADS=1`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`; `tests/check.py` **533/533** conditions (`0` failures) in both `-debug` and `-o:speed`. |
| Darwin libc ABI check | Compiled & executed C header probe (`<signal.h>`, `<poll.h>`, `<errno.h>`, `<time.h>`) via `cc` | `0` | stdout in session | Confirmed `sizeof(struct sigaction)=16` (`sa_handler@0`, `sa_mask@8` 4B, `sa_flags@12` 4B), `sizeof(struct pollfd)=8` (`fd@0`, `events@4`, `revents@6`), `SIGHUP=1`, `SIGINT=2`, `SIGPIPE=13`, `SIGTERM=15`, `SIG_DFL=0`, `SIG_IGN=1`, `POLLIN=0x1`, `POLLOUT=0x4`, `EINTR=4`, `EAGAIN=35`, `CLOCK_MONOTONIC_RAW=4` — exact match with `odin/aicli/host_darwin.odin`. |
| Focused offline adversarial probes | Built `noko` (`-vet -vet-packages:main,aicli -o:speed`) and `replay` under `.raven/noko-aicli/review-probe-*` and ran 17 replay & real-binary probes | `0` | `.raven/noko-aicli/review-probe.log` | Reproduced **F1** (`neg-promptLen` and `neg-deadlineMs` returned `STATE_MISMATCH` instead of `DECODE`, while `neg-launches` and `neg-faults` returned `DECODE`). Verified 13 real-binary edge cases not covered by `check.py`: syntax+`--prompt-stdin` held open (`rc=2`, `killed=False`, `calls=0`), help+`--prompt-stdin` held open (`rc=0`, `killed=False`, `calls=0`), NUL byte on stdin (`rc=2`, `calls=0`, `Invalid_Prompt`), empty literal prompt (`rc=2`, `calls=0`, `Invalid_Prompt`), closed stdin `0<&-` (`rc=1`, `calls=0`), `--deadline-ms=1` held-open stdin (`rc=124`, `killed=False`, `calls=0`), `--deadline-ms=86399000` (`rc=0`, `calls=1`), `--deadline-ms=-1` (`rc=2`, `calls=0`), `--claude=` (`rc=2`, `calls=0`), closed stdout (`EPIPE`) on `--help` and `--version` (`rc=1`, no signal death), exact `1,048,576`-byte stdin (`rc=0`, `calls=1`, byte-exact), `1,048,576`-byte `\x01` 6× JSON-escaped stdin (`6,291,456`B JSON frame, `rc=0`, `calls=1`, byte-exact), `--help --bogus` (`rc=2`), `ai bogus --help` (`rc=0`). |

### Separate Scope Accounting
- **Lean proof (`odin/aicli/proofs/Aicli.lean`, Lean 4.36.0)**: `1135` declarations, `465` theorems, standard axioms only (`propext`/`Classical.choice`/`Quot.sound`). Covers pure models of `exitCode`, `classify`, `settle`, `remaining`, `parseDeadline`, `route`, 16-row `gate`, `decideRun`/`decideTop`, and machine `step` / `Inv` (22 clauses, `at_most_one_dispatch`, `launch_requires_valid_run`, `result_only_when_verified`, `late_cancel`, `cancel_preserved`). Does not prove Odin compilation, memory safety, Darwin libc calls, signal delivery, `cliargs.parse`, `odin/adapter`, Miko, or real Claude CLI compatibility.
- **Quint model (`odin/aicli/aicli.qnt`, Quint 0.35.0, `typescript` backend)**: `29/29` named `*_run` scenarios pass; `100`×`60`-step simulation + `1,000`×`60`-step `quint run` (`seed=12345`) satisfy `safe` (S1–S12, S6b). All `29 + 100 = 129` traces replayed through production `aicli.decide` and `aicli.machine_*` (`leaks=0 bad_frees=0`). Row 16 literal `> 1 MiB` is intentionally outside small-int Quint scope and covered in `aicli_test.odin`.
- **Odin package tests (`odin/aicli/aicli_test.odin`)**: `32/32` passing in `-debug` and `-o:speed` with `-vet` and `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (zero leaks/bad frees).
- **Offline executable tests (`odin/aicli/tests/check.py` + `tests/provider.py`)**: `533/533` checks passing in both `-debug` and `-o:speed` against real `noko` + `odin/adapter` + `vendor/miko/claude` + offline fixture (`provider.py`), with zero network access and canary env isolation. Compatibility of Miko's fixed `claude` argv with a live Claude Code release remains explicitly unverified (inherited gap stated in `design.md` §1.1 and `implementation.md`).

---

## Prioritized Actionable Findings

### Blocking

#### F1. Dead negative-number validation for `promptLen` and `deadlineMs` in `replay/main.odin`
- **Location**: `odin/aicli/replay/main.odin:282-287` (`decode_expected`).
- **Defect**:
  ```odin
  if e.launches < 0 || e.stdin_reads < 0 || e.limit_ms < 0 || e.faults < 0 || e.prompt_len < 0 || e.deadline_ms < 0 {
      return e, fault("negative expected number")
  }
  e.req_ok = get_bool(row, "reqOk") or_return
  e.prompt_len = get_int(row, "promptLen") or_return
  e.deadline_ms = get_int(row, "deadlineMs") or_return
  ```
  `e.prompt_len` and `e.deadline_ms` are still zero-initialized at line 282 because they are not decoded until lines 286–287.
- **Observed evidence** (`.raven/noko-aicli/review-probe.log`):
  - `neg-launches.itf.json` -> `rc=1`, `kind DECODE`, `detail: state: Type_Mismatch: negative expected number`
  - `neg-promptLen.itf.json` -> `rc=1`, `kind STATE_MISMATCH`, `field prompt_len: expected -1 actual 0`
  - `neg-deadlineMs.itf.json` -> `rc=1`, `kind STATE_MISMATCH`, `field deadlineMs: expected -1 actual 0`
- **Impact**: Contradicts `tests.md:38-39` ("`decode_expected` ... rejects negative numbers"). While `compare` still rejects negative values with exit `1` and no string leak, malformed negative numeric expectations slip past `decode_expected`.
- **Actionable fix**: Move the negative-value check (lines 282–284) *after* decoding `e.req_ok`, `e.prompt_len`, and `e.deadline_ms` (after line 287). Also consider checking `e.exit_code < -1 || e.exit_code > 255` in `decode_expected`.

#### F2. Exported mutable option tables and unencapsulated internal helpers in importable `package aicli`
- **Location**: `odin/aicli/decide.odin:13-46, 56-85`, `odin/aicli/render.odin:47-67`.
- **Defect**: `RUN_OPTIONS := [RUN_ITEMS]cliargs.Option_Spec{...}` and `TOP_OPTIONS := [1]cliargs.Option_Spec{...}` are exported mutable package variables (`:=`) without `@(private)` or `@(rodata)`. Any importing package can mutate `aicli.RUN_OPTIONS` at runtime (for example renaming or altering `authorize-launch`, `claude`, or `arity`), undermining the package's authority boundary. In addition, internal helpers (`OPT_*`, `run_spec`, `top_spec`, `usage_decision`, `decide_top`, `find_item`, `absolute`, `decide_run`, `diag_option_name`) are exported despite not being part of the public API in `design.md` §4 and contrary to `odin-package-design` ("Keep representation helpers private with `@(private)` or `@(private = "file")`").
- **Actionable fix**: Mark `RUN_OPTIONS` and `TOP_OPTIONS` as `@(private, rodata)` (or `@(private)` if `rodata` triggers `-vet` issues on slice indexing), and mark `OPT_*`, `run_spec`, `top_spec`, `usage_decision`, `decide_top`, `find_item`, `absolute`, `decide_run`, and `diag_option_name` as `@(private)`. Keep `aicli_test.odin` in `package aicli` so its checks on `RUN_OPTIONS` continue to compile unchanged.

#### F3. Missing design-required package tests (stdin buffer OOM and forbidden direct-import scan)
- **Location**: `odin/aicli/aicli_test.odin`, `odin/aicli/run.odin:84-87, 146-148`.
- **Defect**:
  1. `design.md` §14 explicitly requires testing **"allocation failure of the stdin buffer"**. The OOM path in `read_prompt` (`make([]u8, MAX_PROMPT_BYTES + 1, a)` returning an error) and `execute` (`if got.alloc_failed { _ = machine_fail(&m) }`) has zero test coverage in `aicli_test.odin`.
  2. `design.md` §2 calls for a package test scanning `odin/aicli` sources for forbidden direct imports (`vendor/miko/claude`, `vendor/miko/process`, `core:os`, etc.), because `deps.py` only inspects the transitive closure (which includes Miko through `odin/adapter`). No such test exists in `aicli_test.odin`.
- **Actionable fix**:
  1. Add a unit test in `aicli_test.odin` passing a failing `mem.Allocator` (e.g., returning `.Out_Of_Memory` on `.Alloc`) to `execute` on a `--prompt-stdin` command, asserting exit code `1`, `p.runs == 0`, `p.reads == 0`, `p.disarms >= 1`, empty stdout, `"internal error"` on stderr, and zero leaks/bad frees.
  2. Add a package test (or `#+test` helper) checking all non-test `odin/aicli/*.odin` production files for forbidden direct imports (`vendor/miko/claude`, `vendor/miko/process`, `vendor/miko/wire`, `core:os`, `core:net`), or confirm the direct-import boundary with a dedicated test matching `design.md` §2.

#### F4. Signal-vs-EOF race in `tests/check.py` stdin-wait signal test
- **Location**: `odin/aicli/tests/check.py:389-403`.
- **Defect**:
  ```python
  proc.send_signal(sig)
  try:
      out, err = proc.communicate(timeout=10)
  ```
  `proc.communicate()` immediately closes `proc.stdin` when `stdin=subprocess.PIPE`. If the OS delivers the pipe EOF before `noko` handles `sig` under host load, `read_prompt` sees `Eof` (0-byte empty prompt) and advances to `machine_dispatch` / `adapter.run_claude_step`, which can return exit `2` (`Invalid_Prompt`) instead of `130` (`Cancelled`). Lines 409–418 (`stdin deadline`) explicitly avoid `communicate()` for this exact reason.
- **Actionable fix**: Match lines 411–418: wait with `proc.wait(timeout=10)` while keeping `proc.stdin` open, then read `proc.stdout`/`proc.stderr` and close `proc.stdin` in a `finally` block.
- **Recommended hardening in the same edit (`tests/check.py`)**:
  - In `syntax` (lines 195–199), include at least one syntax-error case carrying full valid run flags + `--prompt-stdin` using `held_open(...)` so both no-stdin-wait and no-launch are exercised on syntax errors.
  - In `provider_gone` (line 125), check the child's process group (`os.kill(-pid, 0)`) as well as leader `pid`, matching the assertion text `"process group is gone"`.
  - Add offline cases for NUL byte in stdin prompt (`rc=2`, `calls=0`) and closed stdout on `--help`/`--version` (`rc=1`).

---

### Non-Blocking / Minor Observations

#### F5. `detail` stderr line omitted when `m.launches > 0 && m.reason == .None` on `Unverified`
- **Location**: `odin/aicli/run.odin:215`.
- **Observation**: `if m.launches > 0 && m.reason != .None` suppresses `render_detail` whenever `m.reason == .None`. For `Output_Failed` and late-cancel `Cancelled` (where the turn itself had no adapter failure), omitting `detail` is clean; however, if a driver/adapter ever produced `Unverified` with `reason == .None` and `unknown_outcome == true` or `cleanup_failed == true`, the `detail` line would not be printed (`design.md` §7.2 & §10). With the current `odin/adapter`, `cleanup_failed` and unverified stops always set a nonzero `reason` (`Cleanup_Failed` / `Unverified`), so this does not trigger in practice today, but `m.launches > 0 && (m.reason != .None || m.stop == .Unverified)` would align strictly with §7.2.

#### F6. Stale pre-execution status in `implementation.md` / `tests.md` and minor `argv_stop` naming mismatch
- **Locations**: `odin/aicli/implementation.md:7-22, 105-122`, `odin/aicli/tests.md:43-50`, `odin/aicli/types.odin:185` vs `odin/aicli/proofs/Aicli.lean:89`.
- **Observation**:
  - `implementation.md` and `tests.md` still state "nothing was compiled or run" / "Not yet run" from the shell-restricted implementation pass; updating them after repairing F1–F4 with the measured gate exit status, log paths, and separate Lean/Quint/Odin/`check.py` counts will keep handoff docs accurate.
  - `types.odin:185` defines `argv_stop(s)` as the 15 argv usage stops rendered with `noko: usage:` (`usage_stop(s) && s != .Internal`), whereas `proofs/Aicli.lean:89` defines `argvStop` to also include `stdinTerminal` and `stdinFailed` (S10). Both implementations match `design.md` §7.2 and §11; only the shared identifier differs slightly.

---

## Area-by-Area Audit Summary

| Area | Status | Observed Basis |
|---|---|---|
| Production & tests | Needs F1–F4 fixes | 32/32 Odin tests (`-debug`, `-o:speed`) and 533/533 `check.py` checks pass; missing stdin OOM test, direct-import scan test, and `check.py:396` race. |
| Real process & I/O paths | Pass | `host_darwin.odin` Darwin `sigaction`/`pollfd`/errno/clock ABI matches macOS system headers; `host_read_stdin` bounded `poll`+`read` handles `EINTR`/`EAGAIN`/EOF/closed fd; `host_write` handles short writes, `EINTR`, `EAGAIN`, and `EPIPE` (`SIGPIPE` ignored in parent, reset by Miko `POSIX_SPAWN_SETSIGDEF` in child). |
| Authority & env isolation | Pass (F2 encapsulation fix) | `Consent.Granted` written only in `decide_run` from parsed `OPT_AUTHORIZE`; `adapter.authorize` + `Host.run` called only in `machine_dispatch` `go` branch; `Step` fixed to `.Claude_Code`, `.Deny_All`, `.NoTools`, `requested = {}`; child env strictly `HOME` + `PATH=/usr/bin:/bin`; canary secrets and `NOKO_AUTHORIZE_LAUNCH` verified absent from child. Fix F2 to prevent importing packages from mutating `RUN_OPTIONS`. |
| CLI parser (`cliargs`) | Pass | Reuses `odin/cliargs` exclusively; remote flags rejected (`Remote_Unsupported`); duplicates, unknown options, flag-like values, unexpected values/positionals rejected; opaque `--` never scanned; `Help` wins over validation but not syntax errors; 1-based argument positions verified. |
| Cancellation & cleanup | Pass | `SIGINT`/`SIGTERM`/`SIGHUP` handler is `proc "c"` doing one atomic store, no `SA_RESTART`; R1 `host.disarm` precedes single `late` read so signals before `disarm` withhold completion (exit `130`, empty stdout) and signals after `disarm` hit `SIG_DFL` after child reap; `Timed_Out` stays exit `124` even on late signal; Miko process-group `SIGTERM`->`SIGKILL`->reap verified on `stall` and `ignore_term`. |
| Terminal evidence | Pass | `classify` requires `reason == .None`, `evidence == ALL_EVIDENCE`, `stop == .Completed`, `turn_completed`, `!cleanup_failed`, `!unknown_outcome`, `text_bytes > 0`, and recomputes category from `adapter.reason_category`; stdout written only in `Report` after final decision. |
| Diagnostics | Pass | All stderr lines rendered via `fmt.bprintf` into a 512B stack buffer using static literals, enum names, and numbers only; zero argv/prompt/path/model/`HOME`/provider text leaked across unit and `check.py` suites. |
| Proof & Quint correspondence | Pass | `Aicli.lean` digest `6e2176d8...` verified (`1135` decls, `465` theorems, standard axioms only); 29 `Stop` values, 38 `Reason`->`Category` mappings, 16 gate rows, `classify`, `settle`, `parse_deadline`, `remaining_ms`, and all machine transitions match across Lean, Quint, and Odin. |
| Replay forgery | Needs F1 fix | `replay/main.odin` runs real `aicli.decide` and `aicli.machine_*` on decoded inputs without copying expected fields into actual state; `mutated-launches.itf.json` fails with `STATE_MISMATCH` + `field launches: expected` (`exit 1`); `marker.itf.json` and 9 `invalid-*` traces fail with `DECODE` and zero `SYNTHETIC-CLI-MARKER` leakage. Fix F1 so negative `promptLen`/`deadlineMs` also fail at `DECODE`. |
| Package boundaries & memory | Needs F2 & F3 | `deps.py` passes cleanly; `odin/aicli` directly imports only `../adapter`, `../cliargs`, `../../vendor/miko/agent`, `core:mem`, `core:fmt`, `core:c`, `base:intrinsics`; `cmd/main.odin` imports only `core:os` and `aicli`. Zero leaks / zero bad frees across all 129 replayed traces and all 32 package tests in `-debug` and `-o:speed`; stdin buffer (`1,048,577`B) wiped via `mem.zero_explicit` and freed; `adapter.free_step_outcome` paired on every path. |
