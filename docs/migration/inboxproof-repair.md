# Inbox proof repair

## Invariants and authority

This extends [inboxproof.md](inboxproof.md) at source revision
`fd7a2c3e5b27914b010de949ea8ae826196e1257`. Both stages remain open.
Keep **every** clause of both `safe` predicates, including the history facts
and counters saturating at two. Keep all bounds, input classes, cuts, named
witnesses, independent checks and non-goals of that contract.

* Reply requires one exact synced projection and one current active generation
  1 owner with a committed uncertain attempt matching the session before
  issue. At most one callback, POST and promotion. Lookup never activates.
  Ambiguity cannot grant a retry. Only the live matching terminal snapshot,
  released claim, log and indexed seen chain for the drained unmarked head
  can authorize handoff. Historical proof cannot substitute for custody.
* Relay inserts replay and pending atomically once per retained identity.
  Preserve exact pending bytes through expiry until witnessed promotion.
  At most one promotion. Closed loses draft, page and flag. A flag requires
  pending and the actual successor. Cleanup requires proven promotion and
  retains replay. Strengthen with indexed implies exact leaf and receipt,
  successor implies indexed and drained, and no authorization while reopen
  is required. A raw recovery hint conveys no authority. A draft belongs
  to its exchange predecessor until consumed or dropped. It can outlive
  promotion but can authorize prepare only at that same owner position.

No arithmetic change. Any change to an exact algorithm needs a separate
reviewed Lean statement first, then proof and independent review before Odin.
Keep the hook proofs, including `lost_reply_retry_is_identity` and
`checkpoint_never_ahead`. No live driver registration, admit wiring,
automatic cleanup, armed-recovery integration, external delivery guarantee
or perpetual deduplication. Never bypass the missing writable admission
contract. This is component replay.

## Baseline and regression ledger

Use zero-based rows. Freeze read-only copies and manifests outside the new
product root before regenerating. Keep generator versions, revision, flags,
seeds, hashes, row counts, original logs and statuses by generation.

1. The prior contract records `.riela/evidence/iprun1.log`, prune_run 11,
   journalSettled false expected, true observed. That log and its original
   inventory are absent from incoming. Retain separately wherever archived,
   mark missing evidence open. Keep the physical proof correction and
   `inboxproof_reply_retention_keeps_physical_proof`.
2. `.riela/incoming/iprun3.log` (SHA-256
   `3d9c2269ba75dd5fa7c34893277f934babda65719ab728df2c57e6f8cca6043f`)
   shows preflight, then six reply completions (17,17,14,16,18,15 rows),
   then test failure on reply/sim/0 row 20 project, result Uncertain
   expected, Torn observed. Numeric exit absent. No verdict on later fields,
   suffix or relay. Preserve incoming `0.itf.json` unchanged (SHA-256
   `68fb9af999eb6241d8234c88d93741e4c276501433d43504fd0f4adb32c7e0eb`),
   all 61 rows, seed 12345, separate runner seed 435443253262750.
   Keep both old named and random sets separate from amended products.
3. The incoming formal-ip-{reply,relay}-diff2 reports at 36706685 and
   272f92ed describe source and reported checks. Predictions include
   fragment_run 11 and relay sim/0 33 link, pending_run 6 and collision_run
   13 token, promotion_run 21 flag and reply ValueOver. Reproduce each
   independently before claiming a runtime failure.

Keep archived failing comparisons as negative evidence against their own
schema and revision. Separately replay the same **inputs** against reviewed
transitions, recording every changed field and any inserted lifecycle step.
Seed equality alone cannot align paths. Preserve the complete reply prefix
including conflicts at 7/12, New admission 15, exact lookup 16, conflicting
recovery 17, crash and Reserved reopen 19. Require Torn 20, Unrecorded 21,
Stopped 22, Conflict 23, pending retained 24, failed reuse 27/29/30/32/34,
Duplicate 28 and Log_Failed reopens 39/43/47/51/55/58 through row 60.
Also isolate fresh committed reserve versus ownerless New plus lookup.
Minimize deterministic failures only with real before/after replay. Keep
verified minimal regressions under tests/inboxproof/regressions separately
from generated inventory. Never rewrite historical expected values in place.

