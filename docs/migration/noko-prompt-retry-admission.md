# RC3 monitored prompt admission

First design only. Read-only design review must explicitly approve this
contract before implementation. No verification result is claimed.

## Offline scope and entry

Use the durable single tool-free agent route in [run progress](noko-run-progress.md).
Support one explicit repair of a local overflow or definitive provider
refusal. Use the existing one-shot Claude Code adapter with an empty system
prompt and its current grant rules. Exercise it only with local fixtures.
Reject other drivers, profiles, tools, model changes and parallel plans
before creation or issue. Codex framing depends on session data. Do not
estimate it or open a session to measure it.

Proposed additions to the existing monitored grammar follow.

```text
noko workflow run --store ROOT --run-id ID --stall-seconds S --max-replacements N --max-steps L --deadline-ms D --prompt-limit B [--retry-step-ceiling C] GRANT FILE
noko workflow resume --store ROOT --run-id ID --retry-prompt PATH --retry-id R --if-revision H [--renew-steps K] GRANT
```

GRANT is the complete existing launch grant including --authorize-launch.
Read PATH once as bounded replacement text. Never pass prompt text in argv.
Require all retry fields together. Reject duplicate, unknown, misplaced or
partial options and noncanonical or overflowing numbers in CLI and typed
admission. Require positive R and the selected head H. Keep FILE last.
Require 0 < B <= recovery.DEFAULT_FINAL_BYTES and seal B as final_limit.
The 4096 byte flowrun input bound makes the default 262144 byte limit
unreachable even at sixfold expansion. Never enlarge input buffers to test it.

Only this opt-in creates a new binding version. Keep prior stores readable
and their semantics intact. No upgrade by inference from missing evidence.
Status and ordinary reopen never dispatch in this mode. Allow safety
settlement and cancellation. No automatic stall replacement, retry or nudge
in this mode. Keep other monitored behavior unchanged.

## Checked invariants and owners

1. **One measured input.** Runhost borrows the resolved step input for
   initial dispatch. For repair prepend exactly one fixed line
   `[local handover: local overflow]\n` or
   `[local handover: provider refusal]\n` selected from the committed enum.
   The newline is one LF. Copy no past text, path, output or free-form
   diagnostic. Append only the new operator text. Reject blank, invalid
   UTF-8, NUL, excess input or combined text beyond flowrun.MAX_TEXT_BYTES.
   Never trim to fit. Freeze the assembled bytes through physical join.
   The host owns bounded storage with its session allocator. Wipe and
   release once on every exit, after join if issued. Workers borrow it.
2. **Exact frame.** Adapter owns a checked size function matching pinned
   Miko Claude request.odin. Count prefix, block open, escaped UTF-8 body,
   block close, suffix and final LF exactly once. Quote, backslash and
   short control escapes cost two bytes. Other controls below 32 cost six.
   Count remaining bytes verbatim. Check sums in u64 before narrowing.
   Validate driver and frame caps independently. Pass identical text to
   the actual driver. Bind its full domain-separated commitment and size
   before mon_dispatch and recheck before consuming the right. Replace
   len(input) in recovery requests for this mode. A short input_rev alone
   cannot prove identity. Reject collisions or inconsistent measurements.
3. **Rejection evidence.** Initial size above B commits recovery.Claim
   with Local_Overflow and zero launches before any worker or process.
   Equality fits. A real started, joined, retired turn with explicit
   adapter Refused, full terminal evidence, successful or unnecessary
   cleanup and no unknown effect commits recovery.Complete with Refused
   and one launch. Preserve the exact stop class through flowrun scalars.
   Its shared Provider_Refused also includes Truncated. That class alone
   cannot authorize repair. Never infer refusal from stderr, output text,
   exit, timeout or a partial frame. Refusal proves no token limit cause.
   Unknown effects dominate even a refusal. Fence late results and deny
   repair on lost start evidence, incomplete cleanup or contested receipts.
4. **Changed and smaller.** Runprogress owns a pure checked decision
   shared with replay. Require the last closed overflow parent, explicit
   engine mode, no prior repair, distinct replacement body and distinct
   assembly, fresh input revision and 0 < new frame < old frame with
   new frame <= B. Compare body commitments before adding handover so
   repeating the original with a new envelope or ID fails. Deny equal
   lengths, smaller raw text that expands, and still oversized repairs
   before reservation. Never modify the stored plan or source.
5. **Fresh authority.** Compare the supplied grant to the actual bound
   grant at creation, open and dispatch. Seal a versioned canonical
   commitment covering executable, working directory, home, model, route,
   effort, child mode and all relevant policy fields. Require inactive
   fields canonical. The old four-string grant_fingerprint misses route
   and effort. Neither it nor a self-comparison of caller values suffices.
   Require fresh explicit consent for this request. Bind distinct one-use
   grant and charge references to R, H, run, parent, successor key, route,
   policy, effective limit and replacement identity. Derived auth_ref
   values alone grant nothing. Preserve agentpolicy issue, reserve and
   spend rules and adapter authorization. Add no second worker path.
