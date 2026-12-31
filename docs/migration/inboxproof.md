# Inbox custody across restart

Survey ranks 5 and 6, source reviewed at `59138034`. This is a design, with both verification stages open. Prove local safety for one outstanding source head and one retained identity. External delivery can be absent or uncertain. A disconnect before durable admission requires upstream redelivery. Neither retention policy promises eternal deduplication.

## Evidence to keep

- `odin/eventsserve/sources.qnt:safe` checks two-source isolation, receipt prefix counts and stopped, read-only and stale epochs. `redispatch.qnt:safe` bounds starts and lineage and explicitly requires zero reply and persona writes. Keep `tests/events_emit_serve/check.py:1332–1416` including named runs, Rust 2000×20, replay 100×20 and 100×32, seed 12345, all six mutants and restored runs. Neither machine relates a session or a replay row to the durable source head.
- `odin/runhost/inbound_session_darwin_test.odin:157–295,348–429` already asserts duplicate ID, conflict, denied activation, busy live recovery, second issue conflict, three reopens, selective inclusive prune, second writer, quota and confirmed send with failed settlement recovering uncertain. `tests/event_reply_worker/check.py:284–359,430–440` checks the armed position 1 and candidate 2, six exit-86 cuts, POST counts, one dispatched receipt naming the session, public history and final unarmed position 2. Retain these as real crash and transport oracles.
- `odin/connectors/webhooky/stream_test.odin:112–140` exercises original signed frames at ±300 (Verified) and ±301 (Invalid), changed body, missing signature, Host, scope, kind and fetched filtering. `odin/cmd/noko/events_relay_darwin_test.odin:176–286,328–411` covers TLS reconnect and cancellation, both signed profiles, 100000-row Hold then expiry, changed authority refusal, exact Page on reopen, wrong settlement refusal, saved position, Idle with promotion then Idle without, Duplicate, Svix collision Denied and wrong Host Invalid with one key. The fixture saves a position directly. It does not establish the intervening receipt and seen chain. Keep hook intake's separate transaction theorems including `lost_reply_retry_is_identity` and `checkpoint_never_ahead`.

**Integration limit.** In `odin/cmd/noko/events_relay_darwin.odin:26–36,340–342` only Relay_Stream registers and the driver lacks admit. `events_remote_darwin.odin:376–379,805–817,919–937` requires admit for writable Relay_Verify and treats Idle generically. There is no production caller of `ees_relay_prepare` or `ees_relay_recovered_promotion`. Likewise `ees_reply_recover_armed` is a standalone helper. Exercise actual components separately. Keep live signed admission and post-promotion cleanup open until an owner connects and tests these calls. Do not add registration, fake a successful driver or infer a live pass from a harness.

## Phase 1 — proof artifacts only

Add `tests/inboxproof/reply.qnt` and `tests/inboxproof/relay.qnt`. No exact algorithm changes, so no new Lean obligation. If arithmetic changes, stop for a reviewed Lean statement and proof before Odin. Keep the machines independent. Use tagged reachable phases, one distinguished key, symmetric contenders, exact versus mismatched inputs and small ordered time classes. Record op (initially init), all selected inputs and result in the post-state. Use only relevant arguments per action. Keep independent history facts for committed identity, effects and advancement, with counts saturating at **two** so duplicates fail. Avoid full prior-state copies. Permit repeated crash, retry and reopen at every boundary, including failed writes with old or committed image on ambiguous return. Lose volatile ownership, drafts and responses only. Target fewer than 10000 reachable states per machine, measure exhaustively and factor independent inputs if needed. Never truncate paths.

### Reply

Separate armed checkpoint, stamped reply file, SQLite claim and attempt, receipt log, published seen file and indexed cursor. Match origin/workflow/receipt, binding witness and session, plus the source stamp from `events_reply_darwin.odin:310–357`. Distinguish missing, exact and conflicting evidence. Model log absent, complete unsynced, durable and torn/conflicting. Only the exact synchronized projection enables activation. Reopen and validate any surviving bytes before reuse.

