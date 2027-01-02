# Inbox proof integration

Base `d1594988c91a7c478aa3c5e27ece069b821334ae`. Donor
`f28be1ffe151a9d35b420eb5da0d09e1b65ab140` against `a8a268fd2`.
**Keep acceptance open.** Project the task and one notice onto the reviewed
integration parent. No second driver, Odin edit, new machine, theorem or
changed model. These changes assign an existing check to a mandatory owner.
Keep [the contract](inboxproof.md), [repairs](inboxproof-repair.md),
[history](inboxproof-history.md) and [dispatch](proof-dispatch-integration.md)
cumulative. This is source inspection only.

## Evidence boundary

* The consumer, dispatch, history and negative parser are present through
  470b5f042, f232d9828, 70650991b, 663432af8 and 9f35b6f43. Both model
  blobs, v1 bundle and history reader agree with the donor. There is no
  remaining placeholder to remove. The donor reports a reversible four-file
  diff and static checks on its parent, zero new tests, no execution exit
  or log and outstanding commit review. Neither that parent review nor
  a historical approval accepts this combination. Require independent
  review of this design and of the actual checked implementation commit.
* Preserve tests/inboxproof/regressions/v1 verbatim. audit.json approves
  a7ab03c33e0ec1c22c7aed742a4c824db419fdfa for the five listed obligations
  only. Keep inventory.py's independent manifest and audit pins, review
  digest, per-generation origins, raw descriptors, old probe 9043ef83a,
  seeds and typed comparisons. Revalidate the closed private snapshot on
  every dispatch. Reuse the audited projection. Do not reconstruct missing
  originals or repeat old failures just to get new exits.
* Under that directory's transcripts/ retain iprun1-original.log.baseline
  and iprun3-original.log.baseline with **null** original exits. Both
  inventoried 211/12,391. Preserve each corresponding -reproduction.log.baseline
  exit 1. First failures are prune_run row 11 journalSettled false→true
  after five files and sim/0 row 20 project Uncertain→Torn after six.
  Keep iprun1-12 and iprun3-21 failing prefixes and iprun1-11 and iprun3-20
  predecessors completing before the later sim/0 row 20 and sim/3 row 54
  failures respectively (all four .log.baseline runs exit 1). No original
  suffix verdict. Preserve inventory.log.baseline, pass.log.baseline and
  history.log.baseline and the audited successful replay 211/12,394 and
  history 5/125 as historical observations only. Recheck current consumers.
* The native integration observations through d1594988c retain Hako
  missing/archive substitution/link controls, HTTP adapter and 33-case
  typed registration work and Soko revision approvals and refusals.
  Reuse within their recorded scope. They do not certify Inbox, full
  transport, optimized release or the browser. No current complete formal
  key/log set, native stage or final approval is established here.

## Independent landings

1. **Shared prerequisites.** Keep common pin and connector work with its
   owners. Preserve d293bbb80's three Inbox foreign imports and explicit
   build_closure input vendor/hako/lib/libhako_sqlite.a (the compiler graph
   alone omits the archive), current HTTP odin/tls preparation and current
   gitlinks. Prepare both libraries separately. Resolve the observed
   verify:packages failure upstream per [Wrike](wrike-plan-dependencies.md).
   reader/request extraction exists. Remove remaining GraphQL reachability
   via flowplan/native_wrike without moving saved-read rejection later.
   Require workflowdescription, flowcore, runstate and runstore exports
   with all existing exclusions, full package gate, affected importers and
   safety. Preserve the observed workflowdescription and isolated runstate
   failures separately from unreached checks. Keep operation-check ordering.
   Retain htunit236.log's eight versus seven refusal. The sized-release
   owner must reconcile the full change, count controls and completion
   expectations. Do not import a8a268fd2's Hop plus SizedRelease group
   and direct Vectors.lean producer alone. Preserve Hop, separate streams,
   exit zero, 115 model rows and 54 native records per selected mode when
   that stack lands. No scheduler, parser or validation bypass.
2. **Pin independently.** Today vendor/raven and both stage() and
   history.origin_table use RAVEN_PIN = 9fb5bc05a5e8e5299daec843e15e59b1f72c0258.
   Leave that agreement intact for this base. Routing does not require
   updating Raven. If the separately reviewed 4e10edd33 transition lands,
   take its gitlink, bootstrap, compiler inputs, dependency witnesses and
   pin tests atomically on the approved main revision. Only then use
   CURRENT_RAVEN_PIN: str = "ee1d3f79ef077415b4bff008fcad095c751739e8"
   for formal.selected_revision(owner) in stage. Retain RAVEN_PIN for
   **all** v1 origins including archived current. Take both test_check.py
   controls with the split. Mock selection, reject old before compiler
   lookup, let new reach missing Odin, and reject new substituted into
   each archived table after its positive control. Never accept either
   pin interchangeably. Compare identical obligations across pins and
   retain both verdict sets. Check real pinned discovery, reuse, public
   contract and installed/active identities before reliance. A new pin
   invalidates old current formal keys. No shared install changes.
