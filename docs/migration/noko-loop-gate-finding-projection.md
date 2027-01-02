# Committed findings for loop sessions

First design against `8560d038`. Implementation waits for Neon approval.
This replaces only the temporary refusal for recorded gates in
`noko-loop-baseline.md`. Keep the grant, projection and publication rules in
`noko-loop-read-commands.md` and `noko-graphql-loop-evidence.md`.

## Evidence and scope

At `a5e62e1a`, `src/commands/session/loops.rs` delegates findings to
`session/baseline.rs`. It flattens blocking findings across decisions without
a policy filter. `src/composition/graphql_views/loops.rs` scopes the snapshot
and pairs execution receipts with accepted output in execution order.
`tests/integration/cli_list_envelopes.rs` checks the first finding ID.
Keep that envelope and the separate gate checks in `cli_session_loop.rs`.
The filters below are local additions.

The data already exists. In `runhost/review.odin` a rejected Review stages
the canonical set or its destination tagged form through `review_stage`.
The committed `runstate.Review_Record` binds the Complete event, closed
ticket, attempt, output and Review_Evidence including findings_ref and
findings digest. The host receipt pins the binding, revision, chain and
terminal state. Neither the receipt alone nor the latest repair input
describes earlier visits. Keep both set formats and all old journals.
No migration, new writer, side table or scan of staged blobs is needed.
Keep pinned Hako SQLite and odin-graphql unchanged. No Turso.

## Checked result

For one granted session let G be the ordered gates from `loopviews.project`
after full replay. For each rejected Review in G require exactly one
validated nonempty set from its own successful Complete. Passed Review and
accepted Accept require no set and contribute zero rows. Verify, Repair,
failed closures and other events never contribute. Keep rejections even
after repair, acceptance or convergence. Never infer findings from status.

On success return exactly the stable filter of the concatenated sets in G
order. Within each visit keep canonical encoded tuple order and the writer's
deduplication. Preserve equal tuples across visits. Validate the entire run
before selection can justify success. Missing required evidence, invalid
evidence and lost confirmation have no result, even for an excluded visit.
Only a confirmed empty projection yields an empty array.

* Keep `noko loop findings ID --root PATH --definition HEX --grant ID@REV`
  with exactly the demanded grant. Add optional single `--gate review|accept`
  and `--severity low|medium|high|critical`. Match the pinned role and exact
  severity together. Omission means all. Accept selects no blocking tuples.
  Reject duplicate, missing, unknown or misplaced options before IO with
  exit 2. Keep other verbs unchanged and update findings help.
* Exit 0 writes one compact JSON object with array `findings` and LF.
  Map the stored tuple to the historical BlockingFinding vocabulary in
  fixed key order. Use `filePath` from location, `id` from rule, `message`
  from defect and `severity` from the lowercase enum. These are local
  identifiers and defect text. Omit unrecorded line and evidence references.
  Preserve exact UTF-8 and JSON escaping. Refuse unrepresentable text
  without altering the validity of old summary reads.
* Exit 1 on read or publication failure. Keep fixed diagnostics and empty
  stdout on refusal. Distinguish absent session or missing referenced blob
  from corrupt bytes or inconsistent records. Keep stale, busy, grant and
  ownership failures distinct. Report failed stdout writes even if the OS
  already accepted a prefix. Never print raw replies, proofs or private
  store details. Findings never opens the baseline database or mutates a run.

## One read path

1. Keep `loopbaselinecli.demand`, the shared reader lock, private file pins,
   receipt checks and `runstore.review_replay_image`. Add an opt-in bounded
   collector to that replay path for findings only. Preserve existing entry
   points. In `review_check_payload` reuse the bytes read by `review_reader`
   after key, output, size, hash, canonical and domain digest checks. Use
   `set_valid` for legacy and the body returned by `tagged_set_valid` for
   targeted records. Bind the destination separately from the reviewing
   gate. Never retry a failed tagged read as legacy. Preserve Missing_Result
   separately from Bad_Result for findings before the host folds errors.
