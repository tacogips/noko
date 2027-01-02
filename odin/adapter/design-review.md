APPROVED

# Design review, round 3: odin/adapter/design.md (finding F6)

Reviewer role: design review, `design-review.md` and `proofs/Adapter.lean`. I wrote
no production code, Quint or tests. I made every design correction directly in
`design.md`, and they are listed below. This is a fresh review of the revised
design. The round-2 approval (proof digest `913f793e…`) covered a different
decision list and is withdrawn.

## Verification evidence

| Item | Value |
|---|---|
| Command | `mise exec -- .raven/raven lean prove odin/adapter/proofs/Adapter.lean` (from the Noko root, foreground) |
| Executed by | The Riela coordinator, independently. My shell refused this exact command (`This command requires approval`). I did not seek wider permissions and did not delegate the proof. |
| Log | `.raven/noko-adapter/co-proof.log`, written by the coordinator, not by me |
| Digest in the log | `3bc89c52e71c209e540d5175ef1a2b3141e44dc2cf3a46025811005079204003  odin/adapter/proofs/Adapter.lean` |
| Digest of my final file | `sha256sum odin/adapter/proofs/Adapter.lean` (run by me) gives `3bc89c52e71c209e540d5175ef1a2b3141e44dc2cf3a46025811005079204003`. This is the same value, so the result applies to the exact final proof. I made no proof edit after this. |
| Result | `axiom audit ok: odin/adapter/proofs/Adapter.lean (961 declarations, 414 theorems, only propext/Classical.choice/Quot.sound)`, `exit 0` |
| Previous approved run | `913f793e…`, 893 declarations, 387 theorems. The new theorems are listed under "What the Lean contract proves". |
| Manual check | `grep -nwE "sorry\|admit\|axiom\|native_decide"` over the proof matches only the header comment and the shell operation constructor `admit`. There is no `sorry`, admit tactic, custom axiom or `native_decide`. |

`scripts/verify-design.sh adapter`: see the last section.

## F6: what actually happens (read from pin `421561a`)

I read `vendor/miko/agent/session.odin` (`core_emit`, `turn_accept*`,
`turn_fail_oom`, `turn_drive`, `turn_outcome`), `agent/machine.odin`
(`machine_prompt_done`), `agent/redact.odin` (`sanitize_error`),
`claude/frames.odin` (`latch`, `emit`), `claude/session.odin` (`decide`), and the
adapter's `run.odin` wrappers, `machine.odin` `classify` and `build_outcome`. I
also read `.raven/f6-observed.log`.

1. `core_emit` buffers each stream event (answer buffer, guard, queue) from `a`. A
   failed allocation calls `turn_fail_oom`, which sets `t.oom`, and `core_emit`
   returns false. No cancellation is latched and no host callback runs.
2. The adapter's driver-side wrapper (`wrap_inner_emit`) had already accepted the
   event (`machine_event`), so no cause is recorded. It passes Miko's false back to
   the driver.
3. The Claude driver's `emit` calls `latch(.Cancelled, "event sink stopped")` on a
   false sink. `latch` keeps the first failure and `emit` is a no-op once failed,
   so the prompt returns `.Cancelled`. The test `Probe` does the same. The wrapped
   prompt records `inner_err = .Cancelled`.
4. `turn_drive` tests `t.oom` before `perr` and sets `report.fatal` and
   `primary = .OutOfMemory`. `machine_prompt_done` tests `fatal` before
   `cancelled`, so the verdict is `.Failure`, and `agent.Outcome.err.kind` is
   `.OutOfMemory` with `attempts == 1`. Close still runs once.
5. The round-2 `classify` reached D4 (`inner_err != .None`) before D5 and returned
   `Driver_Cancelled`, `Provider_Error`, with `miko_kind = .Cancelled`, because
   `build_outcome` prefers the wrapped-call diagnostic. That is the reproduced
   `fail_from = 0, 1, 2` output. Output safety was intact (empty result, no
   success, one close). Only the attribution was wrong: a local fault was reported
   as a provider fault.

### Do other core emit failures need the same treatment?

No. I enumerated every way `core_emit` returns false:

* `t.cancelled` is set only by `turn_poll` (the adapter's `wrap_cancel` returns
  true only after it records a cause), by `host_emit` on a false host sink (the
  adapter's `wrap_host_emit` records `Sink_Closed` through `machine_delivered`),
  or by a refused retry wait (impossible with `retry = {1, 0, 0}`). All of these
  reach D3 first.
* `machine.phase != .Prompting`: the adapter forwards events only while its own
  machine is `Prompting`. An event outside it is refused there first and is a
  violation, so D2 decides.
* `turn_poll` true: a cause is recorded, so D3 decides.
* `turn_accept` false: either `t.oom` or a false `host_emit`, covered above.

So `t.oom` is the only cause-less refusal by the core. Other Miko out-of-memory
paths need no rule: before open (`secrets_collect`) there is no wrapped call, so
D5 decides. In `turn_complete` after a successful prompt the wrapped prompt
returned `.None`, so D5 decides. A driver that returns `.None` after a refused
event also reaches D5. The only masking cell is wrapped `.Cancelled` over core
`.OutOfMemory`.

## Decision: the narrow rule D4a

New row between D3 and D4: when the first wrapped open or prompt error is
`.Cancelled` and `agent.Outcome.err.kind == .OutOfMemory`, the reason is
`Out_Of_Memory` (category `Internal`). I accept the coordinator's proposed rule
unchanged in scope, after checking the alternatives:

* **Broader rule (core `.OutOfMemory` over any wrapped error): rejected.** A
  driver that returns `.Process`, `.Transport` or `.Protocol` reported a fault of
  its own. The child may really have crashed. The task requires keeping unrelated
  faults. Miko orders `fatal` first internally, but the adapter's D4 exists to keep
  the most specific driver fault. For the shipped Claude driver the question does
  not arise, because a refused emit always latches `.Cancelled` first.
* **A new recorded fact (a cause-less core refusal seen by the wrapper): rejected
  as not minimal.** It would tell D4a apart from the case below, but it changes
  the machine, the Quint state and the replay. The gain is not worth that.
* **Accepted imprecision.** If a driver cancels on its own and Miko then fails to
  allocate the copy of that error's message in `sanitize_error`, Miko also reports
  `.OutOfMemory`, and D4a says `Out_Of_Memory`. A real local allocation failure
  happened in that run, so the report is still true. Both reasons are non-success
  and never retried. This is written in `design.md` §6.

Preserved behaviour, each machine-checked:

* Genuine driver cancellation: a cause-less driver `.Cancelled` over any core error
  other than `.OutOfMemory` (normally Miko `.Cancelled`) stays `Driver_Cancelled`
  with `miko_kind` `.Cancelled`.
* First cause and precedence: D1 to D3 are untouched. Host cancel, sink closed,
  deadline, output and event limits and permission denial still win over the D4a
  facts. The callback reentry protection is unaffected because admission and
  authorization are not touched.
* Output safety: D4a is non-success, so `result_text` is empty, usage is zero and
  `retry_safe` is false. Terminal evidence (`classify_none_iff`) still holds:
  `None` exactly under all nine bits.
* Close obligation: the shell machine and its theorems (`join_on_done`,
  `settle_*`, `leak_settles`) are unchanged. `classify` does not appear in the
  machine.

## Changes made to design.md

1. §2 new fact 13: the F6 path through `core_emit`, the Claude latch,
   `turn_drive` and `machine_prompt_done`. It also records that `t.oom` is the only
   cause-less core refusal, and the `sanitize_error` path.
2. §4 `miko_kind` comment now points to the new §6 "Diagnostic kind" rule.
3. §6 table: `Driver_Cancelled` excludes the D4a cell, and `Out_Of_Memory`
   includes it.
4. §6 decision list: new row D4a, with a rationale block that states its
   precedence, its exact scope, what stays unchanged, and the accepted
   imprecision.
5. §6 new "Diagnostic kind": under the D4a facts `miko_kind`/`code` come from
   Miko's outcome error (`.OutOfMemory`). Otherwise the round-2 order applies (first
   wrapped error, then outcome error, then close error). The reason never
   contradicts `miko_kind`. This needs a matching change in `build_outcome`, which
   currently always prefers the wrapped-call diagnostic.
6. §6 flags: under D4a `retry_safe` and `turn_completed` are false,
   `unknown_outcome` follows the driver's flag, and no output is exposed.
7. §8 new T5a with Lean names. The exhaustive `Facts` test now covers T5a. E4 now
   requires `Out_Of_Memory` (never `Driver_Cancelled`) for every injected Miko
   out-of-memory with no cause.
8. §10 Quint: the decision list carries D4a. A new `core_oom_run` covers it (plus
   its genuine-cancel and cause-first siblings). The two round-2 runs are named.
   New unit-test row "Core out of memory (F6)" with the coordinator's `fail_from`
   0–2 cases and the scripted-driver contrasts.

For the implementer: `classify` in `machine.odin` (D4a before D4),
`build_outcome` (diagnostic rule 1), the Quint decision list (`adapter.qnt` D4),
the exhaustive `Facts` test, and a strengthened
`test_allocation_failure_at_every_point` that asserts the exact reason. Replay
needs no new observable.

## What the Lean contract proves (all checked in the run above)

New in round 3 (T5a):

* `d4a`: under no admission refusal, violation or cause, wrapped `.Cancelled` and
  core `.OutOfMemory` gives `Out_Of_Memory`.
* `d4_rule`: the exact revised rule for every wrapped error after D3:
  `if inner = cancelled ∧ core = outOfMemory then outOfMemory else mapKind inner`.
* `d4` (restated with the D4a exclusion), and `d5`–`d7` reproved through the new
  row.