- Arm → witness → reserve → project Dispatched(session) → activate → fence → optional issue → settle → seen → save. Race the other owner before and after reserve. Same binding returns Duplicate with the same ID and no custody, changed binding Conflict, live recovery Busy. Unknown admission requires lookup. Witness alone with no receipt can admit afresh. A recorded receipt without its matching claim blocks dispatch (Unrecorded).
- `safe` requires every issue to have a unique committed active owner, current authority, exact projection and committed uncertain attempt with session = attempt and generation 1. Count callback entry and observed POST separately. Cancellation before issue can prevent a write. Cancellation after issue cannot undo it. Confirmed/Refused give Delivered/Rejected only with matching ticket and successful settlement. Lost, stale or interrupted fenced work recovers Uncertain even with zero POSTs. Recovery of exact projected reserved/active work without attempt gives No_Effect. Recovery never issues. Require at most one POST and one exact projection, including after repeated reopen.
- Follow `ees_reply_status` at lines 286–296. Released Delivered, Rejected, No_Effect and Uncertain map to Ok. Storage Unknown maps to Uncertain and blocks progress unless reconciled. Busy, Quota and Denied map to Busy, Full and Stopped. Cursor promotion requires terminal evidence at handoff, exact log and seen chain, all matches, no marker and no remaining head. A seen file ahead of its index is reusable only for the exact armed head. Preserve historical facts after prune.
- Prune via admission of a different receipt in the same origin. Compare age 2591999, 2592000 and 2592001 seconds using delivered_at for delivered and terminal_at for rejected/no_effect. Require released generation 1, terminal snapshot and matching settled proof or proven absence of attempt per `inbound_receipt_darwin.odin:319–374`. Pending and uncertain survive. Test prune between settlement and checkpoint, then reopen with the old log. No fresh send. Preserve 65536 claims per origin, 128 steps, 8000000-byte values, 4096-byte text and Discord's 2000-character cap.

Named Rust runs end in explicit expectations. Refute each listed predicate separately, defined as absence of the indicated reachable event.

| Run | Required witness | Refute |
|---|---|---|
| race_run | reserve, rival Duplicate, recover Busy, project, activate, confirm, reopen Delivered, one POST | noWinner |
| repair_run | crash after reserve, repair missing log once, recover No_Effect, reopen, zero POSTs | noRepair |
| cancel_run | fence, cancel before write, reopen Uncertain, zero POSTs | noSilentFence |
| lost_run | issue, lose result, reopen twice, prune at equality, retained Uncertain, one POST | noLost |
| prefix_run | terminal, seen published, restart before save, exact reuse, single promotion | noSeenGap |
| prune_run | released delivered, prune at equality before seen, old receipt blocks restart | noPrunedHead |

### Signed relay

Track disconnected/partial/verified draft separately from durable replay key plus signed and canonical digests, single pending slot (binding, prior, token, wire, checksum), source candidate, receipt/seen evidence, promoted position and cleanup. Count new committed insertions and promotions independently. `safe` requires at most one of each per retained identity, atomic replay plus pending insertion, exact recoverable bytes until witnessed promotion, and no removal before that promotion. A repeated Publish of identical pending is idempotent. Preserve the key after pending deletion.

- Interrupted header, extended length or payload yielding Lost gives Transient with no draft. A complete message with incomplete original HTTP frame is Invalid. Require current registration, ticket, predecessor, digest and authority. Stale prepare is Denied. With pending, exact retry gives Publish and conflicting handoff Denied. Without pending, recheck skew, delete only expires < now, compare both digests before quota. Same key gives Duplicate or Denied on conflict. Fresh full gives Hold retaining the observation. Roll back pruning on nonpublication. Unknown requires reopen before exchange.
- Partition replay age at 599/600/601 seconds, capacity at 99999/100000. Keep original seconds, valid positive clock and checked now + 600. At original stamp now + 300 the last valid retry at elapsed 600 still hits Duplicate. At 601 that frame fails freshness. Use a distinct fresh key to observe expired capacity reclamation. Pending recovery bypasses fresh admission even after expiry.
- Reopen with prior gives Page with exact token and wire. Wrong predecessor gives Invalid. With a stored batch require exact ticket, page, routes and candidate or suspend. With exact successor (prior.batch + 1, token) expect Idle and promotion flag. Independently validate indexed seen and log before calling settled. Wrong position returns false. Correct settlement returns true, then Idle without flag. A position alone is insufficient owner evidence even though the low-level helper checks position.

| Run | Required witness | Refute |
|---|---|---|
| fragment_run | partial, Lost, reconnect, verified draft, disconnect before commit, reopen Idle, zero accepts | noDraftLoss |
| pending_run | Publish, disconnect, reopen Page after expiry, save candidate, reopen exact Page, one acceptance | noPendingRetry |
| promotion_run | receipt, seen, promote, crash before cleanup, Idle flagged, settle, reopen Idle unflagged | noCleanupGap |
| collision_run | settled identity, Duplicate at equality, conflicting fresh Svix body Denied, unchanged count | noCollision |
| room_run | full Hold, retry after strict expiry, Publish once | noRoomRetry |

