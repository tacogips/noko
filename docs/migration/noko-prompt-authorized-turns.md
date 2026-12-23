# Monitored prompt turns, steps 3 and 4

Design for the 119-command host at `25db1a45`, approved before code. The
current state is under [implementation state](#implementation-state). The
coordinator reports separate acceptance of park (`e5b4069`) and receipt
(`d84c39e`). Their combined behavior is in scope.
Keep the [admission](noko-prompt-retry-admission.md) and
[receipt](noko-prompt-receipt.md) contracts, codecs, proofs and gates.
This plan claims no verification result.

## Step 3. Admit one operation

Extend the durable workflow entry in `odin/cmd/noko`, runhost help,
`parse_request`, progress option handling, `Request` and typed validation.
Keep the store prefix, original policy options and final FILE. Delegate
grant parsing to `flowrun.decide` once, including its resume dummy operand.

```text
noko workflow run --store ROOT --run-id ID --stall-seconds S --max-replacements N --max-steps L --deadline-ms D --prompt-limit B [--retry-step-ceiling C] GRANT FILE
noko workflow resume --store ROOT --run-id ID --retry-prompt PATH --retry-id R --if-revision H [--renew-steps K] GRANT
GRANT = --authorize-launch --claude BIN --workdir WD --home HOME [--model MODEL]
```

Require the monitored pair on creation and all three repair fields together.
Track presence separately from value. Check canonical unsigned decimals,
positive R and H, policy ranges and checked conversions before narrowing.
Use `request_policy` for S, N and D. Seal 0 < B ≤ `recovery.DEFAULT_FINAL_BYTES`,
L ≤ C ≤ `flowrun.MAX_BUDGET`, default C = L. Reject stray K or C, repeated,
unknown, partial, misplaced or cross-verb fields, invalid paths, inactive
typed data and missing explicit consent before any open, including PATH,
FILE, root and database. Keep the original grammar without opt-in.

`flowrun.decide` and `request_policy` accept wider values than
`agentpolicy.resolve`. Close that gap before any open or create. Export one
pure, allocation-free path, home-placement and model predicate from
`odin/agentpolicy`. Make `resolve` use it too, without changing its results
or proofs. BIN, WD and HOME must each be 2–1023 bytes of valid NUL-free
UTF-8, absolute and canonical: no empty, `.` or `..` component and no
trailing `/`. HOME must be strictly below WD. The effective MODEL must pass
the same model predicate. Run it in `validate_request` before PATH or FILE,
and again in `prompt_host_create` and `prompt_host_open` (when a grant is
supplied) before `walk_root`, so typed callers cannot bypass it. These limits
apply only to prompt mode. The legacy grammar is unchanged.

D keeps its `request_policy` range, including values above 300000. It remains
the sealed run deadline. The `agentpolicy` maximum of 300000 ms bounds one
turn, not the run. Apply it at issue as defined under Final issue predicate.

Require one ordinary tool-free Claude Code agent, empty system prompt,
no fanout or parallelism. Check compiled plan, actual role, projection,
grant and route before creation. Reject window, profile, standalone,
alternate model switching, unsupported control, unmonitored and other
driver combinations before effects. Never fall through to legacy resume.
Resolve an omitted prompt-mode model from `modelswitch.CLAUDE_PROFILE_MODEL`
(`claude-sonnet-5-6`) before binding and issue. Preserve explicit permitted
models exactly. Keep historical 5.5 profile inspection read-only. Preserve
effort and child mode. Do not rewrite profile or workflow role pins.

## One owner and one measured input

Use `prompt_host_create/open` and `prompt_host_view`. Let Session borrow
the Prompt_Host plan, owner, head, engine and stamp through drive and join.
Keep a single lock and one cleanup owner. Refresh borrowed views after
each successful scratch swap. Route `do_append`, including safety and
nonagent transitions, through `prompt_host_step` and `prompt_pair` for v5.
Keep the actual scheduler, projection, job slots, monitored sinks,
`dispatch_one`, `mon_dispatch`, `mon_complete` and physical retirement.
No parallel journal, parser, worker or transport.

* For the initial agent freeze the resolved projected input once. For
  repair read PATH once with bounded native file checks. Use
  `assemble_repair` with the committed rejection and exactly one
  `[local handover: local overflow]\n` or
  `[local handover: provider refusal]\n` line. Append only the replacement.
  `resolve` refuses blank, NUL or invalid UTF-8 input, so apply the same
  refusal to the initial input in `prompt_measure`, before Claim or Dispatch
  commits.
  Reject blank, NUL, invalid UTF-8 or combined length above 4096
  (`flowrun.MAX_TEXT_BYTES`). Preserve whitespace and source. Never project
  the old reservation input over the repair.
* `prompt_host_repair` currently measures into a wiped stack buffer.
  Factor its checked core to use caller storage and return the same borrowed
  assembly for live dispatch. Preserve the typed receipt consumer. Use
  bounded session allocator storage. Keep it immutable through the last
  physical join including cancellation. Wipe and release each owned buffer
  once on every exit. Clear borrowed references before releasing the owner.
* `prompt_measure` binds full body, assembly and frame-domain commitments,
  nonzero input revision and `adapter.claude_frame_bytes`. The frame
  commitment covers the assembly under the pinned encoding domain.
  Check all fields again against the frozen bytes before issue. Never rely
  on the short revision or raw length. Keep checked u64 accounting.

### Measured and issued bytes for stages 1–4

Require independent Neon design approval before changing the two adapter
files. For Darwin `.Claude_Code` at Miko `feda833`, preserve
`claude_frame_bytes(prompt: string) -> (size: u64, ok: bool)` and return
`claude.request_bytes(prompt, "", CLAUDE_FRAME_BYTES)` directly. Use the
same 8,388,608-byte frame cap as `run_claude_step`. Keep its separate
67,108,864-byte turn backstop. Miko counts and writes with one encoder.
Remove all Noko production JSON fragments, escape rules, fixed overhead
and frame arithmetic.

For each initial or repaired turn, the receipt's `frame_bytes`, the
pre-issue count on the same immutable assembly and the length of the
complete stdin record must agree. Issue that assembly unchanged through
physical join, with one user text block, empty system prompt and exactly
one trailing LF. Measurement failure or a mismatch prevents issue.
Apply the sealed B (at most 262,144 bytes) separately to a successful
count. Preserve the local overflow, retry and one-use grant rules below.

Measurement borrows bytes without allocation, retention, logging or I/O.
For caps from 1 through 67,108,864 inclusive it returns `(N, true)` iff
the encoded record fits. Invalid caps and oversized records return
`(0, false)`. Empty, blank, NUL and malformed UTF-8 bytes are measurable.
Keep host text checks, driver validation and launch authorization separate.

In `claude_frame_test.odin` use hand-counted expectations independent of
Miko, with no driver handles, private calls or second sizing call as oracle.
The empty record costs 80 bytes including LF. Check each ASCII byte
individually (quote, backslash, BS, FF, LF, CR and TAB cost two, remaining
C0 bytes six, others one), mixed escapes, multibyte UTF-8 including
U+2028/U+2029, and the nonvalidating cases above. At adapter level require
`(8_388_608, true)` at exact fit and `(0, false)` one byte over, both for
plain text and when escaping alone crosses the cap. The host's 4096-byte
input bound keeps this driver boundary out of CLI tests.

Keep the independent `tests/prompt_turns/check.py` oracle. Compare the
offline Claude process's complete stdin against `record_bytes` for the
real CLI's initial turn and both handovers. Use its length for the B
boundary below. Require start markers, grant and charge accounting,
reopen checks and all negative controls even when output looks correct.

## Commit before issue

1. Initialize recovery on the actual first Reserve. Pair Dispatch with
   Claim using framed bytes. Equality fits. Above B commit Local_Overflow
   with zero starts, then `Prompt_Reject` (13) on the same dispatched
   parent before ordinary failed delivery. Stop drive on Rejected.
   A prefix interrupted before park grants nothing.
2. On explicit reopen verify the entire selected prefix, original grant
   commitment, consent and request. Authenticate repeats against the
   original intent before testing stale H, including after settlement.
   Same R and identical intent return history only. Changed intent
   conflicts. Another R cannot reuse the parent. For fresh R require H
   equal to the selected head and the sole last safe parked parent.
   Run `runprogress.admit_repair` on append and replay. Require distinct
   body and assembly, fresh revision and 0 < new frame < old frame,
   new frame ≤ B. Reject collisions and inconsistent observations.
3. Compute U from scheduler use plus committed extra charges. If U < L,
   require K absent and use L. Otherwise require L < K ≤ C and U < K.
   Reject wrap, terminal Step_Limit, depleted N, stale keys, exhausted
   attempts, sequences, engine or journal revisions. Preflight the actual
   successor and Retry on scratch. Reserve space for Dispatch, Start,
   settlement and required publication under the 512 revision bound,
   runstate's three-free rule and recovery's SETTLE_RESERVE. Optional
   progress cannot spend this room. Keep L fixed. Never refund or reset.
4. Commit `Prompt_Retry` (14), intent, effective limit, distinct grant
   and charge references and one extra debit atomically. Only a fresh,
   acknowledged reservation may supply `record.issued[0]` to this owner.
   Require same ticket and checked next attempt. Dispatch pairs Retry
   with that Reserved key, closed parent, exact measurement, route,
   pre-dispatch head, engine request ID and reserved references. No
   second debit. R is independent of the engine sequence.
5. At each append retain private file, device, inode, owner token, stamp,
   binding and source checks. Sync image and verified result before their
   record. Wire cancellation rechecks into selection. Require pending
   sync, rename and both barriers before promotion. Check actual returned
   operation, key, revision and Launch effect. Prepared, Fresh, an auth
   reference or `h.authorized` alone proves no right. A substituted Stop,
   denial, failed barrier or lost acknowledgement issues nothing.
   Discard the live right on failure. Reopen selected history only.
   A selected reservation stays spent and blocked. Uncertain Dispatch
   stays unknown. Neither can be replayed into a launch.

### Final issue predicate

Only the acknowledging process can consume a matching unspent right once.
Require the live owner and generation, selected dispatch stamp, full key,
run, step, node, role, policy revision, boot, route, grant and input to
match. Recheck cancellation marker, revocation, monotone clock, stall and
original deadline before dispatch and immediately before issue. Equality
expires. Do not restart D on repair. From one monotone sample at issue, set
`turn_ms = min(start_ms + D - now_ms, 300000)` after checked arithmetic
proves the difference positive. Pass `turn_ms`, never D, as
`Limits.deadline_ms` to the `agentpolicy.resolve` limits, to the policy,
launcher and workspace ceilings and to the adapter limits of this attempt, so
the actual worker obeys it. The original `start_ms + D` expiry and cancellation checks
stay authoritative. A turn that reaches its bound is timed out, never a
refusal, and cannot park or renew. A repair computes a new `turn_ms` against
the same original deadline. Keep real start and progress sequence checks. Stop and drain on stall without nudge
or replacement. Fence late callbacks and results.

Compose `agentpolicy.resolve` with the actual bound launcher, restricted
workspace, ceilings, model, frozen prompt and fresh local consent. Derive
nonzero identities and serial from the real owner and attempt. Compare
against the sealed authority independently. Reject invalid home placement
or unsupported capabilities. Use stable grant storage, `grant_issue`,
`grant_begin` or its controlled form, lifecycle dispatch and `grant_finish`
for reserve and spend. Settle held denial without claiming a return.
After dispatch require actual return before spend. Consume the live
issue right before crossing the existing worker gate. Preserve flowrun
job cancellation, `run_grant_step`, `adapter.authorize`, `run_claude_step`
and vendor/miko Claude. Never invoke a second policy worker. Keep
authorization and launch checks on the real path even for offline tests.

## Step 4. Distinguish definitive refusal

`flowrun.scalars_of` collapses Refused and Truncated into Provider_Refused.
Its `turn_completed` requires ALL_EVIDENCE. Adapter `machine_evidence`
sets Stop_Ok only for Completed. A clean refusal therefore cannot pass
that success check. Preserve both legacy fields. Carry the exact closed
stop class and a separate checked refusal fact in `Job_Scalars` before
publication and outcome release. Retain them through joined settlement.

Require adapter reason **and** stop Refused, valid scalars, turn ran,
inner prompt returned successfully, evidence exactly ALL_EVIDENCE minus
Stop_Ok, no cleanup failure, cleanup succeeded or unnecessary and no
unknown outcome. Require one matching committed Start, verified terminal
receipt, exited, joined, retired and no outstanding effect. Unknown,
contested, stale or late facts dominate. Never infer refusal from text,
exit code, truncation, timeout or partial output.

For this first refusal pair Complete Refused with Prompt_Reject before
ordinary delivery. Park without closing the ticket. On the successor
settle once through ordinary Complete, including Failed paired with
recovery Refused for a second definitive refusal. Never park again.
Persist verified success before ordered publication. Keep ambiguous
effects fenced. Status and plain resume never issue. Preserve existing
unsupported active resume behavior and verified safety settlement.
Cancel, deadline and Stop may close a parked ticket without resurrection.

## Acceptance after approval

Add only `verify:prompt-turns` and append it once to test dependencies.
Keep every existing declaration and dependency. Use pinned mise Odin
dev-2026-12, Python 3.13.18, Lean 4.36.0, Quint 0.35.0, Java and gitlinks
unchanged except for the coordinator's reviewed Miko pin above.
Run named checks in checked debug and optimized speed builds.
Require real assertion counts, fatal memory failures, leaks and bad frees.

| Check | Required observation |
| --- | --- |
| Grammar and typed requests | Exercise all six flags, valid original policy flags, absent consent, duplicates, bad decimals, zero, overflow, missing FILE, wrong verb, invalid mode and inactive values. Count zero opens on malformed input. Check unsupported plans and routes leave no database, marker or child. |
| Policy bounds | With D = 300000, 300001 and 86399000, admit, park, reopen and repair. Require turn limit min(remaining, 300000), unchanged sealed D and expiry at start + D. With a fake clock, a turn reaching 300000 times out and cannot park. For BIN, WD and HOME test 1023 and 1024 bytes, `.`, `..`, `//`, trailing `/` and `/`; HOME equal to, beside or above WD; and a bad model, through CLI and typed create. Each refusal counts zero opens and leaves no database, host directory or child. A blank initial input commits no Claim or Dispatch. |
| Wire boundary | Build and invoke the real Noko binary by exact path in separate processes. Use only a deterministic local Claude fixture. Independently record starts, argv and complete stdin through EOF. Compare bytes and measured count with a separate oracle including LF, escapes, Unicode and a handover crossing B. At fixed size F test B = F−1, F, F+1. Check default and explicit model, effort and role. |
| Reopen and settle | Process one parks and exits. Process two repairs to verified success. Require cumulative markers 0→1 local and 1→2 provider. Also run initial success, repaired failure and repeated refusal. Check both keys, phase, revisions, charges, results and terminal state by independent reopen. Status, plain resume, duplicate, conflict and third attempt add no start. Refuse fixture-only output, missing binaries, missing expected markers and mismatched journal evidence. |
| Denied repair | Same body with new ID, same size, shorter raw but larger frame, still oversized, bad text, stale H, crossed owner, key, boot, mode, route, policy, effort or grant with same legacy fingerprint. Check no new launch or unauthorized write. Test N exhausted, request and revision limits, unused, missing, equal, excessive and sufficient renewal, U = L and stopped scheduler. |
| Failure boundary | Force denial before selection, uncertain reserve and dispatch acknowledgement, restart after each, double consume, revoke, clock regression, stall, deadline equality and cancellation before issue, while running and parked. Check join, no resurrection and no late publication. Vary every refusal evidence bit, max_tokens, missing Start, cleanup failure, partial result, unknown effect and mismatched generation. |
| Combined host | Review all three overlapping host files against the coordinator combination record. Exercise execute_run, execute_reopen, cancel_busy, binding and receipt readers. Preserve NOKOWIN1 separately from NOKOHST4/header 2 and NOKOHST5/header 3 with NOKOPMF1. Check both normal and busy cancellation for window and prompt, stable snapshot before marker and revalidation under owner. Reject mixed, missing, damaged or substituted evidence and unsupported readers. In window_bridge and window_journal and both native test files require explicit rejection of Prompt_Reject and Prompt_Retry before any barrier or write. Keep old golden bytes and historical reads. |

Scan new records, reports and logs for synthetic prompt, reply and credential
canaries including escaped forms. Seed a leak to check detection. Isolate
fixture wire and unchanged source storage. Keep diagnostics bounded.

* Prove executable Lean equations for exact refusal and issue iff all
  guards hold. Prove truncation and unsafe evidence cannot park, denial
  cannot issue and consumption excludes reuse. Audit axioms and warnings.
  Compare boundary vectors with production Odin. IO provenance stays native.
* Model the new decisions in small Quint traces with init, acknowledge,
  deny, issue, revoke, join, classify, consume and reopen. Record inputs
  in post-state. Require positive and negative witnesses and seeded runs.
  Replay decoded inputs through public production decisions externally.
  Compare reason, stop, key, right, issue count and disposition initially
  and after every action. Require compiling controls that accept truncation,
  skip acknowledgement, ignore ownership or allow reuse to diverge on
  the named witness. Retain minimized failures under tests.
* Check deps.py before and after, external consumer and private denial.
  Keep runprogress direct dependencies limited to recovery, runstate and
  flowrun. Keep policy provider-independent and runstore free of direct
  adapter or host imports. Compose concrete authority in runhost.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME, data, TMPDIR, TMP
and TEMP. Clean only that run. Keep binaries, logs and traces under
lane-specific resolved .raven paths. No real providers or network.

## Implementation state

Steps 3 and 4 and their checks are written. **Nothing has been compiled or
run.** The implementing node could not run the compiler, so every Odin file,
the proof, the model and the task are checked by reading only.

* `prompt_parse.odin`, `prompt_issue.odin` and `prompt_drive_darwin.odin` in
  `odin/runhost` hold the grammar, the gate and one-use issue, and the live
  turn. `flowrun.Job_Scalars` carries `stop` and `refused`.
  `agentpolicy.launch_inputs_ok` is the shared path and model rule.
* `verify:prompt-turns` runs `proofs/PromptTurns.lean` with its mutated control
  and vectors, `prompt_turns_test.odin` (7 tests), `tests/prompt_turns/check.py`
  on the real `noko`, `prompt_turns.qnt`, `prompt_turns_replay` and
  `prompt_turns_check.py` (4 mutants). It also runs the frame, handover and
  repair-decision tests (3, 3 and 8). The process check has 12 scenarios.

Gaps against the acceptance table above:

* The model covers the gate, the one-use issue and refusal classification.
  Journal acknowledgement and ownership enter as booleans. The host that derives
  them is exercised by the process check, not by replay.
* The process check does not force uncertain appends, restart after each, clock
  regression, or a crossed owner, key, boot or route. It has no fake clock, so a
  turn that reaches 300000 ms is not run. D of 300001 and 86399000 parks and
  repairs on the real CLI, but the expiry of either is checked on the gate only.
* Window separation has no new test. It rests on `verify:durable-window`.
* No new private-access probe covers the live turn procedures.
* Seeded random traces come from `raven quint test` only.

## Coordinator handoff

Open are Neon design approval, the adapter and test edits, compilation,
every named check, integration verification and
independent Neon P0/P1 review of steps 1–4 including hardcoded values and
runnable checks. Require diff, reviewed pin, frozen file and combination
scope checks, single-thread vet of noko,
runhost and runstore, then the coordinator's serial targets
`test:adapter`, `test:adapter-consumer`, `verify:prompt-turns`,
`verify:prompt-receipt`, `verify:prompt-park`,
`verify:run-progress`, `test:agentpolicy` and `verify:durable-window`.
Record final exit and complete log path for each. Incomplete logs fail.

Step 5 retains whole-route Quint replay and the full mutation matrix.
Step 6 retains concurrent process races, exhaustive cut, stress, allocation
and cancellation sweeps, full leak coverage and aggregate acceptance.
Leave `verify:prompt-admission` intentionally failing until that lane
closes and the coordinator runs `mise run test`. Migration remains open.
