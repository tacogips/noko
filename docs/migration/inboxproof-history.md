# Inbox reply history v1

## Acceptance invariant

For each archived first difference, require both an independently audited
old failure on the original path and fresh agreement of production with
the reviewed transitions on the identical ordered inputs. Require the same
pair for the shortest failing **prefix**. Compare from init, including
every earlier field. Keep the full paths through their last rows. A prefix
never discharges a full path. The normal generated inventory and all its
checks remain independently necessary.

This proposes how to discharge the two HISTORY_BLOCKERS in
[check.py](../../tests/inboxproof/check.py) under
[inboxproof-repair](inboxproof-repair.md) and
[proof-dispatch-integration](proof-dispatch-integration.md). Both remain
open. No state machine, algorithm, model, proof, expectation or production
change. The historical discrepancy is between an old oracle and native
observation. Do not claim a native behavior change.

## Evidence to reconcile

The following SHA-256 values come from the supplied descriptors. Verify
against bytes at intake. Columns refer to separate generations.

| Object | iprun1 | iprun3 |
|---|---|---|
| Raw manifest | `6bfd9e9635639788f9ea28f9f052a5d3cc77efb448b06dd916ffb1e9d8e52339` | `0ec4946e42f81c339fa2019f55107359e51d603f489c2b27bdad06d60f6c8e61` |
| Original log | `b302dcf4d6d60f9aff2bfbe8a3d056452cf71476bf51e224bab2b12b5ef953e8` | `3d9c2269ba75dd5fa7c34893277f934babda65719ab728df2c57e6f8cca6043f` |
| Original failing ITF | `3651f2002425d99c727f25593575090341e94cbc14fa08ef8a76cd3013791d6a` | `68fb9af999eb6241d8234c88d93741e4c276501433d43504fd0f4adb32c7e0eb` |
| Reproduction log | `598f24ccef9020003c7ba534b9343863c61d8fecb6acb7b99800d07fb47a2c7f` | `8102c9d0593042ee51b679827aadcdf65636635caf287a9816634534f9f9c0d0` |
| Original replay runner seed | 432658166542500 | 435443253262750 |

Both original logs show successful inventory of 211 files and 12,391
rows, then one failed main.inboxproof_replay. Store originalExit as
mandatory JSON null for each. Neither log records its numeric exit.
The separate retained executions each report integer exit 1 using the
iprun1 probe associated with `9043ef83aec12cb9a7ae9745dfc86fcfaa6955b5`
(52,743,304 bytes, SHA-256
`15998cc163922082ba2948df8e6e06fc95463a4ea71ac924642c78e8443a5e9a`).
Do not infer the identity of an unretained original executable from this.

Require these exact first comparator diagnostics, zero based, in order
after the indicated completed reply files.

* After race, repair, cancel, lost and prefix (17, 17, 14, 16, 18),
  `reply/named/prune_run.itf.json row 11 prune field journalSettled expected false actual true`.
* After those five and prune (15),
  `reply/sim/0.itf.json row 20 project field result expected "Uncertain" actual "Torn"`.

Check the matching failure location, terminal failed name and summary,
including the diagnostic repeated in the summary. Reject earlier errors,
extra completions, success markers for replay, fixture failures and
truncation. No old verdict on later fields, suffix or relay. Predictions
in reports remain predictions.

The incoming selection contains manifests, logs and selected products.
It does not contain two whole old trees, every origin or a probe.
The supplied paired.json describes the ipcompare2 inventory digest
`b62261d852ccc3eb3d77183e7ec0299986574de09e75f9db96ef76607b782ac9`.
Its current inventory and pass records report exit 0 at ac57a619,
211 files and 12,394 rows, with a directed replacement at sim/0.
Keep its generator revision, paired inventory revision and consumer HEAD
separate. This supports the proposed alignment only. Neither that replay
nor the incoming helper scripts can authorize a candidate.

## One independent custody audit

Before accepting v1, have an independent reviewer check the retained
coordinator evidence against the pins above. Read intact results first.
Never execute incoming scripts, follow manifest paths as authority, select
an executable from a receipt or repeat a historical search.

1. Reconcile each exact tree against its original source roster, ordered
   inventory log and manifest. Check all 6+100 reply and 5+100 relay
   names, byte sizes, hashes, schemas, consecutive indices, row counts
   and totals independently per generation. Preserve both entire trees
   unchanged in custody. Verify all four origin joins per tree against
   authenticated producer records, including complete streams, successful
   exits, fingerprint inputs, model and imports, versions, Raven pin,
   literal argv, Rust backend, seed 12345 and bounds. Reply sources are
   b5e2619b and ddde9024 respectively, relay 393406b9 in both. Match
   every product by name and digest. Keep inventory, runner and generator
   seeds distinct. Check the retained probe provenance, execution records,
   before/after hashes, logs and exact earlier agreement for both full
   failures. Reuse the two intact reproductions.
