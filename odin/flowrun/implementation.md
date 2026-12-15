# Implementation notes: `noko workflow run`

Implements `design.md` (approved SHA-256 `418962ce…`) against `proofs/Flowrun.lean`
(approved SHA-256 `71c6ac4c…`). Neither file, nor `design-review.md`, is edited here.
Capability map and the reasons for each simplification relative to the Rust runner
are in `design.md` ("Capability map and decisions").

## Layout

| File | Role |
| --- | --- |
| `types.odin` | Codes, limits, terminal causes |
| `decide.odin` | Pure argv decision: options precede exactly one `FILE` |
| `plan.odin` | Whole-input scan and closed-dialect decode into one immutable `Plan` |
| `machine.odin` | Single-writer scheduler (`sched_*`), `remaining_ms` (mirrors `remainingU64`) |
| `run.odin` | Reusable runner: ticketed dispatch, settlement, reap, drain |
| `io_loops.odin` | Injectable read and write loops (short I/O, EINTR, EAGAIN) |
| `host_darwin.odin` | Darwin host: file snapshot, signals, workers, the one adapter call, `map_outcome` |
| `cli.odin` | `execute` with an injected `Cli_Host` |
| `flowrun.qnt`, `replay/` | Quint model and external ITF replay over the production scheduler |
| `check.py`, `tests/` | Focused gate, production CLI suite, offline scripted Claude fixture |

`odin/cmd/noko/main.odin` only gained the exact `workflow run` dispatch.

## Review repairs (round 2 of `review-loop.md`)

1. **Option order.** `decide` rejects every argument once the file operand is seen.
2. **Role validation.** `build()` checks that every `.Local`/`.Branch` target is
   `.Ordinary` for all source roles, so a join can no longer enter another wave's
   worker or join.
3. **Typed grant.** `run()` validates executable, working directory, home and model
   before allocating the runner, issuing a ticket or sampling the clock (`.Usage`).
   `remaining_ms` returns no time unless `1 <= budget <= MAX_DEADLINE_MS`.
4. **Evidence.** `check.py` keeps one log per note and per replay, runs the exact clean
   case before every negative control and records clean and mutant logs;
   `--write-tests-md` writes `tests.md` only after a complete green run.
5. **Coverage added.** Native: 4096/4097-byte plan texts and agent results; empty, NUL and
   non-UTF-8 results; short reads and writes with EINTR/EAGAIN/EPIPE; `cleanup_failed` via
   `map_outcome`; post-compile input poisoning; completion poisoning after settlement;
   `AGENT_WAVE` with `fail_start_at = 2`; cancellation winning over a finished success
   (asserted at exactly the fifth sample, reap's boundary); every `Grant` field; stable
   descriptors and thread teardown on the real host (no launch possible without a grant);
   a genuinely escaped duplicate key. CLI: options after `FILE`, join-role plans, text limits,
   grant-path denials, dynamic results (empty, NUL, raw non-UTF-8, 4097 bytes), held pipes
   with `os.kill(-pid, 0)` group liveness, `lsof` descriptor stability, a 196 634-byte result
   behind a late reader, and exact golden bytes for `workflow serve --help`.
6. **Hygiene.** `Raw_Step` and `Raw_Trans` are package-private.

## Status

No command could be executed in the session that wrote these changes (the shell required
approval that was not available), so **nothing below has been compiled or run**:

* `odin check`, native tests (debug and optimized), the production build,
  `tests/check.py`, `check.py` and `tests.md` are all still to be produced by the
  coordinator or the next attempt with `python3 -B odin/flowrun/check.py --write-tests-md`.
* Known unverified assumptions: whether the adapter accepts a result of exactly 4096
  bytes (`tests/check.py` "maximum 4096-byte agent result"), `lsof` output used for the
  descriptor count, and that `noko --version`, `ai --help` and `pdf --help` exit 0 with no
  stderr (`check.py` preserve stage).
* A cleanup failure cannot be provoked by a scripted fixture; it is covered natively by
  `test_outcome_mapping_requires_full_evidence_and_clean_teardown`.

No contract mismatch with `Flowrun.lean` was found: the added `remaining_ms` guard makes the
native procedure match `remainingU64` exactly.