## Proof changes before native work

Each item below states the semantic premise and the observable delta. The
review compares old and amended transitions, controls, all reachable
operands and witness paths. No verdict alone justifies a change.

### Reply result boundaries

* Damage needs an operator warning and blocks reuse. A complete record
  awaiting durability can be resynced (eventorigins.md 539–545,
  events_receipts_darwin.odin 393–405,478–529). In reply.qnt project,
  split fresh Torn from Uncertain to Torn only. Preserve torn bytes and
  logId, unchanged owner and claim, zero projections and armed Prior.
  Reuse of malformed damage remains Log_Failed. Append and SyncUnknown
  remain Uncertain with their distinct images and blocking rules.
* Fence rows describe the issue boundary. Preflight checks identity,
  authority and text before BEGIN. Effect input is part of the conditional
  journal update together with history and step limits. A failed transition
  with confirmed rollback conflicts even under valid authority
  (inbound_session_darwin.odin 278–339, inbound_schema_darwin.odin 343–351).
  Replace ValueOver Stopped with Conflict. Order first and repeated probes
  identically. StepsOver is upstream refusal (Stopped at the row boundary,
  assert parser Invalid separately), Stale/TextOver/DiscordOver are
  preflight Denied mapped to Stopped, then existing attempt or ValueOver
  gives Conflict, otherwise committed fence or Unknown mapped to Uncertain.
  Keep Commit-only refusals atomic. Do not change ees_reply_status, where
  Conflict maps to Log_Failed. Test composite reconciliation separately.
* Keep reply.qnt abandon and all existing prune semantics. A live refusal
  returns Inbound_Status.Denied, including inside the transaction after a
  fence with exact projection. The unchanged ees_reply_status yields
  Stopped for Denied, Log_Failed for Conflict. Keep the abandon domain
  `Stopped|Ok|Uncertain` (Denied, No_Effect, storage Unknown respectively).
  Preserve the original session ID and entire state on clean refusal.
  Add non-exported directed cases for each precedence pair, both Torn
  paths, failed commit images and abandon at every parked phase.

### Relay lifecycle and identity

* Unsafe complete input ends authorization for that supervisor
  (eventorigins.md 307–316, webhooky/supervise.odin 71–87,240–250).
  Invalid exchange changes Open to drop(s), retaining durable facts and
  reopen requirement. In fragment_run insert explicit fresh authorized
  connects after IncompleteFrame, TooEarly and TooLate before the next
  probe. Preserve all original probes in order, including Early, Original,
  Lost and Idle. Also close on stale Original at +601. Never auto-retry.
* Event identity uses source plus lowercase SHA-256 of canonical payload,
  dot and decimal occurrence time. Delivery identity uses the scoped
  signed delivery key (eventorigins.md 279–293, webhooky/stream.odin
  122–157). BodyConflict at t=7 changes 9007199254740993 to
  9007199254740994. Change Token to ChangedToken alongside ChangedWire,
  changed checksum and both changed digests, same key. SignedConflict
  changes signed bytes by whitespace only, preserving canonical digest,
  token and wire. Both collisions deny without insertion. Keep pending
  schema exact and unchanged.
* Room uses a distinct delivery and B+600 stamp (loopback.py 115).
  Bind symbolic original to the **committed** admission including New,
  never the first valid draft. Distinguish Room by its B+1201 expiry.
  Extend pending exchanges to retry Room at AfterExpiry with that stamp.
  Keep Original/Base and BodyConflict/Base probes. Against Room both
  differ in delivery, so compare the key as part of pending checksum and
  deny even if event token matches. Preserve exact Original pending retry
  after expiry. Capture the draft predecessor at exchange. A draft crossing
  promotion cannot authorize a new handoff. Exercise refusal at the owner
  boundary and independently check the raw pending comparison with its
  original request. Never substitute the new predecessor in a stale request.
* Freeze this contract with Lane C before editing either model. Extend
  relay.qnt State by exactly `draftPrior: str` after draft and
  `indexed: bool` after seen. In safe require draftPrior in {"", "Prior",
  "Successor"}, empty iff draft is empty, with stamp zero iff empty.
  A nonempty draft requires Open and positive stamp. Successor draftPrior
  implies Successor cursor. Permit Prior at Successor. Initialize draftPrior
  empty. On valid exchange Page capture s.cursor with the frame and stamp.
  Every drop clears all three. Clear them together on prepare consume
  (confirmed Publish or Duplicate only). Preserve them on Hold, Denied,
  Unknown and all other non-dropping steps including promotion and cleanup.
  Unknown still blocks use until recovery.