2. Independently recompute the seven comparisons below from source bytes,
   including the five earlier files obtained from custody. Join the
   paired inventory to actual origins, both ipcompare2 logs and records,
   probe and product descriptors. Confirm the alternate came from
   torn_archived_inputs_test, with recorded ITF digest
   `5ef3cdb136dc86a5b245e96411aacd29bd835d3cb446173338eb8aea46111de4`.
   Preserve the original random product separately. Audit every old
   input through the failure in execution order and every row of each
   affected file, including its unexecuted suffix. The other inventory
   entries establish custody and preflight only.
3. Complete the missing prefix experiments below. Retain raw records,
   full log paths and final statuses in private evidence. Review the
   deterministic portable projection against those originals, including
   all path substitutions. Record a versioned independent audit receipt
   binding the exact evidence manifest digest, obligations, outcomes and
   review record digest. Pin the reviewed receipt independently in source.
   Missing bytes, unverified joins or pending review leave the gate open.
   Reaudit changed historical evidence or rules. A new consumer alone
   requires fresh current execution, with no repeat of the old audit.

## Prefix experiment

For prune take states 0–11 inclusive and for Torn 0–20 inclusive. Preserve
the original envelope, indices and every retained value. Encode derived
ITF deterministically as UTF-8 JSON with sorted keys, compact separators,
no nonfinite numbers, and one LF. Pin the 12 and 21 row failing files
and derive the 11 and 20 row predecessors identically. Require exact
structural prefix equality to the independently hashed originals.
No deletion within the path, reindexing, state synthesis or replacement
by a fresh admission. Minimality here is by truncation only.

For each old prefix use a separate private copy of its original 211 files,
changing only that file at its exact relative path. Use the pinned retained
probe with `-tests:main.inboxproof_replay`, absolute NOKO_INBOXPROOF_ITF,
isolated offline fixtures and no mutant. Check the complete tree before
and after, require exit 1 and the same earlier completions and first
diagnostic as the full failure. This exercises the actual old decoder,
fixture and comparator. The old loop stops at the first difference.
Its successful comparisons through the preceding row in both runs
establish the lower boundary. Also run the predecessor copy and require
its exact successful per-file completion before any later failure.
The old driver continues over the corpus. Record its actual terminal
status and account for any subsequent failure independently, never count
a failed suite as a pass. Reject unexplained errors, kills or partial logs.

For the after side take corresponding prefixes and predecessors from
the authenticated amended full witnesses. Require the same input words,
the exact differences below and clean real production replay on fresh
fixtures for each, including both full cases. Retain the initial after
records with the audit and repeat current comparisons every gate.
Keep the independent fresh committed and ownerless New plus lookup tests.

## Portable regression

Limit implementation to tests/inboxproof/{inventory.py,check.py,history.py,
test_check.py,regressions/v1/} and one additional opt-in test in
odin/cmd/noko/events_inboxproof_darwin_test.odin. No shared dispatcher,
routing, workflow, vendor or generator changes.

* Check in the seven synthetic historical reply ITFs byte for byte under
  their case and original relative names, plus the two minimized old
  ITFs under separate prefix roots. Keep the five earlier named files
  only once. Include a closed, versioned evidence manifest, audit receipt
  and small complete portable log transcripts. For logs containing local
  paths replace only audited path prefixes with fixed tokens. Preserve
  line order, diagnostics and terminators. Bind raw and portable lengths
  and digests separately. Keep sensitive originals private. Never claim
  a portable transcript hashes to the raw log.
* Include two compact ordered tables of all original relative names,
  lengths, rows and SHA-256s, the four origin descriptors per case,
  raw manifest and receipt pins, probe identity, logical argv, statuses,
  log descriptors, prior completions, prefix recipes, paired provenance
  and exact deltas. Bind private records by digest and logical ID.
  No absolute paths, binaries, archives, real data, secrets or copied
  generated corpus. A clone can verify the regression bytes, transcripts
  and reviewed commitments. Only the custody audit can authenticate
  omitted raw material.
