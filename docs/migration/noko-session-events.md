# R2-F2 committed session events

First design. Implementation waits for explicit independent design approval.
This covers local history only. Keep status, root routing, GraphQL, scheduler,
catalog admission, dependencies and existing proof contracts intact. Root
result, suspension, diff and rerun remain separate.

## Contract

`noko session events ID --store ROOT [--after N] [--limit N]`

Use this order. Require the status root spelling and canonical positive u64
ID. Parse unsigned ASCII decimals with checked arithmetic. Reject signs,
leading zeroes except zero itself, missing values, duplicates and extra args.
Default after to 0 and limit to 32. Accept after from 0 through
`runstate.MAX_REVISION` (4096) and limit from 1 through 64. Reject invalid
arguments before opening anything.

For a confirmed head H, revision 1 is the header. It has no event.
Let B be max(1, after). Reject after greater than H as an unavailable
continuation. Return exactly min(limit, H − B) consecutive summaries
starting at B + 1. Set nextAfter to the last returned revision or the input
after for an empty page. Set hasMore exactly when B + count < H.
Header-only and at-head reads succeed empty. A full final page has no more.
For H = 5 and limit 2 the pages contain [2, 3], [4, 5], then [].
Each call confirms its own head. A later append can extend the sequence.
A numeric cursor cannot authenticate lineage across store replacement.

Emit one newline-terminated JSON object with exactly `sessionId`, `headRevision`,
`nextAfter`, `hasMore` and `events`. Use decimal strings for integers and a
boolean for hasMore. Each row has `revision`, `kind`, `serial`, `attempt`,
`outcome` and `cause`. Use fixed lower snake case names from runstate
Operation, Complete outcome and terminal cause. Use null for absent values.
Only Dispatch, Progress, Complete, Park, Answer_True, Answer_False, Reconcile
and Loss carry event ticket serial and attempt. They name one ticket in the
record key. See [reconciled reads](noko-reconcile-reads.md).
Keep one row per record including Reserve, Stop, Poll and Recover. Never
merge by ticket. The durable key includes identity, full ticket and attempt.
Reissued work can reuse a ticket with a new attempt. Host slot generation
is transient. Never infer it or join live state. Exclude raw records, refs,
hashes, paths, tokens, source, prompts, results and all payload text from
both streams.

## Ownership and confirmation

Add `runhost.session_events(root: string, id, after, limit: u64) -> (Event_Page, runstore.Reason)`.
The caller lends root for this synchronous call and owns the returned value.
Use fixed scalar fields, closed enums, count and an inline 64-row array.
Zero unused slots. No borrowed record, context, descriptor or heap owner
escapes. No release is needed. Validate typed inputs too. Keep formatting
in the session command. A future authenticated host can supply its own
authorized root and ID directly.

1. Factor the private confirmed read from `runhost/session_read_darwin.odin`.
   Keep `session_read` unchanged externally. Pass optional private page
   scratch only. Reuse walk_root, pinned private host directory and exact
   no-follow binding and receipt opens. Defer every close. Decode both
   canonically. Verify NKORCP01 checksum, embedded binding equality, both
   run IDs and recomputed policy digest. Never select by receipt alone.
2. Call `runstore.committed` once with durable false, the existing
   `session_read_final_check` and only a private synchronous observer.
   Keep `validate_stream_prefixes_checked` as the byte authority.
   The selected journal has a 144-byte header, H − 1 frames of 1088
   bytes and an 80-byte seal. Check exact size, header, seal, every
   chained frame, decoded body, identity, predecessor, revision, canonical
   slots, terminal rules and final digest even after filling the page.
   Ignore the nil header observation. Copy only allowed scalars from
   borrowed records. Track consecutive observations through H. Latch any
   gap, duplicate or overflow as failure. Never publish from the observer.
3. Require the final pinned root, run directory and journal name, inode,
   policy and size checks. Require the final host path and file bindings
   and byte rereads while store handles remain open. Compare selected
   header to binding and summary identity, revision, chain digest and
   complete terminal to the bound receipt. Require exact page coverage.
   Only then return the page. Never confirm separately and reopen for rows.

A held writer lock alone permits a stable confirmed view. Reject observed
replacement, skew or stale receipt without retry or fallback. Assume the
reviewed private local store and immutable published images. This confirms
structural history. It cannot detect coordinated rollback of every file,
prove executable replay or promise freshness after the final checks.
No owner, lock creation, sync, repair, blob access, external callback,
transport or execution belongs on this path.