* In prepare build the observed page and checksum from draftPrior, never
  rebase on s.cursor. With the existing action guards, first deny bad
  evidence or draftPrior != s.cursor, before pending comparison, freshness,
  expiry deletion, retained lookup or quota. Keep the Commit-only refusal
  executable with state unchanged. Matching pending still bypasses skew.
  A new exchange even between promotion and cleanup captures Successor,
  so its page cannot equal pending Prior. Retain all insertion guards.
* Require a non-exported directed test and matching native regression.
  From init connect, exchange Original/Base, prepare Exact/Base/Commit,
  exchange Original/Base again, then saveCandidate, receipt, seen and
  promote (each Exact/Commit). Require Prior draft at Successor. Settle
  via settled(Successor, Exact, Commit), then prepare Exact/AtExpiry/Commit
  must give Denied with draft intact, pending absent, replay unchanged,
  one acceptance and one promotion. Also probe refusal before cleanup
  on a separate path at AfterExpiry. After cleanup disconnect, connect,
  exchange Original/AtExpiry anew and require Successor draft and Duplicate
  at equality with complete consumption. Keep collision_run unchanged.
* CanonicalConflict as a genuine wire with identical signed input and a
  different canonical value is irreconcilable under fixed registration
  and deterministic parsing (hookintake/intake.odin 283–287,
  webhooky/verify.odin 65–89). Retain the operand as **retained evidence
  fault**, subject to explicit independent review. Exchange authentic
  Original at equality. Keep draft bytes and checksum authentic, tag the
  comparison fault separately via the operand. Apply inequality only on
  retained lookup during prepare. Earlier denials never consume a hit.
  No invented verifier success. If review requires an honest canonical-only
  wire, leave this obligation open and report the disagreement.
* Physical seen alone cannot establish a durable chain. Add boolean
  indexed, initially false. Keep seen as leaf presence. Old creates
  neither, New leaves the exact leaf without the drained index, Commit
  writes both. Preserve both through disconnect. Permit seen repair on
  checked candidate with receipt and unindexed leaf, including repeated
  failures retaining that leaf. Reopen Prior and verifyBatch alone cannot
  set indexed. Require indexed and exact drained evidence in promote and
  owner settlement. Preserve attempted premature promotion as Invalid.
  Exercise reindex then promotion and both checkpoint images. Keep receipt
  New as surviving bytes requiring actual resync before witness.

### Additional source findings for review

1. `ees_relay_recover` clears the native draft on Page
   (events_relay_darwin.odin 747–754). saveCandidate can run with a
   pending retry draft. The current fixture calls recover and then
   ees_remote_pass fetches again, while observing its own draft label.
   Preserve the model's independent draft paths. Use a separate recovery
   handle under the same authorized owner for comparison, leaving the
   exchanging handle and original request intact. Never duplicate the
   source lock or copy an owning struct. Test same-handle invalidation
   separately. If separation is unavailable, stop for review of explicit
   invalidation and preserved retry paths. Never resubmit a stale ticket.
2. relay.qnt receipt/seen Wrong with Commit sets batchChecked true even
   on refusal. This is reachable only from a checked batch. Require a
   byte-identical checkpoint and unchanged prior check on refusal. Also
   `ees_remote_witness` requires armed and matching log generation
   (events_remote_seen_darwin.odin 364–379). Inspect the armed image after
   receipt Old independently of absent receipt bytes. Retry through real
   preflight. Never infer armed from leaf absence.
3. A retry draft can survive until cleanup. After cleanup a fresh Room
   retry at +601 still matches retained Room, while Original/Base is a
   different delivery. Preserve the single-identity scope and the existing
   no-second-insertion guard. Test stale prior tickets across promotion
   before evaluating freshness or quota. Do not infer a Duplicate from
   equal event bytes alone.