* inventory.py freezes the exact roster, case pins, expected differences
  and manifest and audit SHA-256s outside the bundle. history.py validates
  bounded canonical relative names, regular single-link files, closed
  directories, exact sizes and hashes and strict typed schemas. Reject
  aliases, traversal, duplicate keys, unexpected fields, bool as integer,
  malformed bigint, missing or extra entries and unsupported versions.
  Snapshot privately and recheck source and snapshot before and after use.
  No dependency on incoming files, historical Git objects, cache or network.

Compare typed states including index, row.op, ordered args, row.id,
row.result and every s field. Validate ITF envelope separately, allowing
only reviewed generator metadata variation across generations. Require
one-to-one alignment from init, no inserted steps and exactly this entire
set of changes. Differences are between model products, distinct from
the two observed native failures.

| Old source | Current witness | Allowed and required differences |
|---|---|---|
| iprun1 first five named | same five named | none |
| iprun1 prune_run | prune_run | s.journalSettled false to true at 11, 12, 13, 14 only |
| iprun3 sim/0 | torn_archived_inputs_test | row.result Uncertain to Torn at 20 only |

Pruning removes terminal authority while retaining physical proof.
Fresh damage reports Torn. Preserve all 61 rows including conflicts
7/12, New 15, lookup 16, recovery 17, crash and Reserved reopen 19,
Unrecorded 21, Stopped 22, Conflict 23, pending retained 24, failed
reuse 27/29/30/32/34, Duplicate 28 and failed reopens 39/43/47/51/55/58
through the tail at 60. Never patch expected values to obtain a pass.

## Recurring dispatch and publication

1. Keep all 22 existing producer signatures and add exactly one managed
   named export through the same formal origin route. Use
   `quint test tests/inboxproof/reply.qnt --match ^torn_archived_inputs_test$ --backend rust --seed=12345 --out-itf {output}/{test}.itf.json`
   as literal argv. Require that sole passing test and a single 61-row
   TraceSet with row,s. Reuse an intact identical origin under normal
   policy. Keep the original directed selection too. Put the four normal
   product lanes under products/T and this export under products/history.
   Update whole-tree Use roots and freeze_corpus relative to T. Account
   separately for the exact fifth lane and reject any other. Never replace
   the current seeded sim/0 or alter its 211-file consumer.
2. Compare all seven full products as above. The standard baseline and
   restoration already execute the six current named files. Bind those
   exact completions to the history record. Add main.inboxproof_history
   to the checked declaration roster and command plan per mode. Give it
   the history lane as a whole Use and a separate private root of four
   derived current prefix/predecessor files bound as command inputs.
   Bind their sources to the checked named and alternate descriptors
   and recompute their derivation at consumption. Require closed roots,
   exact names, no mutant and fresh fixtures. Call inboxproof_load_itf
   with replay=true on each using reply and the actual relative filename.
   Use existing arena lifetimes, strict decoding, production apply,
   observation, comparison and checked cleanup. Only decoded operands
   drive operations. No special comparison mode. Require exact native
   terminal success, ordered per-file markers for 61, 12, 11, 21, 20
   and a separate five-file 125-row completion. Reject missing, extra
   or mixed markers. Keep normal loopback and all standard tests intact.
3. Include the validator, pinned bundle, snapshots, alignment and derived
   descriptors in dispatch inputs or command inputs as appropriate.
   Bind every mode to its current build, dependency closure, tools,
   fixture configuration, argv, logs and numeric exits. Preserve ready,
   all proofs and controls, 29/9 directed cases including retention,
   both safe simulations and exhaustive checks, eleven refutations,
   native suites, inventory and replay 211/12,394, three exact mutant
   failures, unknown selector and clean restoration. Preserve separate
   source mutants, cuts and all external integration obligations.
4. Replace the unconditional incomplete return only after these checks
   exist. In a new evidence directory per invocation revalidate the
   current dispatch completion, readiness, corpus, origins, closures,
   audit pins, alignment and all current results against the same clean
   HEAD and policy immediately before publication. Write a single fresh
   versioned stage.json binding those descriptors and exact required
   labels, with no blockers, exclusively and durably. Reopen and validate
   before exit zero. Accept only that invocation's complete aggregate
   and successful exit. A child receipt, stale stage or diagnostic run
   cannot authorize success. On any error return nonzero, preserve logs
   and identify unresolved obligations without publishing acceptance.

Exercise cold clone and warm origins, damaged pins and logs, invented
original exit, swapped generations, wrong first failure, missing audit,
shortened tail, changed argument or extra delta, forged prefix, seeded
substitution, skipped native history, stale closure and interrupted
publication. Require failure even with intact formal receipts. Coordinator
owns execution, scoped checks, safety and independent review. Full project
testing remains for final integration. This design records no new verdict.
