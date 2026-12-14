APPROVED

# Design review: odin/adapter/design.md

Reviewer role: design review, `design-review.md` and `proofs/Adapter.lean`. I wrote
no production code, Quint or tests. I made every design correction directly in
`design.md`. They are listed below.

## Verification evidence

| Item | Value |
|---|---|
| Command | `mise exec -- .raven/raven lean prove odin/adapter/proofs/Adapter.lean` (from the Noko root, foreground) |
| Executed by | The Riela coordinator, independently. My shell refuses this command with `This command requires approval`. I also could not run `shasum` or `openssl` on the file. I did not seek wider permissions and did not delegate the proof. |
| Log | `.raven/noko-adapter/co-proof.log` (complete, written by the coordinator, not by me) |
| Digest in the log | `913f793eddd017994680e53fb757feedff5d20a2f8b8a26302030da98f99ca72  odin/adapter/proofs/Adapter.lean` |
| Result | `axiom audit ok: odin/adapter/proofs/Adapter.lean (893 declarations, 387 theorems, only propext/Classical.choice/Quot.sound)`, `exit 0` |
| Toolchain | Lean `4.36.0` (`.raven/noko-adapter/co-probe.log`), warnings as errors |

Why the digest is my final proof: the coordinator hashes the file every 4 s and
re-runs on every change. My last proof edit was the split of `step_inv` into one
lemma per operation. Every earlier intermediate version still had the monolithic
`step_inv`, which hit the 200 000-heartbeat timeout. So an `exit 0` can only come
from the final text. I made no proof edit after that run. The blocking proof gate
checks the file again on its own.

The previous result (`762ba71b…`, exit 1) and how each diagnostic was fixed without
changing any theorem statement:

- 56 uses of deprecated `if_pos`, `if_neg`, `if_true` and `if_false`. I replaced
  them with two local lemmas, `iteT` and `iteF`. Each has the same signature as the
  core lemma it replaces and is proved by `cases` on the `Decidable` instance. The
  two `join_on_done` rewrites now use `iteT`/`iteF` with an explicit condition.
  This does not depend on the new core names.
- `step_inv` timeout. I split it into 13 lemmas, one per operation
  (`step_inv_admit` … `step_inv_finish`). Each one unfolds only its own arm of
  `step`, splits only the branches that arm reaches, and runs under a local finite
  bound, `set_option maxHeartbeats 4000000 in`. `step_inv` keeps its statement and
  dispatches on the operation.
- `budgets_hold` rewrite. `init` had been unfolded only in `hm`. The fix states
  `(run (init a b e) ops).maxBytes = b` and `… .maxEvents = e` directly, by
  definitional equality from `hm`, and rewrites with those.

`classify` has no Cartesian case split. `classify_none_iff` and `d1`–`d7` decide one
row at a time with `by_cases` and use only the hypotheses that reach that row.

`scripts/verify-design.sh adapter`: see the last section.

## Close obligation (the earlier contradiction)

The first `Adapter.lean` had `closeStart` increment `closes` while the handle was
still held, and that broke `held → closes = 0` at that very transition. I rechecked
this against the current version. The model and the design now agree:

- `closeStart` (`machine_close_start`) is the invocation of the wrapped close. It
  requires `held`, `closes = 0` and phase `Ready` or `Prompted`, and it only moves
  the phase to `Closing`. It does not touch `closes`. `Closing` still holds the
  handle, because the obligation to close is not discharged until the inner close
  returns.
- `closeDone` (`machine_close_done`) is the only place that releases the handle,
  sets `closes` to 1 and records the close result. It moves to `Closed` (Lean
  `released`) whether the close succeeded or failed.
- Inv 17 (Opening) now states `everHeld = false ∧ opens = 1 ∧ closes = 0 ∧
  held = false ∧ prompts = 0`. Inv 18 (Closing) now states `held ∧ everHeld ∧
  opens = 1 ∧ closes = 0`. Unreachable pre-states with, say, `closes = 1` in
  `Opening` can no longer break the `openDone` and `closeDone` induction steps.
- At most one close is retained: `join_on_done` gives `closes = 1` exactly when a
  handle was ever held, and Inv 3 with Inv 1 gives `closes ≤ 1`. `settle_*` and
  `leak_settles` show exactly one close whatever the close returns.
- `design.md` §7 has a new paragraph, "Close obligation", with the same
  statement. It names Lean `released` as the design's `Closed` and lists the other
  paths into it (refused admission, failed open, open refused after a cause).
  Implementer and tests: `closes` changes only in `machine_close_done`, and the
  Quint `safe` and replay must observe `held ∧ closes = 0` in `Closing`.

