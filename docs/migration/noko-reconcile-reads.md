# Confirmed session reads across wait and reconciliation

First design, pending independent read-only approval. Preserve the merged
tree, task union and proofs. [Reconciliation](noko-run-reconcile.md) and
[durable questions](noko-run-wait.md) govern writes. This change checks
what confirmed readers may publish. Reading grants zero launch, answer,
repair, retry or reconciliation rights.

## Checked invariant

For every accepted prefix, each issued serial has one current attempt and
is either live or closed exactly once. Live count equals reservations plus
open dispatches, including lost ones. A terminal leaves zero live entries.
The folded rows, ordered closures and terminal must agree with production
records. Reject a bad step permanently, including after a requested page.
Publish nothing until the complete stream and final file checks agree.

Pin historical tags 0–6 and Park, Answer_True, Answer_False at 7–9.
Reconcile = 10 and Loss = 11 require v2. Correct the stale tag text in
the reconciliation document during implementation. Keep v1 as the default
for existing fold callers. Pass the authenticated contract explicitly for
v2, independently of binding kind. Check operation bounds before exhaustive
dispatch. Validate keyed events even on terminal paths against identity,
ticket coordinates, phase and current nonzero attempt. Preserve contiguous
revisions, canonical unused slots, limits and strict serial closure order.

| Accepted production record | Required projection |
| --- | --- |
| Park then either answer | Park the sole live reservation once. Pending excludes dispatch and reissue. Consume only the matching pending key once. Neither step issues or closes. Preserve the answer across eligible reservation recovery and end the wait on closure. |
| Loss / Lost | Require an open, previously unlost dispatch, no reason, payload, issue, closure or terminal. Mark only that row lost internally. Keep it Dispatched with identical attempt, issuance count and live charge. Reject repeat loss, late progress or completion for it and recovery that recycles it. Allow independent sibling settlement or loss. |
| Reconcile / Failed | Require exactly one open dispatch, with or without explicit loss, matching the event key. No reason, payload or issue. Require terminal Failed, decisive key equal to that dispatch and empty sink. |

In `runstate/transition.odin`, `propose` calls `freeze` directly for
Reconcile. The selected receipt **must be Uncertain**, with no failure
field or output. It is the sole terminal uncertain key. Close every
remaining reservation Unlaunched and retain earlier closed siblings.
Count one failed workflow and one closure of the selected ticket. Never
invent a Complete, Failure receipt or second settlement. Check every
closure's revision, attempt and disposition, terminal identity, used count,
highest attempt and exact ordered uncertain list including zero padding.
Reject missing, additional or substituted rows and any suffix after freeze.
Keep ordinary Complete failure and success checks, legacy Ambiguous and
winning Stop/Poll records distinct. Guard preemption and final revision
exhaustion use the actual recorded winner.

## Publication and comparison

* Use `decode_binding_any` and check the embedded contract against
  `Summary.contract` on every pass. Retain exact receipt binding bytes,
  requested ID, recomputed policy, header, revision, chain and terminal
  equality, pinned descriptors and final revalidation. Reject v2 with
  model/profile binding magic, including model reopen. Keep valid v1
  model/profile paths. Never infer contract from binding magic or argv.
* Share validation across status, events and both diff sides. Feed the
  checked fold provisionally on metadata reads, including records outside
  the page. Copy borrowed fields only. Preserve session status shape.
  Emit keyed park, answer, loss and reconcile rows with serial and attempt,
  recorded outcome and terminal cause. One event per record, independent
  of closure count. Keep existing cursor and page bounds.
* Compare contract as policy and retain issuance order, occurrence and
  aligned row counts. Loss changes event history while the row remains
  Dispatched. Reconciliation changes it to Uncertain and changes terminal
  cause and decisive coordinate. Count each aligned ticket once. Include
  loss evidence in repeat-read stability checks. Identical heads compare
  equal with every row unchanged.
* Keep confirmed reads separate from guarded writer receipt publication
  and recovery. Missing or stale receipts cannot confirm a newer journal.
  Root result requires Succeeded, verified source, plan, blobs and sink,
  contract agreement on both committed replays and identical staged bytes.
  Refuse paused and failed heads without emitting bytes. Metadata folding
  cannot attest payload contents or replace production replay.

## Acceptance plan

1. In `odin/sessiondiff/reconcile_test.odin` drive production prepare,
   record_loss and reconcile_failure. Fold each accepted prefix and compare
   rows, counts, diff and terminal with the workspace and receipts. Cover
   both sibling orders, reserved and completed siblings, two unresolved
   dispatches, takeover without Loss, stop races and late replies. Mutate
   one field at a time, including key, outcome, reason, counts, closure,
   decisive key, uncertain list, sink and head. Require poisoned reads.
2. In runhost tests exercise CLI-owned procedures and actual committed
   fixtures. Pin v1 parked, both answers, recovery, Ambiguous and successful
   export. Pin tag numbers, unknown and mixed versions, equal logical
   headers with different framing, forbidden binding kinds, damaged seals,
   receipt mismatch and corrupt tails beyond page bounds. Require refusal
   with no partial publication. Preserve all existing assertions.
3. Extend `tests/run_reconcile/check.py` in both existing modes with the
   offline fixture. Run real `--pause-uncertain` through live loss and
   crash recovery. Check workflow pending evidence and confirmed session
   reads at matching receipt heads. Reconcile once using reported evidence.
   Assert one revision advance, Failed, no output, status success, equal
   self-diff and concatenated single-record pages matching the full stream
   through the empty final page. Assert explicit result refusal and empty
   stdout before and after reconciliation. Require receipt existence and
   byte-identical writer repair, stable repeated reads and resume, zero
   launches before spawn or exactly one after effect, never a duplicate.
   Compare exact exported bytes on healthy v1 and v2 success controls.
4. Stay within the supplied file allowlist. Verification owns the reviewed
   tree and task checks, whitespace check and five pinned compiler checks
   for CLI, reconciliation replay, diff replay, operator consumer and
   runhost. Require exit status and complete log path for each. Leave full
   CLI acceptance, proofs, mutants, compatibility and independent final
   review to follow-up integration. Compiler success alone leaves these open.