## Phase 2 — differential replay after proof acceptance

Use `tests/inboxproof/replay/main.odin` for public Darwin APIs. Decode named and simulated ITF strictly, reject absent runs, unknown actions and malformed rows. Apply only inputs. Compare init and every post-state against returned statuses, observed callbacks, identities, durable contents and independently reopened checkpoints. Bind generated IDs to observed values. Never synthesize actual output from the oracle. Fail on the first differing trace, step and field. Retain seed and failing ITF, minimize deterministic failures and check in only replayed regressions.

1. Drive `runhost.inbound_open/admit/find_pending/activate/record/send/recover/abandon` with two handles, real locks and isolated SQLite. Use controlled current, projection, send_once and clock callbacks. Observe the committed fence from a second connection inside send_once. Treat fence through settlement as one synchronous call with intermediate observations. Use existing worker cuts for actual interruption and the exclusive writer pattern at `inbound_session_darwin_test.odin:392–429` for failed terminal commit. Close custody and store before restart. Re-read claim, attempts, proofs, history and log. Call `eventsserve.source_commit_allowed` with real remaining count and marker.
2. For private CLI operations only, add `odin/cmd/noko/events_inboxproof_darwin_test.odin` consuming the same traces. Exercise `ees_reply_dispatch`, projection and witness readers, `ees_remote_check_page_log`, `ees_remote_witness`, `ees_source_advance` and `ees_checkpoint` on isolated files. Check missing, torn, mismatched and exact log, unindexed seen and post-prune reopen. Use the actual owner sequence at `events_sources_darwin.odin:535–549,641–662`. Rebuild reader and seen index from disk after each cut. Check persisted position even when settled fails.
3. Reuse signed loopback fixtures and `ees_relay_driver` directly in that test. Feed original bytes through `transport.upgrade_next` and `webhooky.verify`. Drive `ees_relay_prepare`, recover, `ees_remote_verify_recovery`, checkpoint and settled, querying replay and pending independently. Keep private-file helpers private. Use public clock-taking verification and hook recheck for deterministic skew. Prepare reads wall time at `events_relay_darwin.odin:807–814`. Use controlled fixture expiry rows and bracket the real call with Unix seconds, accepting equality evidence only within one second bucket. Never sleep, alter system time or claim exact boundary coverage from a crossed tick. Keep real quota seeding in directed fixtures. Record any unreachable cut as open.

## Coordinator acceptance

Use one reviewed scoped group via `python3 -B scripts/migration/formal.py group GATE` for compatible parts, reconciling `raven verify --list PATH...` and `raven verify --jobs 1 PATH...`. No inboxproof group exists in `formal_gates.py` at review. Coordinator owns registration and recurring selection. Require both models with safe, all listed refutations and named runs, and separate current consumer replay. For uncovered operations only, prefix these command forms with `python3 -B scripts/migration/formal.py` for each model M and control C.

```
raven quint check M
quint test M --match '_run$' --backend rust --seed=12345 --out-itf DIR/{test}.itf.json
raven quint simulate M safe 1000 60 12345
raven quint verify M --invariant safe
raven quint refute M C --seed 42 --sim-samples 20000 --sim-steps 60
```

Keep separate owned trace directories per model for phase 2. Require ready installation, Rust simulation before exhaustive automatic Veil with definedness, Rust-first named violations with actual witnesses. Exit 0 requires holds for verify and violated for refute. Exit 1 is opposite, 2 configuration error, 3 no verdict. Missing engine, timeout or incomplete log stays open. Two heavy jobs globally, 180 seconds per search, never repeat a timeout, retry a system kill once alone. Java only for one individually justified model after native no verdict with recorded reason and teardown. No depth reductions or shared installation changes.

Record commit, transitive inputs, options, tools, Raven revision, engine, counts, bounds, seeds, final exit and complete log path. Reuse only intact identical passes. Recheck changed machines, proofs and affected consumers independently. Keep all existing negative, safety, package, sanitizer, allocation, importer and final integration gates. Use checked allocations, single ownership, copied retained rows, joined workers before release, checked closes and syncs, offline fixtures and private temporary roots per AGENTS.md. Keep traces and binaries under `.raven`. Coordinator owns execution and cleanup.