## Miko pin audit (`421561a`, was `f7aadba`)

I read `vendor/miko/claude/{life,session,request,frames,options,wipe,json}.odin`
and `tests/fixture/main.odin` at the pin. Each requested change is confirmed:

- **Closed is terminal.** `life_step` returns false for every operation in
  `Closed` except `Init`. `Close` needs `closes == 0` and no live child, and it
  sets `Closed`. `life_safe` requires `(closes == 1) == (phase == Closed)`. In
  production `close_session` and `prompt_turn` return `.Internal` on a closed
  handle. Adapter effect: none on the happy path. The adapter's wrapper already
  refuses a second close before it reaches the inner driver, so Miko's refusal is a
  second line of defence. If it were reached, it would be `.Internal` →
  `Driver_Internal` or a violation, never success.
- **argv/env storage checked before OS copies.** `open_session` computes the
  environment storage and the argv storage (budgeted with a 128-byte model) from
  lengths alone, against 128 KiB and 256 entries, before `to_cstr` or any entry
  allocation. It refuses `working_dir` of 1024 bytes or more first, then checks that
  the directory exists and is searchable. `build_argv` repeats the bound for each
  prompt. Adapter effect: **design defect, corrected.** Check 14 allowed working
  directories up to 4096 bytes, so a 1024–4096-byte path passed admission and then
  failed at open as `Driver_Rejected`, after a dispatch. Check 14 is now at most
  1023 bytes. Checks 13 and 16 already keep the storage total far below 128 KiB (a
  new admission note shows the sum). New §2 fact 12.
- **Held-pipe malformed tails and wrongly typed frames rejected.** `read_once` at
  EOF and `drain_available` at EAGAIN both call `reject_tail` → `.Protocol`
  `P_UNTERMINATED`. Output still arriving after `DRAIN_READS` is
  `P_OUTPUT_AFTER_EXIT`. `json_string` and `json_count` separate "absent or null"
  from "present and wrongly typed". The second is `P_BAD_FIELD`, which covers
  frame type, subtypes, event, block and delta types and a non-string
  `stop_reason`. Adapter effect: D4 maps all of these to `Protocol_Failed`.
  `unknown_outcome` follows the driver (`written && !known`). A null or missing
  `stop_reason` stays empty → `Absent` → `Unverified` (D7). So terminal evidence
  stays conservative.
- **Cancellation polled while draining.** `drain_available` calls `poll_cancel`
  before each read, and `decide` polls cancel before and after the final
  `ResponseSnapshot`. All of these polls go through Miko's core cancel to the
  adapter's cancel wrapper. Adapter effect: the wrapper returns true only after it
  records a cause (host cancel, or deadline while still `Prompting`), so the
  driver's `.Cancelled` always comes with a recorded cause, and D3 decides
  (`Cancelled`/`Timed_Out`). This is still before the prompt returns, so it is a
  deadline before completion, which is consistent with Riela and S10. A refused
  snapshot (stream or event budget) is latched by the driver as `.Cancelled`
  "event sink stopped". The adapter has already recorded `Output_Limit` or
  `Event_Limit`, so the result is `Output_Exceeded`.
- `wipe.odin`: the driver's turn arena and working buffers are zeroed on release.
  The result text Miko returns is a turn-scratch copy that outlives close and is
  then owned by `a`, as §9 assumes. No adapter change.
- Internal retry: `life.Retry` models only the core's attempt loop. The driver
  never retries itself. Setup failures are `.Transport` with `retryable` only for
  transient errno values before anything was written. With `retry = {1, 0, 0}`
  the core never retries. The adapter only reports this through `retry_safe`.

## Fixture gate

