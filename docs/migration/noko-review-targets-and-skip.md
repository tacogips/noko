# RC7 joint review continuation

First design at 25db1a45 with targets bca1b25 and Skip c33bf2d. Independent
read-only Gemini 4 Neon approval is pending and required before implementation.
Keep the [target](noko-review-finding-targets.md), [Skip](noko-durable-review-skip.md)
and [persistence](noko-review-persist.md) contracts and their gates in force.

## One selected history

For every selected journal prefix, fresh replay must reproduce the live
decision, including the following three distinct bindings.

* **Initial target** I is sealed at creation. Absence means legacy v1 for
  life. Otherwise I is design or implementation in v2. Every resume,
  including pause, Skip and terminal observation, must supply exactly I.
* **Current target** G starts at I. Only a committed rejection changes G,
  to the unanimous finding destination T. Replay derives G from the journal.
  The caller cannot select it. Legacy stays single-history. Never retry a
  failed typed parse, open, proof or dispatch as legacy.
* **HEAD** is the selected chain digest before claim under the exclusive
  owner lock. It covers the run and exact prefix, including claims even
  when content and G are unchanged. Only Skip takes HEAD, exactly 64
  lowercase hex digits, nonzero. It conveys freshness alone.

Darwin accepts this durable prefix followed by the existing shared suffix.

    noko workflow review-run --store ROOT --run-id ID --verifier-contract PATH
      [--review-target design|implementation]
      ( [--resume] [--pause-at-review] | --resume --skip-review HEAD )
      --verify ID --review ID --repair ID --accept ID --authorize-launch
      --review-driver ABS --workdir ABS --home ABS [--max-steps N] [--deadline-ms MS] FILE

Preserve review_suffix ordering rules, distinct bound roles and final FILE.
Limits are create-only. No input pins, bare skip, missing values, repeated,
mixed or displaced options. Usage exits 2 before effects. Require the
existing typed launch grant, admitted shape and live driver lease. Create
seals its snapshot with zero request definition. CLI resumes hash the exact
admitted bytes. Check projection, ordered steps, contract, policy, grant,
workspace, driver identity, pins, run and I before claim. Verify the selected
header, frames, seals, predecessors, receipt keys and referenced blobs by
canonical decoding and rebuild. Reject version mixing and inconsistent
derived fields. Pre-claim refusals exit 1 without summary or journal or
receipt changes. No refusal or Skip starts a driver or verifier command.

Each successful typed role must echo its single leading `noko-target-2 G`
and match the issued role, run, step, ticket, attempt, claim, content and
input. Require current G verification over the same tree and ordered command
evidence for Review. Only rejection carries findings. Validate all 1–64
records before deduplication, bind T and full canonical tuple bytes to the
digest and originating receipt. Clear both proof rights. Repair only T with
that exact `noko-findings-2 T HEX` set, advance content once, then Verify
anew. Reject missing, foreign, mixed or contradictory evidence. Malformed
joined work retains its charge and fails without a visit or successor work.
Preserve legacy wire, `noko-findings-1`, storage and summaries byte for byte.

For each gate, visits equal committed rejections **to** it plus committed
Skips **at** it. Streak is the equal canonical rejection suffix since its
last pass, ignoring Skips and other gates. Pass clears only that gate's
previous set and streak. At four visits stop for Cap before testing streak
two for Repeat. Only explicit pass and genuine matching Accept on the
current verified revision can publish once to the local sink.

## Boundary and commit

Pause runs only the authorized prefix to the first clean Review, before
reserve. It adds no event. On resume refuse terminal, active Review or
pending Accept before claim. Pending Repair may finish and Verify first.
Skip requires exact HEAD and a live, bound, ready Review with no active
ticket, wave, uncertainty, approval, stop or reached limit. Require the
successful Verify receipt, serial, G, content (including zero), tree and
proof. Claim once, require idle recovery and exactly claim +1 and journal
revision +1 with identical G and verified content. Recheck lease, grant,
tree and eligibility before stamp-checked append. Never enter the drive loop.

