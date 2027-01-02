# RC7 durable Review Skip

First design only. All checks are pending. Independent read-only design
review must explicitly approve this contract before implementation.
Keep [RC7](recovery-cases.md#rc7-review-requests-changes-during-unattended-execution)
and the [persistence contract](noko-review-persist.md) open beyond this slice.

## Representable decision

`flowplan/local.review_shape_valid` admits a literal and four distinct roles.
Review branches to Accept on pass and Repair on rejection, in that order.
`flowrun.review_settle` has no Skip verdict. `runhost.review_input` needs
the prior successful receipt and real findings for Repair. There is no
safe third edge. Keep the plan, worker wire and scheduler unchanged.

`reviewpersist.conv_skip` already increments visits and calls the shared
limit decision. Its below-limit result `Repair` means continue here.
It grants no routing authority. The old persistence replay calls this
kernel directly. It cannot demonstrate a committed Skip.

Define Skip as one operator decision at a clean, verified Review boundary.
Leave Review due on the same content. Return control immediately. Only a
separate authorized invocation can run work. Never synthesize a rejection,
finding, worker result, approval, Accept or sink.

## Operator contract

Extend only Darwin `workflow review-run --store` in
`odin/planhost/cli/review_persist_darwin.odin`. After the verifier contract
and before the unchanged role suffix allow exactly one of these forms
in addition to existing usage.

    [--resume] --pause-at-review
    --resume --skip-review HEAD

The existing drive loop normally reserves immediately. Pause makes the
boundary reachable without a crash. Under the normal explicit launch
grant, stop before reserving the first clean Review, including one already
due. Run only the usual authorized prefix to reach it. Never drive through a
review to find another one. A resumed pending Repair can reach the next
pause after Verify. Pause adds no journal operation. Create uses the same
stop point as resume.

`--resume --pause-at-review` first checks the reopened head under the owner
lock and before `review_reopen`. Refuse a terminal head, including an
accepted run. Refuse any active Review reservation or dispatch and any
pending Accept. Report the existing `denied` error, exit 1 and print no
summary. This refusal claims nothing, repairs no receipt, starts nothing and
leaves the journal unchanged. An eligible head follows the normal claim and
recovery rules. If those rules or the prefix reach a terminal stop, report
it with exit 1 and never report paused.

HEAD is the exact 64 lowercase hex digits of the selected journal chain
digest from the pause or previous open Skip summary. Reject zero. This
is a freshness check. Authority comes from the trusted local operator,
the explicit action, fresh existing grant and exclusive bound session.
Keep the complete suffix and all resume restrictions. No default head,
wildcard, implicit create, bare `--skip`, duplicate or mixed actions.
No plan field, worker frame, prose, environment or hook can request Skip.
Keep legacy, ordinary resume and default durable behavior unchanged.

Use a closed action in `runhost.Review_Request` with zero for normal drive.
Keep the existing definition rule in `review_request_valid`. When
`req.resume` is true, as in `--resume --pause-at-review` and
`--resume --skip-review HEAD`, require a nonzero `definition` from the
admitted plan file. Create with `--pause-at-review` keeps `definition` zero
because `review_create_run` seals its own snapshot. Skip without resume is
usage. Only Skip carries a nonzero head. Both resume actions validate the
admitted plan bytes and projection, ordered roles, contract and pins, policy,
driver, workspace identity and lease as for durable resume. For Skip, after
`review_open` under the owner lock compare HEAD to the **pre-claim** stamp
digest.
Reject mismatches, terminal heads and any active reservation or dispatch
before claiming for Skip. Never report an existing success as Skip success.
Bind the request to that run, revision, claim and verified content.
Use `review_reopen` once. Require exactly the next claim and revision,
idle recovery and the same eligible content. Never retarget across a
changed head. Recheck lease, grant and trusted tree immediately before
advance. Branch out before `review_drive`. Skip starts zero workers and
zero verifier commands, including on refusal and recovery.

For new actions only, extend the bounded committed summary with action
outcome and fresh HEAD when eligible. Show run, revision, claim, content,
used, visits, streak, proof flags, pending role, cause and stop.
Distinguish paused, skipped and cap. Open results have pending Review,
no stop and accepted and approved false. Cap has failed cause, cap stop,
null pending and a replan indication only. Exit 1 for all these outcomes
and operational refusals. Use bounded errors without a success summary
on refusal or uncertainty. Usage exits 2 before effects. Preserve 0 for
actual acceptance only. Output loss never rolls back a commit.

## Decision and storage

* In `odin/runstate/review.odin` append `Review_Op.Skip = 9`. Use
  `review_prepare` with exact identity and expected journal revision.
  Require the current durable claim and content in the event and the
  matching nonzero verified tree and proof in evidence. Zero every other
  command field, including key, outcome, reason, verdict, output, input
  and both finding fields. Reject any contradiction before mutation.
* Require a valid admitted binding, live session, bound pending Review,
  no ticket in flight, no wave, no active or uncertain work and scheduler
  ready at the bound Review step. Require current Verify receipt and
  matching serial, revision and tree. Forbid approval, acceptance, stop,
  invalid counters or already reached limits. Content zero is valid.
  Keep cancellation, lost clock, deadline equality and revision exhaustion
  priority. A superseding stop records no Skip. Check increments for overflow.
* On scratch call `conv_skip` exactly once. For visits v below 4 and
  streak s below 2 the result is (v + 1, s). Preserve previous presence,
  digest and canonical finding reference, input, proof, content, scheduler
  usage, attempts, receipts and deadline. Issue and close nothing.
  At 4 freeze once with Failed and Cap and empty sink. Otherwise remain
  open. Reject impossible kernel results. No step debit or refund.
  The next real reserve still enforces the step limit.
* Keep `conv_reject` and `conv_pass` unchanged. Equal canonical sets
  extend the streak across Skip, repair, verification and restart.
  Changed sets start at one. Pass clears previous and streak only for
  convergence and retains visits. Evaluate cap before repeat at equality.
  Only a genuine matching Accept can publish after explicit pass.
* In `odin/runstore/review_codec.odin` pin tag 9 and retain tags 0 through
  8, widths, offsets, magic, versions, seals and all earlier bytes.
  Use existing event and evidence slots. Reject unknown tags and
  noncanonical combinations. No payload or side file. Replay through
  `review_rebuild` and the same checked decision. Compare every derived
  field including issued, closed, counts, flags, stop and terminal.
  Validate predecessor chain and existing blobs. Reject a transplanted,
  duplicated or altered frame even when structurally well formed.
* In `odin/runhost/review.odin` use normal advance, stamp-checked append,
  selection, acknowledgment and receipt repair. Swap only on definite
  commit. Report Skip only if that operation committed. Denial changes
  no visit. A prior claim or independent safety stop may stand. Tree
  change uses Invalidate and clears both proofs. Unreadable scope fails
  closed. An unknown commit requires resolution against the selected
  journal. Never retry automatically. After lost output or a claim-only
  crash, pause again to inspect current counts and obtain a fresh head.
  Terminal reopen stays observational.

Borrow argv, hooks, plan and lease only through the call. Copy the fixed
digest by value. Keep head and scratch disjoint. On all exits join any
prefix work, wipe buffers, free caller-allocator storage and release the
owner, plan and lease. Assume cooperating local writers and trusted
executables. Chain checks do not authenticate a hostile store rewrite.

## Required evidence

Use `tests/review_skip` for the external consumer, proofs, model, replay
and fixtures. Exercise real private Darwin journals across processes.
Run shipped CLI binaries in debug and `-o:speed`. Compare exit, output,
stored state, exact claim and revision deltas and child effect logs.
Normalize only independently checked variable identities and digests.

1. Create with a zero definition and pause after Verify with used 1 and
   counts (0,0). Run `--resume --pause-at-review` on an accepted terminal
   run, an active Review and a pending Accept. Each exits 1 with no summary
   and unchanged journal and receipt bytes. Skip to
   (1,0) with one claim and one Skip. Reopen and compare every field.
   Reuse the old HEAD and race two owners. At most one Skip commits.
   Four distinct authorized skips end at (4,0) with used 1. A fifth
   fails. No launch, publication or accepting receipt on any skip.
2. Use real joined Reject, Repair and fresh Verify between Review
   boundaries. Use a private process fixture to stop after rejection
   before Repair. Reject set A containing two distinct tuples, skip,
   restart and reject A reversed with duplicates. Expect (1,1), (2,1),
   (3,2) and Repeat. Change one tuple to B for (3,1) instead.
   Reject A, skip, reject B, reject reordered B gives (4,2) and only
   Cap. Check retained diagnostics. Reject A, skip, then pass gives
   (2,0) with no previous set. Inspect before Accept and require one
   genuine Accept for success. Test green rejection and failed Verify
   with forged approval. Edit after pause, Skip and approval separately.
   Require invalidation before further work or publication.
3. Exercise wrong role, unbound or ambiguous shape, foreign identity,
   changed plan, contract or pin, stale claim, revision, proof and tree,
   missing authority, conflicting fields, fake wire Skip, cancellation,
   exact deadline, lost clock, exact budget and one short. Check invalid
   commands leave the original head untouched. Include old byte goldens,
   mixed histories, bad tags, truncated records, re-sealed inconsistent
   decisions and damaged references.
4. Kill and reap fixture processes at deterministic barriers after claim,
   before selection and after durable selection before acknowledgment
   or output. Reopen in a fresh process. Compare zero or one new visit
   respectively, including cap. Inject append, sync, output and allocation
   failures. Check resolution, no double consumption and no leaked owners
   with checked allocators and bad memory fatal in both modes. Keep
   barriers outside shipped code.
5. Prove a runnable Lean theorem by induction over reachable histories
   with claim, Skip, rejection, repair, verification, pass, invalidation,
   refusal, crash recovery and Accept. Relate visits to committed skips
   plus rejections and streak to the equal suffix of rejections since
   pass with skips erased. Derive Skip preservation, cap priority and
   impossibility of Skip publication. Require current proof and approval
   for any sink. Audit axioms, forbid admits and new axioms. A scratch
   streak-reset mutation must fail the theorem, then restored proof
   must pass. This covers abstract decisions only.
6. Check independent Quint invariants with the Rust backend, fixed seeds
   and deterministic witnesses for the cases above including competing
   claims, stale retries, equality and crash cuts. Record init and every
   operation and input. Replay decoded inputs through public production
   prepare, append and reopen decisions. Compare status, selected head,
   counters, prior set, claims, proof flags, pending, effects and terminal
   at each step. Never inject expected state or call the kernel as replay.
   Require named witnesses to kill compiling scratch mutants that omit
   the debit, extend or clear streak, forget previous, compare ordered
   findings, invert cap priority, admit stale claims, approve Skip or
   lose a visit on reopen. Check pristine and restored runs. Retain seeds
   and traces. Minimize genuine failures under tests.
7. Check public imports with the package dependency helper and external
   positive and private-name negative probes. Require runstate to use
   flowrun and reviewpersist without store, host or CLI. Require store
   to use state, host to use store and state, and CLI to use host.
   `flowrun` reaches pure `odin/planhost` transitively, so the runstate,
   runstore and runhost closures may contain that one planhost package.
   Follow `odin/planhost/tests/review_persist_deps.py` and
   `odin/runhost/check.py`. In those closures forbid `odin/planhost/cli`,
   every other planhost subpackage, `odin/cmd`, `vendor/raven` and test
   packages. Refuse every direct planhost import in them except the existing
   reviewed `odin/runhost/admit.odin` import of `../planhost`. So
   `odin/runhost/review.odin`, runstore and runstate import no planhost.
   Keep Raven and fixtures out of production.

## Integration handoff

After approval add `verify:review-skip` to `mise.toml` and the test
aggregate. Preserve all existing gates and proof contracts. Use pinned
mise tools only. Missing prerequisites, witnesses or complete logs fail
closed. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing
HOME. Use `mktemp -d "$root/run.XXXXXXXX"` per run. Set TMPDIR, TMP and
TEMP there. Isolate synthetic HOME, workspace, store and fixture data.
Clean only that run. Separate builds, traces and complete logs under
`.raven`. No live providers, secrets, personal files, network, services
or interactive UI.

Verification owns these foreground commands once and records each final
exit status and complete log path.

    git diff --check HEAD
    mise run --jobs 1 verify:review-skip ::: verify:review-persist

The coordinator runs `mise run test` on integrated sources. Keep per-gate
design and implementation routing, reviewed replanning, service controls
and automated publication pending elsewhere. No dependency, gitlink,
other command or runtime service changes.