Return a zero page on every error. Use Invalid for argument errors,
propagate existing read reasons, and use Bad_Result for confirmation,
coverage or beyond-head failure. CLI usage exits 2. Read failure exits 1
with a fixed unavailable diagnostic. Both leave stdout empty. Build the
whole response in a checked 128 KiB buffer before writing. Formatting
failure emits nothing to stdout. A failed write exits 1 and may already
have transferred bytes. Success exits 0 with empty stderr.

## Acceptance after approval

* Exercise the public typed operation from a separate importing package.
  Check valid and zero results, maximum ID, counter extremes, lifetime
  after input overwrite and subsequent reads, zero slack, bounded memory
  and descriptor cleanup on every exit. Use checked allocation tracking.
  Check private helper rejection and pinned dependency reports before
  and after. Keep runhost dependent on runstore and runstate without
  adding command, GraphQL or UI imports. Keep the pure page decisions
  independent of IO and directly callable by production replay.
* Build real debug and `-o:speed` CLIs. Use the durable runhost fixture
  protocol with synthetic local workers and explicit barriers. Capture
  successive committed images and receipts. Independently decode little
  endian revisions and tags from the pinned layout. Compare every field
  and order across limit-one, exact, short, empty and continued pages.
  Include reverse sibling completion, recovery with reused ticket and
  changed attempt, terminal and nonterminal heads. Exercise all operation
  tags with directed fixtures. Check malformed argv, 0, 1, H, H+1,
  4095, 4096, 4097, limit 64 and 65, u64 maximum and overflow.
* Restore an earlier valid receipt against an advanced journal. Substitute
  another run, flip receipt checksum and recompute checksums after changing
  chain or terminal. Replace the journal with an older sealed image.
  Truncate, append junk, damage a later frame or seal beyond limit one,
  and reseal a bad predecessor. Require rejection even on empty requests.
  Force same-size inode swaps of binding, receipt and journal at final
  checks with deterministic test barriers. Cover stable lock overlap and
  the gap before receipt publication. Use no timing guesses.
* Assert exact exits, empty failure output and absence of synthetic
  canaries. Compare names, bytes, inode, mode and modification times
  before and after each quiescent read, including absent lock and missing
  root cases. Require no launches. Preserve text and JSON status goldens.
  Add the reads-store operation to operator discovery, help, independent
  expectations and proof inventories. Preserve all existing root cases.
* Run a Lean theorem over consecutive revision-labelled records. Prove
  the guarded fold returns zero on failed confirmation and otherwise
  equals the exclusive bounded slice with exact count, order, continuation
  and no gaps across adjacent pages at fixed H. Exercise boundary vectors.
  No admits or new axioms. Filesystem observations and native decoding
  remain explicit assumptions tested separately.
* Model begin, observe, invalidate and finish in Quint. Record init and
  each action with inputs. Check no early publication, sticky failure,
  exact rows and cursor. Require deterministic witnesses for full then
  corrupt, stale receipt, rebind, changed attempt and exact final page
  plus seeded traces. Replay decoded inputs through the actual production
  accumulator and confirmation decision. Compare all observables at init
  and every step. Require a clean baseline and targeted divergences for
  inclusive cursor, early publish, ignored chain or binding, collapsed
  attempts and wrong hasMore. Compilation failures do not count. Preserve
  seeds and minimize real regressions under tests.

## Integration

Add `verify:session-events` to mise.toml and the test aggregate using the
existing Raven build wrapper. Require all checks above and fail closed on
missing pinned tools or fixtures. Resolve `root=$(python3 -B scripts/odin_paths.py)`
before isolating HOME. Use `mktemp -d "$root/run.XXXXXXXX"` per run for
TMPDIR, TMP, TEMP and synthetic data. Separate binaries, traces and mutant
outputs under .raven. Clean only owned scratch. No network, live providers,
credentials, user workspaces, GUI or services.

The verification node owns `git diff --check HEAD` and
`mise run --jobs 1 verify:session-events ::: verify:discovery`.
Record each final exit and complete log path. The coordinator runs
`mise run test` on integrated sources. Keep independent review open until
the evidence is complete.