2. Stage by record revision and ticket including step and serial. Decode
   the validated body once per read with checked little endian lengths,
   exact consumption and typed severity. Keep one private decoder beside
   the replay adapter. Do not duplicate canonical validation. Discard
   provisional rows if runstate replay, chain or receipt comparison fails.
   Match each group one to one with the projected rejected gate in order.
   Refuse missing, extra or misbound groups. Compare groups and bytes on
   the second read and final `loop_reader_confirm` as well as summary facts.
3. Use reader allocator storage only on demand. Copy before replay scratch
   reuse. Bound groups by LOOP_MAX_ROWS and each by MAX_FINDINGS and the
   existing set and field limits. Check sums, products, offsets and escaped
   output capacity before allocation or narrowing. Borrow views until
   reader close. Stage independently owned JSON, check writes, use the
   existing batch fence and settlement, then require successful close
   before stdout. Wipe and release on every exit including late failure.
4. Keep selection and refusal pure in `loopbaseline` over typed inputs.
   Keep IO in runhost and runstore and JSON in loopbaselinecli. Keep
   Loop_Facts, loopviews summaries, GraphQL schema, baseline rows, diff,
   regress and counts free of finding text. Preserve package guards and
   check imports from an external consumer. No provider or store imports
   in the pure decision.

## Acceptance after approval

* Extend the private `tests/graphql_loop_views/fixture` production
  `runhost.review_execute` path with synthetic hooks and driver. Commit
  legacy and targeted visits, close the producer and reopen in separate
  real CLI processes. Vary IDs, definitions, tuples and destinations.
  Assert exact JSON, order, duplicates across visits, all severities,
  escaped text, combined filters, no match, no gates, pass only and a
  repaired run retaining earlier findings. Replace the obsolete 701
  unsupported expectation in `tests/loop_baseline/cli.py` with a confirmed
  empty array. Assert one finding for 702 and both visits for 705. Keep
  a separate refusal for genuinely unavailable evidence.
* On the same sessions exercise loop gates, list and stats, actual GraphQL
  queries including diff, SQLite baseline set, reopen, show and regress. Assert
  unchanged decisions, counts, ordering, scope and absence of tuple text.
  Remove a required set, truncate or swap it, change a tag, digest or
  receipt and corrupt a later excluded visit. Require consumer failures
  without partial success. Exercise malformed canonical bytes with valid
  outer hashes to reach inner checks. Include stale and extra grants,
  busy lock, replacement before confirmation, allocation and output
  failures. Compare files and baseline state before and after read attempts.
* Prove in Lean by induction over ordered visits that successful publication
  equals the stable concatenation and filter above with multiplicity, and
  that any invalid required group or failed fence prevents publication
  regardless of filters. Use an independent list specification, no admits
  or new axioms. File validation and memory safety remain native obligations.
* Add deterministic Quint witnesses for repeated visits, zero results,
  excluded corruption, wrong binding and late fence loss. Record init,
  operation and inputs. Replay typed inputs through the production Odin
  decision from a separate package. Compare reason, ordered row identities,
  counts and publication after init and each step. Require a compiled
  mutant that treats a missing filtered set as empty to fail at the expected
  observable. Build failures do not count. Retain seed and minimized failing
  trace for a regression.
* Wire these checks into the existing three verify tasks reached by
  `mise run test`. Preserve historical tests, assertions, models, mutants
  and guards. Increase counts only for added tests. Run checked and
  optimized native consumers with bad memory fatal. Use pinned mise tools,
  private scratch per AGENTS and Raven outputs under `.raven`. Verification
  owns `verify:loop-baseline`, `verify:loop-cli` and
  `verify:graphql-loop-views` with final status and complete log paths.
  The coordinator owns integration. Neon checks hardcoding, readability,
  product behavior and proof and test integrity and reports gaps separately.
