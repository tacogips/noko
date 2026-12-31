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
- Compare live custody and physical proof settlement independently. The trace's
  `proof` describes the fenced attempt joined through the current receipt
  slot. Its `Settled` means that the owner can no longer issue a send. The
  independent reader looks up `journalSettled` by the original `admittedId`
  and reads `workflow_attempt_proofs.settled` as a boolean. Delivered and
  Rejected set the bit. Uncertain can release custody with bit zero.
  No_Effect has no attempt or proof and reads false. Recognizing an existing
  terminal outcome for recovery, seen or cursor handoff requires the matching
  receipt slot, released claim and terminal snapshot.
- Follow `ees_reply_status` at lines 286–296. Released Delivered, Rejected, No_Effect and Uncertain map to Ok. Storage Unknown maps to Uncertain and blocks progress unless reconciled. Busy, Quota and Denied map to Busy, Full and Stopped. Cursor promotion requires terminal evidence at handoff, exact log and seen chain, all matches, no marker and no remaining head. A seen file ahead of its index is reusable only for the exact armed head. Preserve historical facts after prune.
- Prune via admission of a different receipt in the same origin. Compare age 2591999, 2592000 and 2592001 seconds using delivered_at for delivered and terminal_at for rejected/no_effect. Require released generation 1, terminal snapshot and matching settled proof or proven absence of attempt per `inbound_receipt_darwin.odin:319–374`. Pending and uncertain survive. Test prune between settlement and checkpoint, then reopen with the old log. No fresh send. Preserve 65536 claims per origin, 128 steps, 8000000-byte values, 4096-byte text and Discord's 2000-character cap.
- The neighbor admission transaction deletes the two receipt slot rows. It
  preserves the historical claim, binding, runtime snapshot, attempt and proof
  journal, as exercised by `inboxproof_reply_retention_keeps_physical_proof`
  in `749cff42`. The live `claim`, `outcome` and `proof` become `Absent`, the
  slot's IDs and generations become zero and its `terminalSnapshot` becomes
  false because those columns are joined through the deleted receipt. The
  original admission identity, log, effect counts and physical proof bit
  survive. The old log blocks fresh dispatch. The retained proof gives no live
  terminal evidence for seen publication or checkpoint promotion.

Named Rust runs end in explicit expectations. Refute each listed predicate separately, defined as absence of the indicated reachable event.

| Run | Required witness | Refute |
|---|---|---|
| race_run | reserve, rival Duplicate, recover Busy, project, activate, confirm, reopen Delivered, one POST | noWinner |
| repair_run | crash after reserve, repair missing log once, recover No_Effect, reopen, zero POSTs | noRepair |
| cancel_run | fence, cancel before write, reopen Uncertain, zero POSTs | noSilentFence |
| lost_run | issue, lose result, reopen twice, prune at equality, retained Uncertain with journal bit zero, one POST | noLost |
| prefix_run | terminal, seen published, restart before save, exact reuse, single promotion | noSeenGap |
| prune_run | full one second below, prune at equality before seen, journal bit stays one, old receipt blocks restart and readmission | noPrunedHead |

Keep the six exported sequences and their ITF schema. Run the separate
`no_effect_retention_test` without exporting ITF. It prunes a released
No_Effect slot at equality, checks that the bit stays zero and requires
Unrecorded on reopen with the old projection.

The first native reply replay in `.riela/evidence/iprun1.log` reached
`prune_run` row 11. The old model expected `journalSettled=false` and the
independent SQL reader observed `true`. Preserve that log and the original
six named and 100 random traces. The earlier source inspection in
`.riela/evidence/formal-ip-reply-diff2.json` also identified two separate status
differences. A partial append with failed truncation maps to `Torn` at the
native projection boundary, and `ValueOver` inside the fence transaction
returns `Conflict`. Those findings still need separate contract review and
native replay evidence.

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

### One Darwin consumer for both machines

Put the whole replay in `odin/cmd/noko/events_inboxproof_darwin_test.odin` and focused Darwin test siblings in package main. This consumer can call package-private CLI operations and import the public runhost and eventsserve APIs together. There is no external replay executable, import of the command, or sibling `replay/` directory. Use the strict record and field checks of `odin/eventsserve/sources_replay/main.odin` with test-only `../../../vendor/raven/quint-odin` decoding, an explicit file loop and ordinary testing failures. Do not use the CLI runner's argv or exit the test process from a decoder. Preserve file privacy. Reach file-private production routines through their callers.

