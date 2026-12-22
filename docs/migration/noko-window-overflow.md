# Durable window overflow

Proposed supplement to [the durable window contract](noko-window-durable.md).
Pending independent Neon review and explicit approval. No proof changes.

## Invariant

For a confirmed prefix and a valid dispatched worker reply, live prepare,
append validation and reopen must derive the same record, receipts, cursor
and terminal state. A successful agent reply can fail settlement. Today
`window_complete` discards its ref on overflow, while
`window_journal_advance`, `journal_payload` and `replay_stream_read`
expect a single closure with usable bytes. The bridge test supplies bytes
directly and cannot establish durable replay.

Keep the original Complete/Success event so replay must validate the reply.
Use the decisive Failure receipt's existing output field as **input evidence**
only in the case below. Changing the event to Failed would erase the size
decision. A stop flag or length alone cannot authenticate the bytes. A
Success receipt would incorrectly count a dropped worker as committed.
No new field, tag, side file or alternate replay path is needed.

## Checked transition

1. **Runstate** keeps all priority, identity, attempt, slot, budget and
   dispatch checks. For valid worker text compute the ref from raw bytes
   and settle with the actual escaped length through the existing kernel.
   Only a running worker settlement that stops with `Window_Stop.Limit`
   may take this branch. Fail the scheduler and close the decisive ticket
   as Failure/Failed. Supply that ref to `close_entry` only for an Agent.
   Pure workers still recompute from the plan and view with zero failure
   ref. Preserve the kernel stop through freeze, terminal Failed, decisive
   key, prior successes and charges. Drop the failed index and remaining
   live indices. No cache entry for them, sink, route, join, refill or
   later success. Only Success receipts supply consumable results.
2. **Runstore** retains NOKOWIN1 binding and dedicated journal version 3.
   Factor a bounded structural check in the window image owner. Gate the
   sole exception to the zero non-success ref rule on Window mode and
   an already pinned worker in the exact wave below N. Require Complete/
   Success, no issue or route, terminal Failed with empty sink and decisive
   key equal to the event key. Among one or two serial-ordered closures
   require exactly one matching ticket and attempt at this revision with
   Failure/Failed, size 1..4096 and nonzero hash. Never assume slot zero.
   A second closure requires capacity two and a distinct sibling worker
   of the same wave, zero ref and no failure cause. Reserved closes
   Unlaunched with no uncertainty. Dispatched closes Uncertain with its
   exact key as the sole uncertain entry. No sibling implies no uncertainty.
   Keep all ordinary key, revision, count, unused-field, terminal, digest
   and version checks. Raw receipt and body readers only unpack fields.
   Normal canonical validation must still reject every failure ref.
3. **Runhost and stream** use the same decisive evidence selection for
   the prepared record, append readback and Window replay. Require the
   immutable plan's Agent kind and retain the ordinary single matching
   Success path unchanged. Stage the exact command bytes under the event
   key and selected ref before append. Keep the post-sync priority sample.
   If cancellation wins, append the newly prepared stop alone. An orphan
   blob gives no rights. Preserve stream cancellation and reader errors.
   Both validation paths must read the private blob through the existing
   checked reader, verify exact size and EOF, hash and valid text, and
   pass those bytes to the existing fold. No fallback to empty data.
4. **Semantic acceptance** requires `window_apply_record` to reproduce
   the entire record from the prior prefix, plan, view and validated bytes.
   Structural eligibility cannot prove Agent kind, sibling phase or excess.
   Reject even correctly hashed evidence if settlement fits. Preserve
   owner, stamp and chain fences, scratch isolation, acknowledged swap,
   confirmed head receipt and repair rules. Reopen mints no start right.
   Keep existing cancellation, revocation and physical drain ownership.

## Acceptance plan

Use offline synthetic private stores. Add tests prefixed `window_journal_`
in `odin/runhost/window_journal_test.odin` through real create, reserve,
dispatch, advance, publication, release and fresh reopen. Compare confirmed
revision and digest, receipts, cursor, cache, terminal and sink before and
after. Require no recovery write, reissue or late completion after terminal.

- Eight 4096-byte workers with six-byte escapes give
  `2 + 8 × (2 + 4096 × 6) + 7 = 196633`. Verify exact ordered sink bytes
  after the real join. With N=9 a nonempty ninth reply instead leaves
  eight committed, one dropped, ten serials used, Limit and decisive
  Failure/Failed with exact evidence, no join and empty sink.
- At N=10 and capacity two leave another worker outstanding. Exercise
  both receipt positions, including a later decisive serial, and both
  sibling phases. Check two dropped, zero live, eleven serials used and
  exact uncertainty. Inject cancellation after staging and verify the
  winning stop on reopen without consuming orphan evidence.
- Independently remove, replace at equal size, truncate and extend the
  decisive blob. Require failed reopen without exposed head. Restore
  and reopen. Reject a forged failure against a fitting prefix even
  with matching valid bytes and ref in append and rebuild.
- Add bridge and store controls for pure overflow, ordinary failure,
  wrong key/attempt, source or join, duplicate or misplaced evidence,
  invalid size/hash, wrong sibling or uncertainty and forged terminal.
  Exercise canonical records and rehashed frames. Use legacy-valid
  indices and counts to isolate rejection of the failure ref in normal
  mode. Preserve old byte fixtures and all existing tests.

Implementation stays within the assigned bridge, image, stream, journal
and test files. No driver, admission, binding, CLI or toolchain changes.
Separate verification must record actual test names and counts including
new cases, complete logs and exit statuses. The fixed focused lists alone
do not exercise new procedures. No checks or acceptance claimed here.
