# RC7 review targets

First design only. Independent read-only design review must explicitly
approve this plan before implementation. All checks are pending.
Apply [RC7](recovery-cases.md#rc7-review-requests-changes-during-unattended-execution)
and retain the [durable review contract](noko-review-persist.md).

## Public contract

Today `Finding` has four fields. `review_prepare` updates one `conv`.
`review_input` sends the last set as `noko-findings-1` to one Repair role.
Two equal defects in different gates can therefore stop the run early.
An intervening different gate can also hide a real repeat.

Propose one durable prefix option `--review-target design|implementation`
after the verifier contract path and before optional `--resume`. It selects
the initial gate and typed format. Bind both at creation. Require the same
selection on resume even after a gate change. Reject duplicate, unknown or
misplaced options as usage before effects. Reject a binding mismatch before
claim or launch. Keep the four role IDs, fixed edges and one scheduler.

* Without the option use the existing single-gate format and route only.
  Read and resume old headers, frames, seals, payloads and sets byte for
  byte. Keep `finding RULE LOCATION SEVERITY DEFECT`, ignored prose and
  the old repair input. Never infer a design target from legacy text.
  Reject typed finding records in legacy mode. Never upgrade a journal in place.
* Typed requests carry a first line `noko-target-2 GATE` before the existing
  seed or repair body. Use exactly `design` or `implementation`. Require
  the same first line once in each successful role reply, including a
  rejection. It identifies the answering gate. Keep the outer role frame,
  verdict, identity and size limits. Check capacity before dispatch.
* A typed rejection contains 1 to 64 lines
  `finding TARGET RULE LOCATION SEVERITY DEFECT` with single spaces.
  TARGET names the repair destination. All lines must agree before deduplication.
  A rejection may redirect work. It never approves either gate. No other
  verdict may carry findings. Reject missing, malformed, duplicate headers,
  wrong echoes, mixed formats, unknown tags and contradictory evidence.
  Ignore ordinary prose. Never select a route from prose or a path.
* Use a closed target enum with an invalid zero in the typed API. Keep
  legacy decoding explicit. Preserve rule, relative location, severity and
  defect validation and bounds. Keep low, medium, high and critical distinct.
  Every valid rejection blocks. Sort and deduplicate the existing encoded
  tuples bytewise within one target. Bind the target and length-prefixed set
  under a new digest domain. Keep the exact bytes and originating receipt
  reference per gate. Validate both on read. Compare full canonical bytes.

## Transition contract

Hold one active gate and two initially empty histories. Each history owns
visits, streak and previous set. Generation, step budget, deadline, content
revision and terminal status remain run-wide. Never fork claim authority.

| Committed event | Required effect |
| --- | --- |
| Verify passes for G | Bind ordered successful command evidence to G and the current snapshot. Issue Review for G only. |
| Review for G rejects to T | Require G's current verification. Clear both proof rights. Select T and update only history T. |
| Repair for T returns Repaired | Require the pending T and its exact set. Advance content once. Require fresh Verify then Review for T. |
| Review for G passes | Require G's current verification. Clear only G's previous set and streak. Preserve visits. Bind approval to G and that verification receipt. |
| Accept for G | Consume once with current matching proofs for active G. Publish only the existing local sink. Grant no approval for another gate. |

On rejection increment T's visits once. Set streak to one for a first or
changed set. Increment it once for equality. Replace T's previous set.
At four visits stop for cap, else at streak two stop for repeat, else issue
only Repair for T. Emit one stop with target, counters, diagnostics and
replan request. Never fund another start after stop. Repair, Verify, claim,
recovery and events for the other gate preserve the history. Keep the
existing skip operation untouched.

Bind the active gate to dispatch, input digest, receipt, tree and proof
identity alongside existing run, role, ticket, attempt, generation, revision,
plan, pins and contract checks. Keep the raw workspace comparison stable
across a redirect. Recompute the gate binding for the next verification.
A tree change invalidates proof rights. A green command cannot override a
rejection. A failed command cannot support approval.

## Ownership and failure

Use new target files beside existing owners. Limit shared edits to type,
dispatch, codec and task hooks.

* `odin/reviewpersist` owns typed findings, canonical validation and the
  pure paired history transition. Reuse the fixed convergence rules.
  `runstate` owns pending target, proof guards and atomic prepare and
  rebuild over the existing flowrun gate. Keep IO and Raven out of both.
* `runstore` gives typed images distinct versioned header, frame, evidence
  and seal encodings. Chain the initial gate, answering gate and rejection
  destination. Check canonical re-encoding, bounds, receipt keys, set tags,
  hashes and references. Rebuild both histories from committed events.
  Reject mixed versions, missing blobs and inconsistent transitions.
* `planhost/cli` parses the durable option and trusted replies.
  `runhost.review_execute` carries the committed target through the leased
  driver. On Repair load only T's referenced set and send
  `noko-findings-2 T HEX` below the target line. The trusted driver must
  dispatch design exclusively to its design handler and implementation
  exclusively to its implementation handler. No default handler. Require
  matching completion before advancement. This assumes a cooperating local
  driver. An echo cannot attest what an untrusted child did.
* Borrow reply slices through decoding and job input through join. Copy
  retained bytes with the caller allocator. Check sizes and increments.
  Wipe and free buffers, reap children and release lease and owner on all exits.

Validate the complete batch before staging. Commit receipt, evidence,
history and successor together at the expected head. Swap only on definite
commit. Invalid commands and stale or duplicate replies change nothing.
Malformed joined work follows existing failure retirement without a visit,
repair or approval. Preserve charges. Resolve ambiguous writes by reopen.
Claim once before nonterminal recovery. Freeze dispatched work without a
committed receipt as uncertain. Never resend it. Terminal reopen observes only.

## Acceptance and proof plan

1. Run real `noko workflow review-run --store` binaries in debug and
   `-o:speed` with production hooks and private fake workers. Record decoded
   requests, distinct handler effects, starts, verifier executions, committed
   receipts and sink count independently. Compare modes. Exercise both initial
   gates, both redirects and same-gate repairs through fresh verification,
   explicit pass and one Accept. Require zero wrong-handler starts.
2. Reject design A+B, implementation A+B, then design B+A+A after restart.
   Expect visits and streaks (2,2) and (1,1) respectively and one design
   repeat. Mirror the gates. Change only severity, rule, location or defect
   and require streak one. Interleave another gate with A,B,C,C in one
   gate and require cap alone. Check pass isolation and exact budget versus
   one short. Compare both histories with uninterrupted execution.
3. Reap at barriers after rejection, repair, fresh Verify and approval.
   Resume in fresh processes. Kill after worker effect before commit and
   require zero relaunches on two resumes. Exercise stale claims, duplicate
   replies, wrong gate proofs at identical revision, edited trees, failed
   commands, missing evidence, mixed batches with a bad final line, corrupt
   references, append and allocation faults. Assert no partial mutation or
   forbidden publication. Check legacy byte goldens and actual legacy resume.
4. Run checked allocator tests with bad memory fatal in both modes.
   Use the package dependency helper and external positive and private-name
   negative probes. Require store to state and CLI to host imports. Forbid
   host to CLI, state to host or store, and production to replay imports.
5. Add a runnable Lean proof beside `ReviewPersist.lean`. Induct over
   reachable events including redirect, invalid input and reopen. Prove
   each history equals the fold of its projected events, the other history
   is unchanged on a local update, and acceptance requires same-gate proofs.
   Audit axioms. Allow no admits or new axioms. Remove the gate guard in
   scratch and require the relevant theorem to fail. Recheck pristine proof.
   This covers abstract transitions only.
6. Check independent Quint with the Rust backend. Record init and every
   operation and input. Generate deterministic witnesses for the cases above
   and seeded traces. Replay inputs only through public production canonical
   sets, prepare and rebuild from a separate Odin consumer. Compare status,
   route, both sets and counters, proof owners, revision, charges and stop
   at init and every step. Require compiling scratch mutants for shared
   history, swapped routing, ordered equality, restart reset, repeat before
   cap and foreign approval to diverge on named witnesses. Require pristine
   and restored replay to agree. Retain seeds and minimize real failures
   under tests.

## Integration

Register `verify:review-targets` in `mise.toml` and the test aggregate.
Keep existing gates intact. Use pinned tools and fail closed on missing
prerequisites. Resolve `root=$(python3 -B scripts/odin_paths.py)` before
changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME,
TMPDIR, TMP, TEMP and separate synthetic work, store and fixture paths.
Clean only that run. Separate builds, traces and complete logs under
`.raven`. Use no live providers, secrets, personal data, user workspaces,
network, external services or interactive UI.

The verification node runs once in the foreground. Record each final exit
status and complete log path. Incomplete evidence leaves the gate open.

    git diff --check HEAD
    mise run --jobs 1 verify:review-targets ::: verify:review-persist

The coordinator runs `mise run test` on integrated sources. Keep dependency
gitlinks, provider grammar, unrelated protocol, auth and release gates intact.
RC7 skip dispatch, operator listing, reviewed plan replacement, dependent
test invalidation on replacement, rerun lineage and service rollout remain
outside this change. A cap grants no plan admission authority.