4. The relay report's command strings contain unescaped nested quotes.
   Treat the report as text. Use the explicit foreground commands below.

## Exclusive implementation lanes after proof acceptance

Paths named events_* below are in odin/cmd/noko, inbound_* in odin/runhost.
First freeze the reviewed schema, fault targets and lifetimes. Lanes A–C
may proceed in parallel. Check and review their actual interfaces before
dependent fixture work D–E, which may proceed together. Only the proof
lane edits tests/inboxproof/{reply,relay}.qnt and its non-exported tests.
Only the evidence lane adds verified minimal regression files. No edits to
workflow, gate scripts, dependencies, connectors, other packages or old
products. Any new file outside these scopes needs scope review.

### A. Runhost custody and transaction boundary

Own inbound_{recovery,schema,session}_darwin.odin and
inbound_session_darwin_test.odin. Separate live abandon, orphan recovery
and observation settlement in inbound_finalize and inbound_finalize_db.
The shared recovery boolean currently lets a live owner release fenced
work as Uncertain while a callback can resume. Under the same current lock
and immediate transaction require exact pending, no attempt or proof,
matching binding, phase and history for live No_Effect. In live abandon
mode only, inbound_finalize_db returns .Denied on a failed permission
check, including an existing uncertain attempt, before terminal recognition
or any writes. Call inbound_end with ok=false and failure=.Denied
and return .Denied from inbound_finalize and inbound_abandon after
confirmed rollback and close. Preserve .Unknown on rollback or close
failure and existing storage errors. Keep .Conflict for conflicting orphan
recovery or settlement checks. Preserve terminal recognition for orphan recovery,
real settlement ticket checks and all rollback errors. Test Fenced, Entered,
Silent and Posted, then release the barrier to one original settlement.
Test bad projection, pre-fence No_Effect, interrupted uncertain with bit
zero and failed settlement followed by custody close and actual recovery.
From init, arm, witness Exact, reserve A/Exact/Commit, project Sync,
activate Exact/Commit and fence Valid/Commit. At each parked phase require
abandon Exact/Commit to yield raw .Denied and mapped .Stopped. Check
unchanged SQL, unsettled proof, custody, phase and effect counts before
resuming. Separately require ees_reply_reconcile_live to return the
original failure when abandonment is refused. Only a mapped Ok replaces it.

Provide store-local ODIN_TEST one-shot faults scoped by target transaction
and key. Old forces COMMIT refusal with verified rollback, New loses the
acknowledgement after actual commit before success can authorize issue.
Check the actual close and return Unknown through production. Exclude setup,
schema and lookup transactions. Assert exactly one hit, SQL before/after
on another connection, no issue even on New fence. Cover admission,
activation, fence, settlement, recovery, abandon and neighbor prune.
Keep busy writer, held reader, close errors and lost-response tests separate.

### B. CLI publication, relay and owner checks

Own events_{checkpoint,remote,remote_seen,relay,receipts,reply,sources}_darwin.odin
and a focused events_inboxproof_owner_darwin_test.odin. Retain private
helpers and production callers. Test-only controls belong to the individual
store, log or relay state, compiled out of normal operation. No global or
runtime production switch.

* Thread a selected operation and key through the existing publication
  path. Old fails after successful temporary write/sync/close before rename
  with temporary cleanup. New fails after actual rename before final
  directory sync returns success. Assert one hit, failed return, raw file
  and independently decoded checkpoint and index. On failure discard stale
  cache, rebuild disabled owner from disk. Preserve allocator refusal as a
  separate control. Include projection final sync after successful log sync,
  seen leaf publication and identical-leaf directory resync. Distinguish
  unconfirmed durability from the image visible on reopen.
* Factor ticket validation from ees_remote_accept into a shared checked
  operation for actual owner and replay. Compare returned ticket to the
  unchanged owner request, binding, generation, attempt and disk predecessor.
  For candidate comparison use the exact page equality checks shared with
  ees_remote_verify_recovery. Feed the actual recovered observation through
  the caller, with one test-only altered returned component, before any save.
  Keep a trusted independent page for comparison. Do not fetch a replacement
  after checking another page. Keep controls and admission requirements.
  If a path requires unavailable live admit, leave that integration open.
