# aicli implementation notes

Role: Sonnet implementation after the design gate. Scope: `odin/aicli/` only.
I did not edit `design.md`, `design-review.md` or `proofs/Aicli.lean`, did not
touch git, mise, scripts or dependencies, and did not delegate.

## Verification status

### Round 1 (historical)

Sonnet's shell refused every `odin`, `mise`, `quint`, `python` and `shasum`
command, so Sonnet compiled and ran nothing. The coordinator then ran the full
gate (`.raven/noko-aicli/gate.log`, `mise run test:aicli`, exit 0: 32 package
tests, 29 `*_run` traces, 533 `check.py` conditions) and Neon repeated it
independently (`.raven/noko-aicli/review-test-aicli.log`, exit 0) and probed
the binary (`.raven/noko-aicli/review-probe.log`). Neon's findings F1 to F6 are
in `review.md`. The `proof-gate` message reported `approved: true`; Sonnet did
not re-run the proof or recompute the digest `6e2176d8…`.

### Round 2 (this change set, F1 to F6)

Sonnet edited only files under `odin/aicli/`. **Sonnet ran nothing**: the shell
refused every command except plain reads, so Sonnet compiled, executed and
digested nothing. Evidence is the coordinator watcher's
`.raven/noko-aicli/co-check.log` (10:30:34, after the last source edit):
`odin check`, build and native tests passed (36 tests, 32 + 4 added), 29 `*_run`
replays with leaks=0 bad_frees=0, the mutation script rejected every case
including `invalid-promptLen`, `invalid-deadlineMs`, `invalid-exitCode` and
`mutated-launches`, and `check.py` reported 571 conditions, 0 failures (533
before), with no `*_FAILED` marker. This is the quick loop, not the full
`mise run test:aicli` gate; that gate remains with the coordinator.

Round 2 changes:

| Finding | Change |
| --- | --- |
| F1 | `replay/main.odin` `decode_expected`: the negative-number check now runs after `reqOk`, `promptLen` and `deadlineMs` are decoded, and `exitCode` outside `-1..255` is rejected with `DECODE`. The coordinator owns the matching negative cases in `scripts/check-replay-mutation.py`. |
| F2 | `decide.odin`: `RUN_OPTIONS` and `TOP_OPTIONS` are `@(private, rodata)`; `OPT_*`, `run_spec`, `top_spec`, `usage_decision`, `decide_top`, `find_item`, `absolute`, `decide_run` are `@(private)`; `render.odin` `diag_option_name` is `@(private)`. Replay and `cmd` use none of them. |
| F3 | `aicli_test.odin`: `test_execute_stdin_buffer_allocation_failure` (failing allocator, exit 1, no run, no read, disarmed, empty stdout), `test_production_sources_have_no_forbidden_direct_imports` (`#load` of the six production sources, no `vendor/miko/{claude,process,wire}`, `core:os`, `core:net`, `core:sys/*`, `core:c/libc`), `test_option_tables_are_private_and_read_only`. |
| F4 | `tests/check.py`: the stdin-wait signal test checks the child is still running, signals it, then uses `proc.wait()` with stdin open (no `communicate()`). Added: syntax errors combined with full run flags and an open `--prompt-stdin` stdin, NUL byte on stdin, closed stdout on `--help` and `--version`, and `provider_gone` also checks the process group `-pid`. |
| F5 | `run.odin`: the detail line is written when `launches > 0 && (reason != None || stop == Unverified)` (design 7.2: after dispatch). `test_execute_unverified_without_reason_prints_detail` covers `unknown_outcome` and `cleanup_failed` with reason `None`. |
| F6 | This file and `tests.md` now carry measured Round 1 facts and the Round 2 status above. The `argv_stop` (Odin) versus `argvStop` (Lean) naming difference is left as is: both match design 7.2 and 11, and `proofs/Aicli.lean` may not be edited. |

The first-run risks (`@(rodata)` with `RUN_OPTIONS[:]` under `-vet`, the `#load`
paths, the allocator mode cases, and the `SHAPE` regex with the new detail line)
did not materialise in the coordinator's log.

Process note from the review, repeated for the owner: the design step ran as
Fable 5.2 while a memory note says Fable is not to be used. I implemented the
approved design as given.

## Files

| File | Content |
| --- | --- |
| `types.odin` | `Stop`, `Decision`, `Request`, `Machine`, `Outcome_View`, constants, `exit_code`, `usage_stop`, `argv_stop`, `stop_message` |
| `decide.odin` | option tables, `decide` (routing, sixteen rows), `parse_deadline`, `remaining_ms`; the only writer of `Consent.Granted` |
| `machine.odin` | `machine_*` transitions, `classify`, `view_of` (design section 9, Lean `step`) |
| `render.odin` | `HELP_TEXT`, version, usage/error/detail lines into a caller buffer (`fmt.bprintf` only) |
| `run.odin` | `Host`, `execute` (the only effect sequence), stdin stage |
| `host_darwin.odin` | real `Host`, `process_main`, signals and I/O |
| `cmd/main.odin` | `os.exit(aicli.process_main(os.args))` |
| `aicli.qnt` | model, invariant `safe` (S1 to S12), 29 `*_run` cases including `success_run` |
| `replay/main.odin` | ITF replay on production procedures |
| `aicli_test.odin` | package tests with a scripted `Host` |
| `tests/check.py`, `tests/provider.py` | offline executable tests against the real binary |