3. **Route and independent controls.** One integrator applies only
   f28be1ffe's new mise.toml task below and one direct tasks.test.depends
   entry after verify:flowproof, preserving every sibling and final body.
   Add only "odin/cmd/noko": "verify:inboxproof" to
   scripts/migration/formal_gates.py LIBRARY_ROUTES. Preserve httpgrant
   and usage_route, exact LIBRARY_REASON, DIRECT_ROUTES, GROUPS, DIRECT,
   MODELS, RUNTIME_REPLAYS and raven.json. No explicit skip, directory
   exclusion, build, replay program or input declaration for this package.

   ```toml
   [tasks."verify:inboxproof"]
   description = "Verify Inbox reply and relay against the retained Raven corpus"
   depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
   shell = ".raven/raven builds run -- sh -e -c"
   run = "python -B tests/inboxproof/check.py"
   ```

   Add independent literal tests in scripts/migration/test_formal_routes.py
   and tests/native_raven/bootstrap.py. Pin task, shell, dependencies,
   single mandatory edge, actual child status propagation and exact
   automatic reason `imports quint-odin but is no program; raven verify runs no odin test`.
   validate_plan checks notices it sees and nonempty owners. Comparing
   only to its own dictionary misses omissions. Reject removed wiring,
   failing child, wrong owner/reason, explicit skip, missing/duplicate or
   substituted notice, overlapping build/replay, missing nested source
   and changed model variant. Compare configured dot and fresh listings
   by full identity before/after. Only ownership changes. Retain starter,
   unconfigured negatives, tracked coverage, dependency and runtime refusals.
   Donor prediction (exit 1, 1,154 parts, 27 skips, four unresolved) and
   earlier combined counts are not targets. Record actual failures and
   both downstream bootstrap commands as run or unreached. Require zero
   unresolved for final acceptance. Preserve dot discovery and the reviewed
   disjoint project execution, full model coverage and single group test.
   No second generation when the exact individual owner already covers
   the obligation. Keep unresolved partition work with shared integration.
4. **Shared launch last.** Record each parent and projected input delta
   under single-writer custody. Do not copy the donor launch.json or
   gate.py hash. Its formal_gates length 9707, mise baseline 011eeb54…
   and manifest 0726ab2f… depend on another tree. Keep launch blocked
   until all pins and shared owners settle. Reconcile eight stale links
   and any subsequent changes, retired paths, Python closure, formal
   inputs, actual exports and edges for seven graphs on each Darwin
   architecture, packed asset, task baseline and checksum together.
   Preserve the frozen reader and its 179-second bound. Require separate
   formal, current native, installed and independent production evidence.
   No partial activation or browser credit from route tests.

## Coordinator acceptance on the settled candidate

Use a complete clean Darwin checkout, prepared tools including system
OpenSSL, private build-root temporary HOME and TMPDIR/TMP/TEMP per AGENTS,
offline loopback only and private .raven products. Run focused Python
controls first (tests/inboxproof/test_check.py, tests/test_proof_dispatch.py,
formal route, origin, transcript and native bootstrap suites). Preserve
equal-count and reorder refusals, bad schema, missing audit, stale closure,
forged deltas, shortened tails, interrupted publication and cold/warm
origin controls. Then invoke `mise run verify:inboxproof` once in foreground
through the coordinator. This is the execution plan, not a request to
pre-run its children. For missing individual evidence use only the
existing scripts/migration/formal.py origin path.

* inventory.formal_plan() owns 23 ordered Producer records. For each
  tests/inboxproof/{reply,relay}.qnt require raven quint check, Rust
  quint test _run$ exports and anchored directed reports, seed 12345.
  Reply has 6 named + separate no_effect_retention_test + 28 directed,
  relay 5 + 9. Keep 35/14 declarations. Rust safe simulation per model
  uses 1000 samples, 100 numeric traces, 60 steps, seed 12345. Require
  ready veil install --check before exhaustive verify safe with definedness
  and Rust-first refute each predicate at seed 42, 20000 samples, 60 steps.
  Require actual holds and each violation witness. Keep all original
  bounds, history clauses, saturation and independent hook proofs.

