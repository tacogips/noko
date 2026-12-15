# Noko adapter: implementation round 3 (finding F6)

Role: implementation and tests only. I did not edit `design.md`,
`design-review.md` or `proofs/Adapter.lean`, wrote no Lean, and changed nothing
outside `odin/adapter/`. No dependency, vendor, CLI, `mise.toml`, harness or git
change. No delegation.

## Verification status (read this first)

**I ran nothing.** The shell refused `mise exec -- odin check ...` ("This command
requires approval"), and I did not look for a wider permission. Every edit was made
with Edit/Write and checked by reading only. There is no log or exit status for
this round, and no test result is claimed. The coordinator must run, in the
foreground, with logs under `.raven/noko-adapter/`:

1. `mise run test:adapter`
2. `mise run test:adapter-consumer`

Proof scope (Lean gate inside `test:adapter`), model coverage (Quint) and native
test results (`-debug` and `-o:speed`) must be reported separately.

## The decision followed

`design-review.md` (round 3, APPROVED) rule D4a: after D1 to D3, when the first
wrapped open or prompt error is `.Cancelled` and `agent.Outcome.err.kind ==
.OutOfMemory`, the reason is `Out_Of_Memory` (category `Internal`). Any other
wrapped error keeps its D4 mapping. Diagnostic kind rule 1: in that cell
`miko_kind` and `code` come from Miko's outcome error. I read Miko's cause
(`core_emit` to `turn_fail_oom`, `turn_drive` testing `t.oom` before `perr`) only to
confirm the design's fact 13. I found no mismatch with `proofs/Adapter.lean`.

## Changes

| File | Change |
|---|---|
| `machine.odin` `classify` | New row D4a before D4: `inner_err == .Cancelled && core_err == .OutOfMemory` returns `Out_Of_Memory`. D1 to D3 untouched, so admission refusal, violation and every recorded cause still win. |
| `run.odin` `build_outcome` | `miko_kind`/`code` rule 1: first wrapped error `.Cancelled` over `out.err.kind == .OutOfMemory` reports Miko's outcome error. Otherwise the old order (first wrapped error, outcome error, close error). Flags need no change (`retry_safe` false, `turn_completed` false, no output, per design). |
| `adapter.qnt` `classifyS` | Same D4a row. The step generator already draws `Cancelled` and `OutOfMemory` for the wrapped and core kinds, so `safe` and the simulation exercise the cell. |
| `adapter.qnt` named runs | Four new runs, 25 in total (the 21 earlier runs and `tests/deadline-before-return.itf.json` are untouched): `core_oom_run`, `genuine_driver_cancel_run`, `core_oom_unrelated_fault_run`, `core_oom_cause_first_run` (below). |
| `machine_test.odin` | The independent oracle `facts_hold` has a D4a row, so the exhaustive `Facts` test (T4, T5, T5a) covers every cell. New `test_classify_core_out_of_memory_rule` states the cell, genuine cancellation, unrelated faults, D5 and the D1 to D3 precedence as properties over every wrapped and core kind. |
| `run_test.odin` | `test_allocation_failure_at_every_point` now fails on `Driver_Cancelled`, checks category and `miko_kind` for every `Out_Of_Memory`, and requires `Out_Of_Memory` for `fail_from` 0, 1, 2. |
| `oom_test.odin` (new) | Native tests on the pinned Miko core (below). |

Replay: no change. `replay/main.odin` applies the production `machine_finish`, so
the production `classify` produces `reason`. It compares `reason`, `innerErr`,
`coreErr`, evidence and every other observable on every row from the initialized
state. The new runs are collected by `quint test --match '_run$'` and replayed by
`scripts/check-noko.sh`, which does not hard-code a run count. `miko_kind` is a
shell value, not a machine observable, so it is tested natively, not by replay.

### Quint runs

* `core_oom_run`: wrapped prompt `Cancelled` over core `OutOfMemory` gives
  `Out_Of_Memory` with one close, no cause, `turnCompleted` false, no `Core_Ok`; the
  same for an open failure reported as `Cancelled`; a driver that returned success
  over core `OutOfMemory` (D5) is `Out_Of_Memory`.
* `genuine_driver_cancel_run`: wrapped `Cancelled` over core `Cancelled`, `None` and
  `Internal` stays `Driver_Cancelled`.
* `core_oom_unrelated_fault_run`: wrapped `Process`, `Transport`, `Protocol` over
  core `OutOfMemory` keep `Process_Failed`, `Transport_Failed`, `Protocol_Failed`.
* `core_oom_cause_first_run`: host cancel gives `Cancelled`, a deadline gives
  `Timed_Out`, a leak gives `Contract_Violation`, an admission refusal gives
  `Unsupported_Route`, each over wrapped `Cancelled` and core `OutOfMemory`.

### Native tests in `oom_test.odin` (real pinned Miko core, Probe driver)

* `test_core_out_of_memory_is_not_a_driver_cancellation`: `fail_from` 0, 1, 2. Checks
  reason `Out_Of_Memory`, category `Internal`, `miko_kind` `OutOfMemory`, one open,
  prompt and close, no host event, one refused event, no retry, empty text, zero
  usage, `turn_completed` and `retry_safe` false, no `Core_Ok`/`Prompt_Ok`, clean
  close, authorization `Spent`.
* `test_genuine_driver_cancellation_stays_driver_cancelled` and
  `test_genuine_cancellation_with_the_scripted_driver`: `Driver_Cancelled`,
  `Provider_Error`, `miko_kind` `Cancelled`, one close, no output.
* `test_unrelated_driver_fault_keeps_its_reason_over_core_oom`: `Process` and
  `Transport` (retryable) at `fail_from` 0 to 2 keep their reason and `miko_kind`;
  `retry_safe` false.
* `test_recorded_causes_outrank_the_oom_rule`: sink closed, host cancel, deadline
  and event limit with a working allocator.
* `test_oom_sweep_never_reports_driver_cancelled`: `fail_from` 0 to 79 in three
  modes (plain, refusing sink, host cancel). Never `Driver_Cancelled`; any
  `Out_Of_Memory` has category `Internal` and `miko_kind` `OutOfMemory`; no text or
  retry advice on failure; closes equal opens; authorization `Spent`.

Output safety, close obligation, first cause, callback reentry protection and the
bounded allocation paths are not touched.

## Risks to check first (nothing ran)

1. `oom_test.odin`: a local `Mode :: enum` and `for mode in Mode` inside a test;
   `-vet` unused findings. The `%v` format of enums.
2. Assertions that depend on Miko's exact counts at `fail_from` 0 to 2:
   `p.emitted == 0`, `p.refused == 1`, `c.events == 0`, `.No_Cause in evidence`. They
   follow from design fact 13 and `.raven/f6-observed.log`, but I did not see them
   pass. If one fails, the failure shows which Miko fact differs.
3. The unrelated-fault test needs the driver to return its own error after the
   refused event (`ignore_refusal`). If Miko reports a different core error for that
   path, the expected `Process_Failed`/`Transport_Failed` is the part to re-read.
4. Quint: `quint test` should now report 25 `_run` tests. New runs use the `action
   oomFinish(...)` helper in `.then(...)` chains, as `toPrompted` does.

## For Opus

No proof mismatch found: D4a, `revision_cell_values` and `oom_rule_outcome` match
what I implemented. `miko_kind` selection (diagnostic rule 1) lives in the shell,
as the design says, and is covered by tests, not replay.