* Clear recovered_promotion on committed pending deletion before close or
  directory sync can fail. Retain it on refusal or rollback. Unknown blocks
  owner authorization until reopen. Keep raw assertions independent of
  pending. Expose test-only readback of actual draft, stamp, ticket, digest,
  connection and terminal notice before teardown without exposing secrets.
* For approved CanonicalConflict only, change the comparison operand for
  canonical equality at relay_replay_find after reading both real columns.
  Record the targeted lookup, original values and hit count. Preserve
  verifier, stored bytes, transaction and ordinary equality. Separately
  seed an isolated committed canonical-column mismatch and reread unchanged
  after Denied. Both equal gives Duplicate. Either or both unequal gives
  Denied before quota, no pending or new insertion and tentative expiry
  deletion rolled back. Each single-column omission must be detectable.

### C. Strict decoder and inventory

Own events_inboxproof_darwin_test.odin only. Admit Torn result exclusively
for project(Torn). Require ChangedToken with ChangedWire only for successful
BodyConflict exchange, Token with Wire for other Page outputs, empty pair
otherwise. Keep original pending grammar. In INBOXPROOF_RELAY_FIELDS retain
all 19 fields and domains and insert `{"draftPrior", "|Prior|Successor"}`
after draft and `{"indexed", Inboxproof_Field_Kind.Boolean}` after seen.
Require exactly 21 State fields on init and every row via inboxproof_itf_fields.
Reject missing, mistyped or out-of-domain additions and inconsistent
draft/empty predecessor pairs. Accept stale Prior at Successor. Keep row,
Pending and Replay field sets unchanged. Reject crossed pairs, extra or missing fields,
unknown statuses, bad argument shapes, malformed inventory and all prior
negative cases. Keep init and every intermediate comparison, first mismatch
diagnostic, opt-in registration and exact completion record. Historical
products stay outside this decoder's current input directory.

### D. Reply driver

Own events_inboxproof_reply*_darwin_test.odin only.

* Use fresh empty contender custody on occupied A/A and A/B probes.
  Duplicate returns the original ID and no custody. Changed account gives
  Conflict with no ID. Verify original owner unchanged. Reopen storage
  before lookup even immediately after New. Test witness-only readmission,
  stale authority, Busy recovery and no activation by lookup.
* Arm faults on job.log and call ees_reply_write_projection on all branches.
  Assert hit counts, surviving bytes and exact session independently.
  Short write then ENOSPC and failed truncate gives Torn. Successful cut
  with sync gives Log_Failed, failed rollback sync Cut_Unconfirmed.
  Complete failed sync gives Uncertain. Resync surviving bytes once or
  repair lost unsynced bytes once. Check malformed reopen, parseable missing
  LF, wrong session, changed envelope and after-run diagnostics separately.
  No issue, seen or save on damage. Exercise actual sync refusal on reuse.
* Park one synchronous inbound_send at observed barriers. Inspect committed
  SQL at the post-commit current check and callback entry. Count every
  entry and POST including illicit second ones. Supply each repeated
  operand with its own effect and current callback. Check exact and stale
  tickets, cancellation before/after write, refused and lost completion.
  Keep platform, source and witness consistent. Test valid padded JSON
  objects of 7999999/8000000/8000001 bytes and small invalid JSON with
  other bounds satisfied. Test 4096/4097 UTF-8 bytes independently from
  Discord 2000/2001 characters including multibyte text. Keep 128/129
  parser checks separate from real 127 data records plus worker and refusal
  of another data record. No invented runhost status. Compare journal,
  proof and counts on every refusal. Test raw status, mapper and composite
  separately, including successful no-attempt abandonment yielding Ok.
* Use real mismatched proof, chain, marker and remaining count at source
  checks. Keep unsynced evidence separate from changed envelopes. Read
  checkpoint even on failure. Exercise ees_reply_dispatch on separate
  fresh, interrupted repair, conflicting and pruned restart fixtures.
  Never repeat a composite effect to fill a row.
* At 2591999/2592000/2592001 seconds check Delivered by delivered_at,
  Rejected and No_Effect by terminal_at, inclusive pruning with physical
  bits 1/1/0 by admittedId. Keep pending and Uncertain. Check 65536 claim
  bound, rollback restoring both slots, historical records intact, live
  joins cleared, old log Unrecorded, zero fresh dispatch.