* `genuine_driver_cancel`, `genuine_cancel_outcome`: wrapped `.Cancelled` with core
  ≠ `.OutOfMemory` gives `Driver_Cancelled`, `Provider_Error` and `miko_kind`
  `.Cancelled`, with no output.
* `unrelated_inner_fault`: any wrapped error other than `.Cancelled` keeps
  `mapKind`, whatever the core reported.
* `revision_conservative`: outside the D4a cell the revised `classify` equals the
  round-2 list `classifyPrev`, which is kept verbatim in the file.
* `revision_only_cell`: if the two lists differ, then admission passed, no
  violation and no cause were recorded, and the facts are exactly the D4a cell.
  This is the precedence statement.
* `revision_cell_values`: in that cell, round 2 said `Driver_Cancelled` (the
  defect) and round 3 says `Out_Of_Memory`.
* `cause_beats_oom`: a recorded cause decides by `mapCause` and is never
  `Out_Of_Memory`.
* `reason_matches_diag`, `diag_oom`, `diag_genuine_cancel`: whenever D4a, D4 or
  D5 decides, the reason is `mapKind (diagKind f)`.
* `oom_rule_outcome`: under D4a, reason `Out_Of_Memory`, `reasonCategory` =
  `internal`, `diagKind` = `.outOfMemory`, not success, `exposedBytes` = 0 and
  `retryAdvice` false for every driver flag combination.

Retained (unchanged statements, reproved where `classify` changed):
`classify_none_iff` (T4 terminal evidence), `d1`–`d3`, the `*_never_success`
corollaries, `host_cancel_is_cancelled`, `deadline_is_timeout`; overflow-safe
accounting `budget_*`, `fold_*`, `stream_bounded`, `budgets_hold`, `satInc_*`,
`deadline_*`; authorization `auth_at_most_once`, `auth_never_refreshed`,
`admission_spends`, `duplicate_zero_calls`, `perm_*`; no duplicate dispatch or
retry `reachable_inv`, `at_most_one_dispatch`; settlement on cancellation or a
failed close `join_on_done`, `cause_latched_run`, `no_call_after_cause`,
`deadline_closed_after_prompt`, `prompt_success_not_timed_out`,
`prompt_failure_after_deadline`, `settle_after_prompt`,
`settle_cancel_mid_prompt`, `leak_settles`.

None of these is a placeholder. Each constrains a concrete definition
(`classify`, `classifyPrev`, `diagKind`, `reasonCategory`, `retryAdvice`,
`exposedBytes`, `budgetAccept`, `deadlineAt`, `satInc`, `admitPermission`,
`authRun`, `step`). Scope: mathematical models only. The link to Odin is the
replay and the exhaustive `Facts` test (§8, §10). Not proved: Miko's internal
ordering (read from source, fact 13), Odin memory safety, thread safety, or real
CLI behaviour.

## Earlier corrections, still in force

R1 deadline live window. R2 `No_Violation` excludes the success counts. R3
`turn_completed` means the inner prompt returned `.None`. R4 `max_stream_bytes >=
2 * max_result_bytes`. R5 driver turn cap at Miko's 64 MiB backstop. R6
Unicode-blank prompts rejected. R7 saturating counters. R8 single use is per
`Authorization` value. D10 totality. Pin `421561a` facts 1 to 12. The close
obligation (`closeStart` keeps the handle held, `closeDone` alone releases it). The
fixture test is required. The round-2 implementation fixes (authorization
reserved before any callback, S10 as a transition property) do not touch the
contract and stay valid.

## Remaining assumptions

* Miko's ordering at pin `421561a`: `t.oom` before `perr` in `turn_drive`, and
  `fatal` before `cancelled` in `machine_prompt_done`. If a future pin changes
  either one, fact 13 and D4a must be rechecked.
* An injected driver that reacts to a refused emit with something other than
  `.Cancelled` keeps its own reason under D4 (by design). The OOM then appears only
  through the core error, not in `miko_kind`.
* The `sanitize_error` imprecision described above.
* Real Claude CLI frame shapes and `stop_reason` presence are unverified offline. A
  missing `stop_reason` is `Unverified`, and the owner should confirm this against
  a real CLI.
* The host serializes use of an `Authorization` and never copies a `.Fresh`
  value. An injected driver that never polls and never returns blocks `run_step`.
* The Lean model abstracts the Odin code. Its faithfulness rests on the replay and
  the exhaustive `Facts` test.

## Design gate

After writing this approval I attempted `mise exec -- sh scripts/verify-design.sh
adapter` in the foreground. The permission layer refused it before it started
(`This command requires approval`), so I have no exit status and no log. I read
the script. It requires `APPROVED` on line one and a non-blank rationale, which
this file meets. It then re-runs the same Raven proof and axiom audit, requires at
least one theorem, and re-checks the SHA-256 of `design.md`, this file and the
proof. That run belongs to the separate gate. I claim only the coordinator's
recorded result for proof digest `3bc89c52…`.