`scripts/check-noko.sh` now builds `vendor/miko/claude/tests/fixture`, creates
`$work/ok` and passes `-define:NOKO_ADAPTER_FIXTURE=$work/fixture` to both the
`-debug` and `-o:speed` builds. I read the fixture. Scenario `ok` (from the
working directory's last component) checks the exact fixed argv with no model,
`PATH=/usr/bin:/bin` among only allowlisted names, and stdin equal to the `hello`
request. It then emits init, thinking, deltas, assistant and a result frame with
`"stop_reason":"end_turn"`. **Design defect, corrected.** §10 called the fixture
test optional and said "the gate does not supply it". It is now required: it fails
when the define is empty, and it states the exact inputs and the required outcome
(`None`, all nine evidence bits, `Hello`, `Completed`, counts 1/1/1, no child
left). A failed or ambiguous run must map to a non-`None` reason, is never
retried, and fails the test. No live provider is used.

## Earlier corrections, still in force

R1 deadline live window (Admitted to Prompting, S10). R2 `No_Violation` excludes
the success counts. R3 `turn_completed` means the inner prompt returned `.None`. R4
`max_stream_bytes >= 2 * max_result_bytes` because the final snapshot is charged
again. R5 driver turn cap at Miko's 64 MiB backstop. R6 Unicode-blank prompts
rejected at admission. R7 saturating diagnostic counters. R8 single use is per
`Authorization` value, a host obligation. D10 makes `classify` total, with `None`
only under full evidence. I rechecked these against pin `421561a`. The claude
`decide` still emits the whole answer as a final `ResponseSnapshot` after exit (R4)
and still polls cancel after it (R1/R3).

## What the Lean contract proves (all machine-checked above)

- **Overflow-safe bounded accounting:** `budget_ok_iff`, `budget_accept_value`,
  `budget_reject_unchanged`, `budget_le`, `budget_no_overflow` (counter and
  remainder < 2^64 when the cap is), `fold_le`, `fold_eq`, `stream_bounded`,
  `budgets_hold` (bytes and events within their caps on every trace); `satInc_*`;
  `deadline_fits`, `deadline_exact`, `deadline_iff`, `deadline_mono`.
- **Authorization and permission:** `auth_at_most_once` (at most one dispatch per
  value over every interleaving, including re-entrant ones), `auth_never_refreshed`,
  `admission_spends`, `duplicate_zero_calls` (a non-fresh value makes zero opens,
  prompts and closes on every trace), `perm_admitted_bounded`,
  `perm_unspecified_rejected`, `perm_escalation_rejected`,
  `perm_deny_all_admitted`.
- **No duplicate dispatch or hidden retry:** `at_most_one_dispatch` from
  `reachable_inv`, an 18-clause inductive invariant over all 13 shell operations.
- **Terminal evidence:** `classify_none_iff` (`None` iff all nine evidence bits,
  defined independently of `classify`), rows `d1`–`d7`, and
  `cause_never_success`, `violation_never_success`, `close_failure_never_success`,
  `missing_stop_never_success`, `oversized_never_success`,
  `retry_count_required`, `inner_error_never_success`,
  `host_cancel_is_cancelled`, `deadline_is_timeout`.
- **Settlement and cancellation:** `join_on_done`, `cause_latched_run`,
  `no_call_after_cause`, `deadline_closed_after_prompt`,
  `prompt_success_not_timed_out`, `prompt_failure_after_deadline`,
  `settle_after_prompt` and `settle_cancel_mid_prompt` (`Done`, exactly one close,
  cause kept, whether the close succeeds or fails), `leak_settles`.

None of these is a placeholder. Each one constrains a concrete function
(`budgetAccept`, `deadlineAt`, `satInc`, `admitPermission`, `authRun`, `classify`,
`step`). Scope: mathematical models only. The link to Odin is the replay and the
exhaustive `Facts` test (§8, §10). Not proved: thread safety, a hard time bound,
Miko or driver correctness, real CLI compatibility.

## Positions on the designer's decisions

1. A missing `stop_reason` gives `Unverified`. Agreed. The pinned fixture sends
   `end_turn`, and a real CLI build that omits it fails closed. The owner should
   confirm against a real CLI.
2. A failed admission spends the authorization. Agreed (`admission_spends`).
3. A late cancel wins, and a deadline after success does not fail the step.
   Agreed (R1, S10).
4. A close failure withholds a complete result. Agreed
   (`close_failure_never_success`).

## Remaining assumptions

- Real Claude CLI frame shapes, `stop_reason` presence and the ratio of stdout to
  answer size are unverified offline.
- Event text length is the retention measure. With an empty secret set, Miko
  retains at most the answer buffer plus copies bounded by the charged bytes.
- The host serializes use of an `Authorization`, never copies a `.Fresh` value, and
  calls `authorize` only from trusted code.
- An injected driver that never polls and never returns blocks `run_step`. There
  is no abandon path, by design.
- The default `max_events` of 262 144 may be low for very long outputs made of tiny
  deltas. That fails closed as `Output_Exceeded`.
- The Lean model abstracts the Odin machine. Its faithfulness rests on the replay
  of Quint traces through the production procedures and on the review of
  `machine.odin` against §7.

## Design gate

After approval I attempted `mise exec -- sh scripts/verify-design.sh adapter`
(foreground). The permission layer refused it before it started, with
`This command requires approval`. There is no exit status and no log from me. I
read the script. It requires line one `APPROVED` plus non-blank rationale, which
this file meets. It then re-runs the same Raven proof and audit that the
coordinator ran above, and re-checks the SHA-256 of `design.md`, this file and the
proof. That run belongs to the separate gate. I claim only the coordinator's
recorded result for digest `913f793e…`.