### E. Relay driver and private peer

Own events_inboxproof_relay*_darwin_test.odin and tests/inboxproof/loopback.py
only. Use both signed profiles, synthetic private TLS, pinned CA and explicit
loopback grant. No wall-clock fallback. Rebind the controlled seconds on
reopen. Assert independent reads at verification and fresh prepare, no
freshness recheck on the existing pending branch. Preserve monotonic deadlines.

* Observe terminal notice and socket shutdown before fixture close. Test
  Lost at every partial prefix including header, extended length and payload
  as Transient. Test incomplete HTTP, wrong Host and ±301 as Invalid,
  ±300 Page followed by disconnect before commit then Idle with zero accepts.
  Separate transport setup from frame consumption. After Unknown reopen
  actual stores and recover before any data exchange. Assert peer frame
  counts and no premature exchange, deferring handshake if needed.
* Use independent golden payload/time vectors, including adjacent integers.
  Compare exact raw identity, key, signed and canonical digests, checksum,
  pending wire, expiry and persisted counts. Check real draft retention on
  Hold/Denied and consumption on Publish/Duplicate. Cross fresh and pending
  with changed registration, ticket, predecessor, digest and authority.
  Cover B=2000000000, Original stamp B+300, Duplicate at +599/+600 with
  reacquisition, collision at equality, stale at +601. Check 99999 and
  100000, Hold at equality then same Room observation at +601, strict
  expiry, rollback, zero and overflowing clocks, expired pending and Room
  retry. Retain checked i64 now+600 and both SQLite prepare/delete cuts.
* Compare draftPrior and indexed on every row from native evidence. Use
  actual draft key presence, the saved exchange ticket batch and digest
  checked against the owned original predecessor token, page token and
  envelope (events_relay_darwin.odin 327–334,864–871). The native ticket
  blanks the token. Ignore residual ticket scalars when the key is absent.
  Read indexed from the durable drained index separately from leaf presence.
  Apply Lane B's shared owner check against the independently read current
  checkpoint (events_remote_darwin.odin 885–889). On stale predecessor
  require owner Denied with zero raw prepare calls or prepare clock reads.
  Raw prepare authenticates the supplied ticket against the draft, without
  loading the current cursor. In isolated controls an unchanged Prior
  request can still match pending (Publish), or retained replay after
  cleanup (Duplicate at equality). A substituted Successor ticket on both
  request and observation must fail draft validation. Never use these raw
  probes to advance the owner or consume the regression's draft.
* With pending, raw Prior gives Page, Successor Idle with immediate hint,
  Wrong Invalid. Without pending expect Idle unflagged. Compare raw ticket,
  bytes and latch separately. Mismatch against actual owner with pending
  gives owner Invalid, no page, flag, candidate or cleanup, no clearance
  of Unknown. Test both mismatch directions and wrong batch versus wrong
  token separately. Preserve the raw hint regression.
* Exercise saveCandidate with and without prior Page and verifyBatch on
  disk. Change returned ticket, envelope, routes or token individually.
  Require suspension and unchanged disk. Cross pending draft, disabled
  reader and ambiguous save. Candidate New leaves Prior with exact batch.
  Receipt Old write error and New sync error require physical inspection.
  Seen New fails index save after leaf. Revalidate log and reuse identical
  leaf via ees_remote_witness before draining and saving index. Refuse
  missing required evidence, foreign leaf, wrong receipt, wrong token,
  marker or remaining head. Promotion New leaves successor without page
  or candidate and retains pending. Old preserves prior image. Count
  promotions from observed transitions even on failed return.
* Independently reopen successor, index and physical log before settlement.
  Wrong position gives False. Missing log/index gives Unwitnessed with
  zero destructive calls. Never pass a fabricated matching successor.
  Old failure reopens Idle flagged. New failure reopens Idle unflagged
  with replay retained. Success consumes hint immediately and repeated
  Idle stays unflagged. Test save-before-cleanup interruption and ordinary
  combined ees_source_advance separately.

## Coordinator gates in order