| Named runs in order | Corresponding required violations |
| --- | --- |
| race, repair, cancel, lost, prefix, prune | noWinner, noRepair, noSilentFence, noLost, noSeenGap, noPrunedHead |
| fragment, pending, promotion, collision, room | noDraftLoss, noPendingRetry, noCleanupGap, noCollision, noRoomRetry |

* Retain original and amended generations separately. Review old and
  amended operands, proof logs and traces before dependent native changes.
  Reply keeps physical settlement after prune, zero for No_Effect,
  Torn on fresh damage, Log_Failed on reuse, Uncertain on append/sync
  ambiguity, ValueOver Conflict and preflight and abandon precedence.
  Relay keeps the original probes plus three explicit reconnects (fragment
  21→24), changed body versus signed-only collision, Room identity and
  expiry, draftPrior refusal, exact indexed seen recovery, witnessed
  promotion and cleanup. No implicit retry. Retain all repair controls.
  Historical alignment allows only prune rows 11–14 journalSettled and
  alternate row 20 result changes across seven complete reply paths.
  Keep the separate Rust seed 12345 anchored torn_archived_inputs_test
  export in products/history, never replacing seeded sim/0. Require
  main.inboxproof_history on 61,12,11,21,20 in order with derived inputs.
* Existing typed boundary in Darwin package main is
  `inboxproof_load_itf :: proc(t: ^testing.T, root: string, spec: Inboxproof_Trace, a: mem.Allocator, replay := false) -> (int, bool)`.
  Inventory decodes, replay applies only decoded actions through production
  operations and compares independent observations. Trace owner destroys
  q.Trace before backing expires. Borrow rows synchronously, copy retained
  data, release once with original allocator, unregister callbacks and join
  workers before teardown. No new exports, live admission, registration,
  armed recovery wiring or claim of external delivery.
* Default opt-in stays false. Require ordinary checks plus the driver's
  single vetted test build per mode, NOKO_INBOXPROOF=true, one test thread,
  fatal bad memory, state logs, dependency export and sealed inputs.
  Keep all inventory.NATIVE selections (schema, owner-publication,
  reply-base, reply, draft, TLS expiry, owner-recovery, cleanup including
  truncation, relay and transport). Require exact ordered inventory and
  replay markers separately for 211 files/12,394 rows, named lengths
  17/17/14/16/18/15 and 24/24/25/18/6, two sets of 100×61, 8 MiB
  per-file limit, four closed lanes under products/T. Preserve allocation,
  rollback, sync, sanitizer and importer gates.
* On that same binary and corpus with fresh fixtures require exit 1
  separately for duplicate_send (lost 11 reopen posts 1→2),
  early_promotion (prefix 10 seen cursor Prior→Candidate),
  dropped_pending (pending 5 prepare pending present→absent) and
  nonexistent (unknown inboxproof mutant). Require exact first live
  error, enclosing target where applicable, failed selected test,
  footer rules and checked child receipt. Only unknown may precede
  Running. Reject echo alone, fixture errors, timeout and crashes.
  Unset selector and require full restored success.
* Separately retain verify:events-emit-serve sources and redispatch named
  runs, safe 2000×20 and replay 100×20/100×32 seed 12345, early_commit,
  shared_cursor, skip_grant, after_stop, skip_authorization and reissue
  exact failures and restores. Keep runhost, webhooky, signed TLS and
  hook intake checks including lost_reply_retry_is_identity and
  checkpoint_never_ahead. Require `python3 -B tests/event_reply_worker/check.py CLI RUNNER NEW_WORK`
  with witnessed, admitted, projected, activated, fenced and response
  exits 86, reap, POST counts, session, history and unarmed cursor checks.
  Keep denial, observation, rejection and lost-response controls.
  Reopen tests do not establish per-row process death.

Require fresh exclusively published and revalidated stage.json, unchanged
clean HEAD and policy, exact commands, origins, closures, products, logs
and terminal exit zero. Record complete log paths and numeric exits for
each check including negatives. Reuse only intact passing origins with
identical transitive inputs, arguments, tools, pin and policy. Keep native
replay separate. At most two heavy jobs machine-wide including builds,
long jobs last, 180 seconds per search unless justified and recorded.
No identical timeout retry, one isolated system-kill retry, Java only
after documented native no verdict for one named model with teardown.
Missing engine, incomplete log or unreached check stays open. Default
-o:none only. Preserve test:release with ODIN_CHECK_RELEASE=1 adding
-o:speed and all optimized obligations. Reserve full mise run test for
final integration, once per checked version, never in review.