Register `main.inboxproof_replay` only under a default-false test build constant `#config(NOKO_INBOXPROOF, false)`. Ordinary package tests have no new fixture or environment requirement and cannot supply replay evidence. The coordinator builds the Darwin command tests once with `-define:NOKO_INBOXPROOF=true`, `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, the existing host attributes and vet flags and check mode `-o:none`. Select `-tests:main.inboxproof_replay` on that binary. Require the selected test to run, exit zero and report a completion record with the exact files and row counts consumed. Zero tests, a skip or a partial record fails acceptance.

Pass `NOKO_INBOXPROOF_ITF` as the absolute private trace root T from phase 1. Require exactly `reply/{named,sim}` and `relay/{named,sim}` beneath it. Match the two tables by basename with suffix `.itf.json` (six and five named files respectively) and the exact 100 distinct numeric sequence files per model against the generator product lists and hashes. The coordinator checks file names and hashes against the formal results outside T before and after each invocation. The test independently checks the full directory layout and counts before opening a fixture. Reject unset, empty, relative or unreadable roots, links, nonregular products, missing, duplicate or unexpected entries, empty traces, wrong schemas, unknown actions, malformed fields and incomplete rows. Never search for another directory or regenerate missing input. Each trace starts with a fresh private fixture. Compare init at index zero and every post-state, including intermediate observations, returned statuses, identities, durable contents and independently reopened checkpoints. The driver takes only the operation and its inputs. Bind symbolic IDs to observed values and derive history from observed commits, callbacks and reopened data. Expected states go only to the comparator. Stop at the first differing model, file, index, operation and field. Keep seed and failing ITF, minimize deterministic failures and check in only replayed regressions.

### Operation boundaries

1. Drive `runhost.inbound_open/admit/find_pending/activate/record/send/recover/abandon` with two handles, real locks and isolated SQLite. Use controlled current, projection, send_once and clock callbacks. Match the synchronous call at `inbound_session_darwin.odin:278–309`. Observe the committed fence on a second connection at the post-commit current check and again inside send_once whenever entered. Count callback entry and synthetic POST independently. Inspect settlement after return. Compare the corresponding rows in order without calling send again to advance a row. Use the existing worker cuts for actual interruption and the exclusive writer at `inbound_session_darwin_test.odin:392–429` for failed terminal commit. Close custody and store before restart. Re-read claim, attempts, proofs, history and log.
2. On the same reply fixture use `ees_reply_witness_read/write`, `ees_log_*`, `ees_reply_write_projection` and `ees_reply_status` for individual operations. Exercise `ees_reply_dispatch` itself for composite dispatch and restart, including Unrecorded after prune. Never dispatch again to reproduce a substep already performed by that call. Check missing, torn, mismatched and exact log, unindexed seen and post-prune reopen. Follow `events_sources_darwin.odin:535–549,641–662` with `ees_remote_check_page_log`, `ees_remote_witness`, disarm and increment head only on success, then `ees_source_advance`. Check `eventsserve.source_commit_allowed` with real remaining count and marker. Read persisted state with `ees_checkpoint` independently of the return, even on settlement failure. Rebuild reader and seen index from disk after each cut.
3. Use a private foreground fixture owner with a joined loopback TLS server, synthetic credentials, pinned test CA and explicit test grant for relay.test on 127.0.0.1 only. Fail before exchange without the fixture. Follow the frame construction and upgrade checks in `tests/eventrelay/loopback.py` with a fresh input script per trace. Its existing main requires fixed connection totals and the Odin `relay_fixture_*` helpers are file-private. Keep that gate unchanged and supply dedicated test setup following `events_relay_darwin_test.odin:36–175`. Use `ees_relay_open` and the real `ees_relay_driver` table’s exchange, recover, settled and close entries. Exchange reaches `transport.upgrade_next` and `webhooky.verify`. Call `ees_relay_prepare` directly and read replay and pending through an independent SQLite connection after each transaction. Check `ees_relay_recovered_promotion` immediately on Idle and `ees_remote_verify_recovery` against a stored batch with real controls. Exercise receipt, seen and checkpoint operations on the recovered page. For the cut before cleanup use `ees_checkpoint_save` directly with the witnessed successor, close and reopen before settlement. Normal `ees_source_advance` already calls settled after a successful final save. Never count a component cut as live integration. An unexecutable row or unobservable cut keeps the gate open.

### Exact seconds

For phase 2 use one fixture-owned Unix-second clock per signed relay instance. Scope the clock input and reads to `when ODIN_TEST` beside `test_deadline` in `Ees_Relay_Options` and `webhooky.Supervisor`. Bind it at `ees_relay_open` only with the injected loopback setup. Borrow through close, change only between synchronous calls and rebind on reopen. Supply the same input time at both wall-clock reads, `webhooky/supervise.odin:240` before verify and `events_relay_darwin.odin:808` before recheck and SQL. Preserve real monotonic deadlines and all validation, arithmetic and transaction decisions. No runtime switch, process-global override or production clock change. Ordinary tests retain wall time. Require the controlled reads on the applicable replay paths, with no wall-clock fallback for a missing fixture clock.

Keep direct skew checks through clock-taking `webhooky.verify` and `hook.recheck` alongside transaction replay. At positive safe base B sign the collision frame at B+300 and publish at B. Read back expires = B+600. After witnessed settlement replay identical bytes at B+599 and B+600, reacquiring a draft after each Duplicate. Check changed fresh Svix content at equality and stale original at B+601. For room_run seed real quota rows expiring at B+600, require Hold at equality and retry the same distinct fresh observation stamped B+600 at B+601. Check strict deletion and one insertion. Include the 99999 case and pending recovery after expiry. No sleeps, system clock changes, rollover skips or timing retries.

### Comparator controls

After a clean pass, run each control separately on a fresh fixture with the same binary and immutable named ITF. Use a test-only selector `NOKO_INBOXPROOF_MUTANT` absent in normal runs. Reject unknown values. Change exactly one scalar in a copy of the actual observation immediately before the ordinary comparator, never the database, request, expected row or production behavior.

| Selector | Required first mismatch (first indicated post-state after init) | Field and change |
|---|---|---|
| duplicate_send | reply/lost_run, first reopen after lost completion | `posts` from 1 to 2 |
| early_promotion | reply/prefix_run, seen published before save | `cursor` from prior to candidate |
| dropped_pending | relay/pending_run, first committed Publish | `pending` from present to absent |

Use these field names in the comparison report. Pin the unique target index from each named action sequence before injection. Require one injection, successful comparison of every earlier row and a failing test exit with that exact file, index, operation, field and values. A setup error, crash, timeout, unrelated failure or surviving mutant fails the control. Record each exit and complete log separately. Unset the selector and require a restored clean pass over both full inventories, as in the rejection and restoration checks at `tests/events_emit_serve/check.py:1346–1354,1396–1407`. These controls are additional to all eleven refutations.

## Coordinator acceptance

Use individual commands only for these two models. No inboxproof group exists in `formal_gates.py`. Leave root `raven.json` absent and preserve starter discovery (`tests/native_raven/bootstrap.py:909–916`). Group discovery needs declared replay inputs for builds, and model verification would repeat Rust generation in temporary directories. The simulate wrapper chooses its own directory and ties trace count to samples. Neither path participates in this plan. Coordinator owns recurring selection and all execution.

For each stem S in reply and relay, set M to `tests/inboxproof/S.qnt` with matching module name. Create empty separate directories N = `T/S/named` and D = `T/S/sim` under a fresh coordinator-owned T in `.raven`. Run each line once per M, the last once per corresponding predicate C. Prefix **each** line with `python3 -B scripts/migration/formal.py`. Substitute paths as single arguments and keep the filename placeholders literal.

```
raven quint check M
quint test M --match '_run$' --backend rust --seed=12345 --out-itf N/{test}.itf.json
quint run M --backend rust --invariant safe --max-samples 1000 --n-traces 100 --max-steps 60 --seed 12345 --out-itf D/{seq}.itf.json
raven quint verify M --invariant safe
raven quint refute M C --seed 42 --sim-samples 20000 --sim-steps 60
```

For reply, also run `python3 -B scripts/migration/formal.py quint test tests/inboxproof/reply.qnt --match '^no_effect_retention_test$' --backend rust --seed=12345`.
Before replay, have the independent reviewer inspect the changed model, the
native retention regression and SQL, the archived mismatch and the new formal
logs and products for the same commit. Compare the regenerated named actions
and inputs with the archived sequences and inspect all post-prune observations.

Record the generator result and product digests for each directory outside T. `formal.py` redirects output to its attempt and restores validated products to empty destinations, including on reuse. Require all 1000 simulation samples and 100 traces per model, plus the exact named sets. Hand the same products to phase 2 only after proof acceptance. Record replay against the current consumer independently of formal evidence.

Require ready installation (`raven veil install --check`), Rust simulation before exhaustive automatic Veil with definedness, Rust-first named violations with actual witnesses. Exit 0 requires holds for verify and violated for refute. Exit 1 is opposite, 2 configuration error, 3 no verdict. Missing engine, timeout or incomplete log stays open. Two heavy jobs globally, 180 seconds per search, never repeat a timeout, retry a system kill once alone. Java only for one individually justified model after native no verdict with recorded reason and teardown. No depth reductions or shared installation changes.

Record commit, transitive inputs, options, tools, Raven revision, engine, counts, bounds, seeds, final exit and complete log path. Reuse only intact identical passes. Recheck changed machines, proofs and affected consumers independently. Keep all existing negative, safety, package, sanitizer, allocation, importer and final integration gates. Use checked allocations, single ownership, copied retained rows, joined workers before release, checked closes and syncs, offline fixtures and private temporary roots per AGENTS.md. Keep traces and binaries under `.raven`. Coordinator owns execution and cleanup.