## Differences from the design (all recorded, none hidden)

1. **libc instead of `core:sys/posix`.** The pinned Odin core is outside the
   directories I may read, so I could not confirm `sigaction`, `poll`,
   `isatty`, `read`, `write` there. `host_darwin.odin` declares the six libc
   functions itself, the same way `vendor/miko/process/sys_darwin.odin` does
   (`foreign import libc "system:c"`), with the Darwin `struct sigaction`
   layout (handler, `u32` mask, `c.int` flags; flags 0 so no `SA_RESTART`) and
   `clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)` for the clock. `core:time` and
   `core:sync` are not imported. This is a layout assumption to verify on first
   build, not a verified fact.
2. **Item buffer.** `decide` takes any buffer of at least 7 items and uses it for
   both parses; the design said `buf[:3]` for the top level. Behaviour is the
   same because the top spec allows at most 3 items.
3. **`Detail`** (kind, code, unknown_outcome, retry_safe) is a small struct in
   `render.odin`, filled by `execute` from the outcome, so the detail line needs
   no text from the adapter.
4. **Row 16 (`Prompt_Too_Large` for a literal) is not in the Quint model**, since
   the model's integers are small and the check needs 1 MiB. The package test
   `test_decide_prompt_cap` covers it. The stdin form is in the model
   (`stdin_too_large_run`).
5. No minimized `tests/*.itf.json` regression traces were produced, because no
   trace could be generated or shrunk without a shell.

## Design obligations and where they live

- Single dispatch: `machine_dispatch` increments `launches` and returns `go`;
  `execute` calls `adapter.authorize` and `Host.run` only in that branch.
- Consent: `decide_run` sets `Granted` only from the parsed item of option 0.
  The prompt (after `--`) and stdin never reach `cliargs.parse`.
- R1 late cancel: `execute` calls `host.disarm`, then `cancel_requested` once,
  then `machine_outcome(.., late)`. Test `test_execute_late_cancel_withholds_answer`
  checks the call order `run, disarm, cancel-read` through a log.
- R2 counters are incremented. R3: `machine_decide` keeps a usage stop only if
  `usage_stop(d.stop)`, else `Internal`; `test_machine_forged_decisions`.
- R4 `exit_code(.None) == 1`; `machine_exit` returns `done = false` before `Done`.
- Terminal evidence: `classify` needs reason `None`, all evidence, stop
  `Completed`, turn completed, no cleanup failure, not unknown, text > 0, and
  recomputes the category from the reason.
- Output: nothing is written before the decision is final; the answer is the
  bytes plus one LF; stderr is built only from static text, enum names and
  numbers (`render.odin`).
- Allocation: one buffer of `1048577` bytes in stdin mode, zeroed and freed in
  `execute`; diagnostics use a 512-byte stack buffer.

## Workload comparison with Rust 3c7ee38

Unchanged from design section 1.1. The nearest Rust workload is
`noko-ai-agents client --prompt TEXT` with `claude-code`. Kept: one Claude Code
turn, SIGINT/SIGTERM/SIGHUP cancellation. Changed: constructed two-entry
environment instead of the whole ambient one, required absolute `--claude`,
`--workdir`, `--home`, required `--authorize-launch`, bounded stdin, answer only
after verification, fixed exit table, one total deadline. Dropped: `server`,
`readiness`, `models`, `subscription-usage`, `transcribe`, `decide`; every
vendor except Claude Code; external ACP agents; permission modes; blocks,
images, session ids, MCP, web search, system prompt, effort; streaming output;
retries; API-key variables; a configurable `PATH` (fixed `/usr/bin:/bin`, so a
`claude` that needs an interpreter elsewhere fails with a process failure).
Miko's fixed argument vector is checked only against the offline fixture;
compatibility with a real Claude Code release is unverified.

## What the first real run should look at

- Compile errors anywhere; I could not check Odin semantics such as
  `-vet-shadowing`, `transmute(uintptr)on_signal`, or `fmt.bprintf` with enum
  `%v` against the real compiler.
- `quint test` parsing of `aicli.qnt` (record spreads of function results in
  `stdinOp`, `or (and {...})`), and that each named run's closing `check` holds.
- `check.py` expectations that depend on adapter wording: it asserts exit codes
  and a few fixed phrases (`deadline expired`, `prompt is invalid`,
  `model is invalid`, `truncated`, `permission`). If the adapter's reasons for
  the `nostop`, `exit7` and `blank` scenarios differ, only the exit code 1 is
  asserted for them. `tricky` assumes the driver returns the result text
  unchanged. The `denytool` case assumes exit 3.
- The `check.py` provider runs under the interpreter in its shebang
  (`sys.executable`); if that interpreter needs environment variables the child
  does not have, launches will fail and the success cases will show it.
- Timing in `check.py` (0.4 s before a signal during the stdin wait, 20 s
  bounds) may need adjusting on a loaded machine.