Every authoritative check in inboxproof.md and below must run to completion
with its specified verdict, witnesses, counts and bounds. Require evidence
for each directed case in both phases where specified, even if absent from
random products. Run additional tests separately from the fixed inventories.
Only intact evidence for identical inputs can satisfy a gate by reuse.
Skipped cases, partial output and missing exits leave the gate open.

1. Archive and review the design. Amend models first. Use the exact
   individual formal.py commands and directory layout in inboxproof.md
   120–144, ready check, type checks, named Rust seed 12345, separate
   no_effect_retention_test and new directed tests, Rust safe 1000 samples,
   100 traces each at 60 steps seed 12345, exhaustive Veil with definedness.
   Measure states, target below 10000 without truncation. Require Rust-first
   refutations with actual witnesses at seed 42, 20000 samples, 60 steps.
   Preserve race_run/noWinner, repair_run/noRepair, cancel_run/noSilentFence,
   lost_run/noLost, prefix_run/noSeenGap, prune_run/noPrunedHead,
   fragment_run/noDraftLoss, pending_run/noPendingRetry,
   promotion_run/noCleanupGap, collision_run/noCollision and room_run/noRoomRetry.
   Independent review of the same proof commit, deltas, traces, logs and
   current scoped checks precedes dependent native edits.
2. Check changed packages and importers, default and opt-in paths, vet,
   safety, package isolation, allocation failure at every acquisition and
   applicable address/thread sanitizers. Use odin check for checking,
   -o:none for executable tests. Retain fatal bad memory. Keep one owner
   per allocation, checked growth, copied retained rows, synchronous borrows,
   valid C context and unregister before release, synchronized barriers and
   stop/wake/join before free. Check close, rollback, sync and child exit.
   Keep all inboxproof.md 5–11 gates including source and redispatch
   simulations, replays, six mutants and restores, transport and all six
   exit-86 worker cuts. Controlled image loss or close/reopen never proves
   process death. Per-row death remains unproved. Any additional death
   evidence requires a foreground owned child, confirmed cut, exit, reap
   and fresh independent reads.
3. In a private Darwin run per AGENTS.md with products and binaries under
   .raven, use absolute BIN and T, unset mutant selector and run in foreground.

```sh
odin build odin/cmd/noko -build-mode:test -o:none -vet -vet-packages:main -vet-nil-deref -vet-uninitialized -vet-atomic-access -custom-attribute:raven_checked,raven_wrap -define:NOKO_INBOXPROOF=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$BIN"
python3 -B tests/inboxproof/loopback.py -- "$BIN" -tests:main.inboxproof_relay_exact_expiry
python3 -B tests/inboxproof/loopback.py --replay -- "$BIN" -tests:main.inboxproof_relay_commit_refusal_and_witnessed_cleanup,main.inboxproof_relay_truncated_frames_leave_no_handoff
NOKO_INBOXPROOF_ITF="$T" python3 -B tests/inboxproof/loopback.py --replay -- "$BIN" -tests:main.inboxproof_replay
```

4. Require pre/post manifest and hash checks for every invocation, six
   plus five named and 100 distinct numeric products each, all 211 files,
   exact per-file rows, completion marker and successful selected test.
   Only decoded inputs drive operations. Expected state goes solely to
   comparison. After clean baseline use the same binary and immutable
   products on fresh fixtures with NOKO_INBOXPROOF_MUTANT set separately.
   Require one actual scalar injection, clean earlier rows, ordinary failing
   exit and exact diagnostic for duplicate_send reply/lost_run 11 reopen
   posts 1→2, early_promotion reply/prefix_run 10 seen cursor Prior→Candidate,
   dropped_pending relay/pending_run 5 prepare pending present→absent.
   Reject unknown selector. Unset and require restored full clean replay.
5. Record revision, transitive inputs, Raven pin, tools, engine, options,
   bounds, counts, seeds, hashes, terminal exit and complete log path per
   gate. Reuse only intact identical passes. Keep current consumer replay
   separate. Two heavy slots globally, 180 seconds per search, no identical
   timeout retry, one isolated system-kill retry. Missing engine, timeout,
   incomplete log or no verdict stays open. Java only after documented
   native no verdict for one named model with immediate teardown. No shared
   installation changes. Require independent implementation review of the
   checked commit. Reserve full mise run test for final integration only.
