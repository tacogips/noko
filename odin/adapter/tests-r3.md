# Adapter tests, round 3 (finding F6)

## Status: NOT EXECUTED

No test result exists for this round. Every shell command that would build or run
anything was refused in this session:

- `mise run test:adapter` -> "This command requires approval"
- the same command with a redirect to `.raven/noko-adapter/` -> "This command can't be checked before it runs"

I did not look for a wider permission or a way around the refusal. Nothing below
is a passing result. The coordinator must run, in the foreground, with logs under
`.raven/noko-adapter/`:

1. `mise run test:adapter`
2. `mise run test:adapter-consumer`

The most useful first check is the 80 `fail_from` points in
`test_oom_sweep_never_reports_driver_cancelled`. If either run fails, the
assertion list below says which assumption broke.

## What was reviewed statically (not run)

I read `oom_test.odin`, the D4a code in `machine.odin` (`classify`, line ~549) and
`run.odin` (`build_outcome`, line ~354), the D4a Quint rows and runs in
`adapter.qnt`, and the helpers in `helpers_test.odin`. I also read
`.raven/f6-observed.log`.

- Every helper and field that `oom_test.odin` uses exists with a matching type:
  `Probe` (`opens`, `prompts`, `closes`, `emitted`, `refused`, `ignore_refusal`,
  `ignore_cancel`, `cancel_after`, `tick_per_event`), `Collector` (`events`,
  `refuse_at`), `Fail_Alloc`, `fail_allocator`, `valid_req`, `run_probe`,
  `ok_result`, `probe_driver`, `probe_now`, `probe_cancelled`, `collector_sink`
  and `hello_events` (`run_test.odin:12`).
- The `Probe` fake behaves as the tests assume. On a refused event with
  `ignore_refusal` off, it counts `refused` and returns `Cancelled` at once. That
  gives `emitted == 0` and `refused == 1` if the core refuses the first event.
- `test_allocation_failure_at_every_point` (`run_test.odin`) now rejects
  `Driver_Cancelled` for every `fail_from`. For `fail_from <= 2` it requires
  `Out_Of_Memory`.
- The coordinator's log for `fail_from` 0, 1 and 2 shows the prompt ran (so the
  session opened) and the outcome was `Driver_Cancelled`. That matches the
  scenario that `test_core_out_of_memory_is_not_a_driver_cancellation` asserts.

I made no code edits this round. There was nothing to repair without a build
failure to point at, and I did not touch `design.md`, `design-review.md`, proofs,
`Adapter.lean` or any file outside `odin/adapter/`.

## Test inventory (round 3 additions)

`oom_test.odin`. The tests use the real pinned Miko core (`run_step` ->
`agent.run_turn`) and the `Probe` fake driver. Nothing contacts a provider.

| Test | Covers |
|------|--------|
| `test_core_out_of_memory_is_not_a_driver_cancellation` | `fail_from` 0, 1, 2. Reason `Out_Of_Memory`, category `Internal`, kind `OutOfMemory`, never `Driver_Cancelled` or `Provider_Error`. Closed exactly once (`opens`, `closes`, `counts.closes`, `!cleanup_failed`). The auth is spent. One prompt (no hidden retry). No event delivered. Empty `result_text`, zero usage, `!retry_safe`, `!turn_completed`. Evidence is `Closed_Ok` and `No_Cause`, without `Core_Ok` or `Prompt_Ok`. |
| `test_genuine_driver_cancellation_stays_driver_cancelled` | A cause-less driver `Cancelled` on a working allocator stays `Driver_Cancelled` with category `Provider_Error`. Miko kind and code are kept. One prompt, closed once, no output. |
| `test_genuine_cancellation_with_the_scripted_driver` | The same rule through Miko's own `scripted_driver`, which checks the rule against a driver the adapter does not control. |
| `test_unrelated_driver_fault_keeps_its_reason_over_core_oom` | `Process` and `Transport` faults at `fail_from` 0..2, with the driver ignoring the refusal. They keep `Process_Failed` and `Transport_Failed` (D4 over D5), the Miko kind, no retry advice, no output, one close. |
| `test_recorded_causes_outrank_the_oom_rule` | Higher-priority stops still win: `Sink_Closed`, `Cancelled`, `Timed_Out`, `Output_Exceeded`. |
| `test_oom_sweep_never_reports_driver_cancelled` | `fail_from` 0..79 in three modes (plain, sink refuses, host cancel). Never `Driver_Cancelled`. Every `Out_Of_Memory` is `Internal` with kind `OutOfMemory`. Any failure has no output and no retry advice. `closes == opens` and the auth is spent. |

Other round-3 tests, added by the implementer:

- `machine_test.odin`: D4a row in the independent oracle (`oracle_reason`).
  `test_classify_core_out_of_memory_rule` covers every wrapped and core kind
  around the D4a cell.
- `run_test.odin`: `test_allocation_failure_at_every_point`, strengthened as above.
- `adapter.qnt`: `core_oom_run`, `genuine_driver_cancel_run`,
  `core_oom_unrelated_fault_run` and `core_oom_cause_first_run`. That should make
  25 `_run` tests, but nothing has counted them. The 21 earlier runs and
  `tests/deadline-before-return.itf.json` are untouched.

## Assertions that depend on Miko's exact behaviour

These are the likeliest failures on the first real run. They are derived from the
design and from `.raven/f6-observed.log`, not from an observed pass:

- `p.emitted == 0`, `p.refused == 1` and `c.events == 0` at `fail_from` 0..2
  assume the first buffered event is the one that fails. If Miko buffers one
  event before failing at `fail_from` 2, `emitted` and `c.events` will differ and
  the test needs relaxing. The adapter reason and kind would still be correct.
- `.No_Cause in out.evidence` assumes the core records no stop cause when
  `core_emit` fails to allocate.
- `Closed_Ok` and `!cleanup_failed` assume the close path does not allocate. If it
  does, `cleanup_failed` is the expected outcome at low `fail_from` values. That
  would be a test-expectation problem, not an adapter defect.
- The sweep's `Sink_Refuses` and `Host_Cancel` modes assume that with a failing
  allocator the outcome is either a recorded cause, `Out_Of_Memory`, or another
  non-`Driver_Cancelled` reason. The sweep makes no assertion about which one.

## Suggestions for Opus (proofs)

None required. The D4a row sits between D3 and D4 and only changes the case
`inner == Cancelled && core == OutOfMemory`. If `Adapter.lean` states the
priority table, it needs the same row. I did not check it and did not edit it.

## Limitations

- No compile, Quint, replay or test result exists for this round. The first real
  run may surface compile errors that static reading cannot rule out.
- The replay comparison of the new reason against the model runs inside
  `mise run test:adapter`. I have not seen it pass.
- `test:adapter-consumer` has not been run. It does not use `oom_test.odin`. It
  checks the public entry point through a separate host.

## Independent coordinator verification after the Sonnet test step

The execution limitations above describe the Sonnet step. In Riela
`noko-adapter-session-12`, both command steps audited 414 theorems in
961 declarations. The three approval file digests matched across steps.
With Miko at `421561a`, the coordinator reproduced the original failure
at allocation indices 0, 1 and 2 and reran the same test successfully
against the correction. The full `mise run test` command exited 0 with
77 adapter tests per build, 14 offline consumer cases per build,
25 named Quint traces, the reduced deadline trace, 100 generated replays
and 1,000 additional samples of up to 60 steps. The separate Neon review
is in `review-r3.md`. No live provider was invoked.