Tag 9 carries current claim and content with only tree and proof in evidence.
The typed frame retains G in the active slot, with no answering gate or
destination. No payload, receipt, finding, ticket or verdict. Apply conv_skip
once on scratch to G alone. Preserve streak, prior bytes and origin, other
history, proofs, content, usage, attempts and deadline. Below cap leave
Review due. At cap freeze Failed once with no pending role or publication.
Swap only on definite commit. A successful action totals +1 claim and +2
journal revisions. Cancellation, clock loss, deadline, exhaustion or tree
invalidation may supersede Skip without a visit. A prior claim may stand.
Resolve uncertain selection by reopening, never auto-retry. Dispatched work
without a committed receipt stays uncertain and cannot be resent.

## Integration checks and acceptance

Source inspection found that runstate eligibility and debit and runhost
boundary and commit detection use global conv counters while review_seal
and the view read G. Keep the global claim and zero typed global counters.
Use the same active history throughout. The CLI also appends replan twice
on typed actions. Emit each JSON key once. Reuse existing limits and checked
selectors, guard nil, bounds and increments. Limit fixes to demonstrated
conflicts in those two review.odin files, CLI review_persist_darwin.odin
and runstore review_codec.odin. Keep existing tags, layouts and semantics.

After approval append only `verify:review-joint` and its test dependency
in mise.toml. Add a Python process suite under tests/review_joint using
odin/planhost/tests/review_targets.py and tests/review_skip/process.py
fixtures unchanged. Run real debug and speed Noko with trusted hooks,
existing Miko transport and signed or journal verification. Use the existing
private persist harness only for controlled cuts. No new driver or endpoint.
Use runhost or runstate review_joint* tests only for otherwise unreachable
guards. Require the following observations in both modes.

1. Pause after Verify for each I and absence. Check used 1, (0,0), verified
   Review. Skip, reopen, pause again and reject the prior head. Race one
   HEAD with two owners. Require one debit. Four fresh Skips give (4,0)
   with used 1. Reject a fifth. Ordinary terminal reopens reproduce the stop.
2. Mirror both redirects. Cut after rejection of A+B to T, resume with I
   and pause after Repair(T) and Verify(T). Check exact decoded tuples,
   G=T and (1,1). Refuse T as initial. Skip to (2,1), reopen and reject
   B+A+A to T for (3,2) Repeat. Change one tuple for (3,1) instead.
   Interleave a rejection to I and check both histories independently.
   Exercise (4,2) Cap priority and a separate pass after Skip for (2,0),
   one Accept and observational reopens. Include legacy continuation.
3. Exercise malformed grammar, absent authority, target omission, substitution
   or addition to legacy, foreign and stale heads, changed identity, edited
   tree, invalid echoes, mismatched sets and damaged references. Distinguish
   preflight denial from post-launch failure and committed invalidation.
   Cut after claim and after selection before output. Recover zero and one
   visits respectively. Reopen twice after an uncommitted driver effect.
4. Compare exit, stderr, duplicate-rejecting JSON, actual journal and receipt
   bytes, selected digest, claims, revisions, role starts, verifier logs and
   sink effects across fresh processes. Check identities before normalization.
   Paused, skipped and cap exit 1, unapproved and unaccepted. Only open
   actions return a fresh head. Cap requests replan with null head. Only
   acceptance exits 0. Reap children and check ownership release.

Use pinned mise, private Raven runs and AGENTS temp isolation with synthetic
child HOME only. No credentials, personal files, network or external services.
Verification owns the foreground scope and whitespace checks, Odin vet and
joint, targets, skip and persist gates. Record final statuses and complete
log paths. Missing evidence leaves acceptance open. Preserve checked memory,
faults, dependency probes, Lean induction and axiom audits, deterministic
Quint witnesses and seeds, input-only production replay at every step,
compiling mutant divergence and restored runs. Separate proofs do not prove
the combined process or storage behavior. All execution and independent
final review remain pending. Replanning and service rollout remain deferred.