6. **Independent bounds.** Default C to L. Require L <= C within existing
   root policy bounds. Keep header and scheduler limit L immutable.
   C authorizes only a possible extra monitored charge. Let U be scheduler
   use plus committed monitor charges. Require U + 1 <= L, or explicit
   renewed consent with L < K <= C and U + 1 <= K when depleted.
   Seal the effective charge limit in retry evidence and validate it on
   replay. Reject unused renewals, wrap, depleted replacement allowance,
   attempt or revision exhaustion and insufficient settlement reserve.
   Never revive a terminal scheduler Step_Limit or increase ordinary
   scheduler capacity. A higher limit cannot override any other denial.
   Count the scheduler claim once and debit one extra unit once. Never
   refund. Heartbeats restore nothing.

## Durable boundary

Today coordinator completes No_Launch as Failed and mon_complete delivers
the joined refusal. Both can close the ticket. For opt-in only, commit the
rejection and park the logical ticket before that terminal delivery.
Add a distinct monitored rejected state and retry reservation transition
in runstate. Keep the original key fenced. Never synthesize Stop_Confirmed
or weaken Replace_Reserve. Only that parked state can reserve the same
ticket at the next checked attempt. Runstate stays independent of recovery.

Runstore binds a fixed-size versioned receipt to selected journal history,
engine image and previous commitment. Keep only bounded codes, counts,
limits, keys, revisions, request and content commitments and effect facts.
No prompt, raw reply, credential, grant strings or paths in new records,
reports or logs. Existing source and verified result storage stay unchanged.
Runhost verifies the pair on every open including busy cancel. Replay the
decision against reconstructed state. Reject missing, mixed, stale,
malformed or contradictory evidence. Ignore unselected orphans.

Under owner and expected stamp, preflight the successor on scratch state.
Commit reservation, intent and charge together. Use recovery.Retry with
the real Reserved key and parent on acknowledged Dispatch. Sync evidence
before append. Consume only the current process's acknowledged one-use
right. Resample ownership, cancellation, boot, clock, original deadline,
grant and revocation before issue. Equality expires. Denial issues nothing.
An interrupted reservation stays spent and blocked. An uncertain dispatch
stays unknown. Never replay an effect after a failed acknowledgement.
Check committed R before stale-head rejection for authenticated duplicates.
Identical intent returns history only. Changed intent conflicts. A new ID
cannot bypass a consumed parent. Keep both attempts visible after restart.
Settle the successor once, including a second rejection. No third attempt.

## Acceptance plan

Add `verify:prompt-admission` to mise.toml and the test aggregate. Prefer
new files within the owners above. Require all of the following.

* Run independent native tests and real debug and `-o:speed` CLI binaries.
  Compare actual fixture stdin through LF against independently encoded
  bytes. Cover quotes, backslashes, short and six-byte escapes, multibyte
  text and the handover alone crossing B. Vary B around a fixed frame by
  one in both directions. Check process markers independently of receipts.
* Process one creates and exits after rejection. Process two reopens the
  same store and explicitly repairs. Check local counts 0 then 1 and
  provider counts 1 then 2. Inspect separate status, plain resume and
  duplicate invocations for both keys, exact charges and no new starts.
  Race two callers. Cut before and after evidence sync, reserve, dispatch
  and acknowledgement. Corrupt selected bytes and substitute a valid old
  image. Assert denial without fallback.
* Exercise same body under fresh IDs, changed equal size, missing consent,
  route or effort substitution with identical legacy fingerprint, stale
  owner, revoked right, cancellation, deadline equality, truncation,
  uncertain teardown, exhausted steps with absent, equal, excessive and
  valid higher renewal, and exhausted N despite renewal. Test malformed
  grammar and typed requests. Check old stores and unsupported routes.
* Sweep allocation failures and cancellation with checked memory and
  bad frees fatal. Scan new durable bytes, diagnostics and captured logs
  for synthetic prompt, output and credential canaries including escaped
  forms. Prove the scanner detects a seeded leak. Exclude only designated
  fixture inputs, wire oracle and unchanged source storage from that scan.
* Prove from executable Lean decision equations that acceptance implies
  strict frame decrease, fit, fresh matching authority, safe parent and
  bounded post-charge with strict renewal on depletion. Prove consumption
  excludes a second acceptance. Run pinned Lean without admits or new
  axioms. Compare boundary vectors with Odin. IO provenance needs fixtures.
* Model init, rejection, retry, revoke, crash, duplicate and reopen in
  Quint. Require deterministic positive and negative witnesses. Replay
  decoded inputs through public runprogress decisions, recovery.prepare
  and production journal transitions from an external package. Compare
  reason, keys, sizes, revisions, charges, rights and launch counts after
  every step. Never seed results from expectations. Require specific
  mismatches for omitted handover, raw length, non-strict decrease,
  ignored grant, unsafe effect, budget bypass and duplicate issue mutants.
  Compile failure cannot kill a mutant. Keep minimized regressions in tests.
* Check public consumer imports and private access failures. Run pinned
  deps.py before and after. Preserve runprogress direct imports of recovery,
  runstate and flowrun only. Keep host and store out of policy and replay
  decisions. Preserve agentpolicy's provider-independent admission boundary.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP, TEMP,
data and synthetic processes. Clean only that run. Separate build, proof,
trace and log paths under lane-specific `.raven` directories. Use pinned
tools only. No live providers, secrets, user data, UI, network or services.
Missing prerequisites or incomplete logs fail the gate.

## Implementation state

Step 1 at `e5b4069` passed `verify:prompt-park`, `test:runstate` and its
limited Neon review. Step 2 is written and its gate has not passed. Its
coverage and limitations are in
[the receipt design](noko-prompt-receipt.md).

* `odin/runstate/prompt_retry.odin` parks one rejected attempt and reserves one
  successor. `proofs/PromptPark.lean`, `prompt_park.qnt`, `prompt_replay`,
  `prompt_check.py` and `tests/prompt_park/consumer` check it.

The pieces below came from earlier stages.

* `odin/adapter/claude_frame.odin` sizes the exact Claude record.
* `odin/runprogress/admission.odin` decides one repair and classifies repeats.
  `proofs/PromptAdmission.lean` mirrors its acceptance conditions.
* `odin/runhost/admission_input.odin` assembles the handover and commits the
  full grant.

The opt-in launch path now calls these. Monitored behavior without the opt-in
is unchanged. Status in order:

1. Parked rejection state and retry reservation in runstate. Its step gate and
   limited review passed.
2. Versioned receipt in runstore and the new host binding. Written, awaiting
   `verify:prompt-receipt` and independent review.
3. Opt-in CLI grammar, dispatch with measured frame bytes and repair in runhost.
   Written, not compiled or run. See
   [authorized turns](noko-prompt-authorized-turns.md).
4. Exact stop class through flowrun scalars. Written with step 3, same state.
5. Quint model, production replay and mutants for the whole route. Step 1
   covers the runstate transition only.
6. Native allocation sweeps, two-process CLI fixtures and leak canaries.

The status list above records the earlier stages. The
[assembly](noko-prompt-admission-assembly.md) has since removed the deliberate
final failure of `verify:prompt-admission` and made it depend on the park,
receipt, turns, route and stress gates. It has no claimed pass, and it cannot
pass while `verify:prompt-stress` fails on its
[outstanding observations](noko-prompt-stress.md#outstanding-observations).

### Runstate API for steps 2 and 3

* Set `Header.prompt_retry` with `monitored`. `runstore.encode_header` refuses
  it, and records `Prompt_Reject` (13) and `Prompt_Retry` (14) do not decode.
  Step 2 adds a new header version and admits them under that version only.
  Confirm both tags against concurrent branches first. Tags 10 and 11 stay
  reserved.
* Canonical slots: both records name one key and close nothing. `Prompt_Reject`
  issues nothing. `Prompt_Retry` names the parent and issues one key with the
  same ticket and a higher attempt.
* Commit both through `rs.prepare` with an event holding only `op` and `key`.
  `Prompt_Reject` needs the sole root agent attempt in Dispatched, so commit it
  in place of the terminal `Complete` after a local overflow or a joined
  refusal. Runstate does not check the rejection evidence, authority, input
  size or charge. The host and `runprogress.admit_repair` do.
* `rs.prompt_view` returns the phase, both keys and both revisions after any
  rebuild. A parked entry has phase `Rejected`. The coordinator loop handles
  only Reserved and Dispatched entries today and must end its turn on it.
* After an acknowledged `Prompt_Retry`, dispatch `record.issued[0]` in the same
  process. A rebuilt reservation must not be dispatched. `Recover` returns Idle
  for it and for a parked ticket. Runstate cannot tell which process reserved,
  so this rule belongs to the host.
* `rs.reservation_input` returns the original step input. Send the assembled
  repair bytes instead and leave the stored input unchanged.
* Cancel, deadline and `Stop` close a parked ticket as `Failure`/`Failed` with
  nothing uncertain. `Replace_Reserve` is Invalid under this header. A second
  rejection settles through `Complete`.
* `Prompt_Retry` returns Idle without three free revisions or a free attempt
  number. Progress records need further room, which the host must preflight.

## Handoff

Review the new parked transition, grant binding and separate charge ceiling
before coding. Reconcile the ceiling with existing chain validation in
the new version only. Preserve legacy codecs, proofs, gates, authority,
Claude profile, role pins and dependencies. Coordinate journal tags and
mise aggregation. Other RC3 and RC5 work, usage, service, scheduler changes,
connectors and remote recovery remain separate.

The verification node records final exits and complete log paths for

```sh
git diff --check HEAD
mise run --jobs 1 verify:prompt-admission ::: test:agentpolicy ::: verify:run-progress
```

The coordinator runs `mise run test` on integrated sources. Approval,
implementation, proofs, verification and independent final review remain open.
