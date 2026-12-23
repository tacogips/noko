# R5 memory snapshots, query freshness and retention

First design only. All checks remain open. Require explicit approval from
read-only design review before implementation. Extend [memory history](noko-memory-history.md)
under [runtime R5](runtime.md). Apply the no-loss and admission rules from
`ODIN-HANDOFF-memguard-design-index.md` and its retention plan lines 1–130.

## Authority and ownership

Keep every committed revision, parent, delivery and referenced byte forever.
This includes superseded values, tombstones and recreated keys in every scope.
Preserve exact retry, get, history and diff behavior. Any pruning needs a
separately approved contract. Only explicit GC may remove unreachable blob rows.
No automatic maintenance, filesystem sweep, vacuum or changes to other stores.

* `odin/memory` owns pure snapshot, freshness and collection decisions.
  Keep it usable without storage, clocks, CLI or providers.
* `odin/memory/store` owns private SQL, root validation, hashing and transactions.
  Use the pinned Hako SQLite archive and existing publication path.
  Borrow requests through return. Copy column views before stepping.
  Return caller-allocated pages with one destroy operation. Free partial
  results, finalize statements, roll back open work and close handles on exit.
* `odin/memorycli` parses and renders the new memory verbs. Extend only memory
  help and its `odin/operator` discovery entries. Keep existing dispatch.

Accept exact MEM1 v1 unchanged. Only put can initialize a store.
The first explicit snapshot, stage or rebuild on v1 installs v2 in the same
`BEGIN IMMEDIATE` transaction as the operation. Keep both base tables intact.
Add strict tables for manifests and members, pins, active outputs, blob times,
projection and watermark. Index digest references. Validate exact DDL and
version together. Reject partial, foreign or unexpected schemas. Never guess
legacy timestamps. Old binaries must refuse v2. Test new binaries on both.
Keep foreign keys, FULL sync, rollback journaling and the one second busy bound.

## Observable contract

Each line follows `noko memory`. Require `--store DIR` on all commands and
`--scope S` except on database-wide rebuild and GC. Reuse history identifiers,
byte limits, canonical numbers, diagnostics and standalone help. Page limits
are 1 through 100. Cursors are exclusive. Reject duplicate or extra options.

```text
snapshot --id I
snapshot-get --id I --key K
pin --id I
unpin --id I
stage --id A
release --id A
rebuild
query --limit N [--after K]
gc --dry-run --limit N [--after HEX]
gc --apply TOKEN --limit N [--after HEX]
```

* Capture all heads in S including deleted keys in one transaction.
  Bind (S,I) permanently to a sorted manifest of key, version, state and
  digest. Store count and SHA-256 over a versioned length-delimited encoding
  including scope and ID. Verify completeness against the seal and exact
  revision links on use. Same capture retries return the seal. Changed
  recapture conflicts. Snapshot-get returns exact verified live bytes after
  reopen. Missing and deleted keys fail. Pin sets a durable flag on that
  manifest. Unpin clears it idempotently. Neither releases snapshot bytes.
  Unknown IDs fail. Never replace a changed or corrupt manifest.
* Stage reads bounded stdin like put. Publish verified bytes before inserting
  an active (S,A,digest) root in the same commit. Return the digest.
  Record creation time for newly staged blobs from a checked UTC clock.
  Identical active retries succeed. Reject changed reuse. Release ends only
  that output and reserves the ID against reuse. Keep a released marker
  without a blob reference for retries. Never expire an active output.
  Hold it through publication or explicit abandonment. Ordinary writes
  already hold the writer lock from before blob insertion through commit.
  No pending bytes may escape that transaction without a durable active root.
* Rebuild while writers are stopped by the same writer lock. Stream verified
  committed revisions in binary scope, key, version order. Replace the head
  projection and persist its watermark atomically. Use the revision count
  and SHA-256 of all framed revision fields including delivery as the mark.
  Every fresh v2 append clears validity in its commit, even for equal bytes.
  Rejection, retry and rollback preserve validity. A stopped rebuild exposes
  only the previous committed state until a complete rebuild succeeds.
* Query uses one strictly read-only transaction. Recompute the mark and
  compare the full projection in both directions with verified heads,
  including tombstones, before returning a page. Accept the linear check
  cost for this slice. Reject absent, stale, extra, missing or corrupt data
  without output, fallback or repair. Emit live keys in binary order with
  tab-separated version and digest. Rebuild can replace damaged derived
  rows only when source and schema verify. Base reads ignore the projection.

Use lowercase hex for digests and tokens. End text rows with LF.
Pin, unpin and release succeed silently. Rebuild prints the watermark digest.
Exit 0 on success, 2 on usage before open and 1 on operational failure.
Validate before output. A broken stream may leave a prefix after commit.
On lock, allocation, overflow, validation or IO failure abort pending work.
On uncertain commit reopen through SQLite recovery and inspect committed
state before retry. Never discard journals or infer success from a blob.

## Collection admission

Dry run opens read-only. Never create a file, sidecar or table, recover a
hot journal or change a flag on read-only paths. Refuse required recovery.
Scan at most N blob rows in digest order after the cursor. Bound materialized
bytes by N times 65536. Use indexed existence checks across all scopes.
Emit candidate digests then a tab-separated summary of last scanned digest
(`-` for none), candidate count, checked byte total and plan token.
Advance even across fully protected pages.

Protect every revision digest, every snapshot member regardless of pin,
every active output and every pending publication. Unknown ownership,
incomplete root evidence or corruption blocks deletion. Keep missing,
unknown or future creation times. Age alone never permits collection.
Require verified size, bytes and digest and absence from the entire root set.
Use no query index as reachability authority.

Bind the token by framed SHA-256 to store identity, cursor, limit, scanned
identities, sizes, timestamps, content hashes, protection decisions and
candidate list. Include a checked durable generation advanced on every
root or blob change including pin transitions. Apply takes the writer lock
before replanning. Require an exact match. Revalidate the pinned directory
and database against their names, owner, kind, modes, device and inode.
Reject links, substitutions and unsafe sidecars. Check candidate identity,
time and all references again immediately before guarded deletion under
that same transaction. Require one affected blob per candidate. Delete its
time record atomically. Abort the whole batch on drift or uncertainty.
Return the admitted summary after commit. A dry run grants no deletion
authority on its own. A competing writer either commits first and invalidates
the plan or waits or fails busy and must verify or republish bytes on retry.

Legacy automatic scheduling, age and quota eviction, snapshot rotation,
session family locks and tombstones, message and log cleanup, handovers,
Git refs, config discovery, disposable caches and external artifact cleanup
remain unimplemented. No claims about reclaiming disk space or hostile
same-owner modification. Scope is a namespace within one trusted owner.

## Acceptance and proof

1. Run a pinned Lean theorem on finite blob and reference maps. Given a
   complete root union, resolving immutable bytes and stable writer exclusion,
   prove deleting any admitted batch preserves every rooted lookup and all
   revisions, receipts and manifests. Prove stale admission leaves state
   unchanged. Exercise empty, shared and mixed batches. No admits, sorry or
   new axioms. Native tests establish SQL completeness, locking and recovery.
2. Check Quint with two scopes, shared bytes and competing writers. Require
   deterministic ITF witnesses for capture, changed capture, pin, repeated
   unpin, stage, release, pending append, invalidation, interrupted rebuild,
   corrupt query, plan drift, protected refusal, successful deletion and
   crash before and after commit with reopen. Record init and operation
   inputs. Replay from an external Odin consumer through the actual production
   decisions. Derive effects from inputs and actual outcomes. Compare roots,
   bytes, history, receipts, manifests, mark, query results, candidates and
   outcomes at init and each step. Require observed mismatches for mutants
   ignoring historical, foreign, pinned or active roots, admitting stale
   plans or indexes, overwriting snapshots or publishing before commit.
   Preserve seed and shrink reproducible failures into tests.
3. Run real debug and `-o:speed` CLI processes in both suites of read and
   maintenance cases. Check exact streams, statuses, independent hashes and
   reopened SQL state. Start with v1. Capture two keys, update one, delete
   and recreate the other. Verify old bytes, tombstones, wrong scope, changed
   ID refusal, pin across restart, double unpin, old delivery replay and diff.
   Exercise empty and binary values, paging, help, discovery and malformed flags.
4. Rebuild, query, append each mutation kind and require stale refusal until
   rebuild. Stop update and rebuild mid-transaction and after commit before
   reply using test-only process barriers. Recover and verify exact old or
   new state. Alter mark, omit a row, add a row and change a digest with
   matching count. Verify refusal and byte-identical files and directory
   entries on query and dry run. Repair only by explicit rebuild.
5. Stage unique bytes, reopen and prove active protection. Release and show
   the actual blob disappears only on apply. Race a separate writer claiming
   those bytes before admission and while GC holds the lock. Exercise both
   orders including a paused blob insertion. Keep a second digest shared
   across scopes and historical only after deletes. Verify it always survives.
   Change pins, manifest, path identity and timestamps between plan and apply.
   Test future and unknown time, wrong owner via injected stat evidence,
   links, bad schema, busy timeout, disk failure and process loss after first
   deletion and after commit. Require all or none on reopen. Use no sleeps.
6. Track allocations and handles through success, failed allocation and
   rollback. Compile a small importing consumer exercising public operations
   and destruction. Require negative probes for private SQL helpers.
   Check transitive imports with the package design helper and inspect native
   linkage. Exclude providers and UI. Require pinned Hako without fallback.

## Implementation notes

These notes record choices the approved design left open. They add no new authority.

* Pure decisions live in `odin/memory/retention.odin`. SQL lives in
  `odin/memory/store/retention_darwin.odin`. The model is `odin/memory/retention.qnt`
  with replay in `odin/memory/retention_replay`. The proof is `odin/memory/proofs/Retention.lean`.
  Tests and the gate live in `tests/memory_retention`.
* Pin, unpin, release and snapshot-get on a v1 store fail as not found.
  Query on v1 fails as stale. Dry run and apply on v1 fail as not found.
  None of them installs v2. Only snapshot, stage and rebuild do.
* Query and dry run refuse any rollback journal with a busy status. A linked,
  foreign or wrongly owned sidecar is invalid. Write-lock holders and crashed
  writers are told apart only by recovery through a write open such as get.
* The primary scope of a blob is the smallest scope holding a revision of the digest.
  Roots there are local. All other roots are in the others set, including every
  root of bytes that only an output or snapshot names.
* A blob is collectable only with a creation time that exists and is not in the future.
  A missing or future time keeps the bytes. The time is also part of the plan token.
* Snapshot members are always revisions too. Only unit tests can see a dropped
  pinned or pending root. Replay controls cover historical, others, active,
  stale plan, stale index, overwritten snapshot, kept validity and early selection.
* Wrong-owner evidence is injected through a test-only stat hook that exists only
  with `MEMORY_FAULTS`. Disk failure uses a file size limit on a real child.

## Integrated MEM1 contract for review

This matrix governs coexistence with [scoped snapshots](noko-memory-snapshots.md).
It supersedes the separate upgrade rules. Keep history and both public
contracts intact. Only a successful operation in the last two columns
can install an extension.

| MEM1 user_version | Exact inventory | Scoped capture | Retention snapshot, stage or rebuild |
| --- | --- | --- | --- |
| 1 | Base only | Install scoped v2 | Install retention v2 |
| 2 | Base plus scoped only | Stay scoped | Upgrade to v3 |
| 2 | Base plus retention only | Upgrade to v3 | Stay retention |
| 3 | Base plus both in combined spelling | Stay combined | Stay combined |

* Base means the original strict `blobs` and `revisions` DDL including the
  unique delivery constraint of 1 through 128 bytes. Only put initializes a missing file
  or empty catalog with zero application ID and version, as v1.
* Scoped adds `epochs`, `snapshots` with epoch, expiry and manifest,
  `members`, `receipts`, `restores`, `restore_children` and `meta`
  with exactly one `restore_seq` row.
* Retention adds `snapshots` with seal and pinned flag, `snapshot_members`,
  `outputs`, `blob_times`, `projection` and `retention` with only row 1,
  plus `revisions_digest`, `members_digest` and `outputs_digest`.
* In v3 keep retention unchanged. Rename only the scoped header to
  `"scoped_snapshots"` including its reference in `members`. Use Hako
  ALTER TABLE RENAME with foreign keys enabled from scoped v2 and identical
  quoted CREATE text from retention v2. Add exactly
  `CREATE INDEX scoped_members_digest ON members(digest)`.

In one transaction compare the complete catalog against the original Hako
DDL constants by kind, name, owning table and byte-exact SQL, allowing only
the implied automatic indexes. Require exactly one matching inventory and
its MEM1 tag and version before dispatch. Cache one private format discriminator.
Reject every other combination including extra objects, altered constraints,
wrong indexes, missing metadata and either v2 relabelled v3. Never try DDL
to identify a format or repair a mismatch.

History works in place everywhere. Without scoped tables list reports
the scope revision count alone and inspect and restore report missing.
Without retention, query is stale and snapshot-get, pin, unpin, release
and either GC mode report missing. None installs tables. Use strict read-only
opens for probes, snapshot-get, query and dry run. Refuse journals untouched.
Keep history recovery. Only scoped lifetime observations with pins may need
a writer for the durable floor. Revalidate under lock after changing opens.

### Shared invariants

Before migration validate contiguous legal histories, deliveries, referenced
sizes and hashes, foreign keys and existing feature records. Under one
BEGIN IMMEDIATE preserve all rows, create only missing structures, set the
version, validate the target and publish the triggering operation together.
Seed new epochs from per-scope revision counts with zero floor and restore
sequence. Seed new retention with generation and count zero, invalid mark
and no inferred dates. Preserve existing floors, receipts, pins, counters,
times and projection state. Any precommit failure rolls back DDL, data and
version together. Reopen after uncertain commit and resolve by original identity.

* Bind root and binary scope before receipt lookup. Keep global history
  deliveries and scoped operation deliveries separate. Verify exact retries
  before CAS, reject changed tuples and never renew or reapply on replay.
  Same scope and ID may independently name both manifests. Verify each
  ordered seal, count, state, digest and exact source revision. Only retention
  accepts pin and unpin. Neither unpin nor expiry frees any member.
* Enforce scoped quotas and checked TTL at publication. Use the greater of
  trusted UTC and persisted scope floor. Persist advances before successful
  observation or expiry denial. At equality hide and deny fresh use forever.
  Only verified acknowledgements survive expiry for replay. No purge or rotation.
* A fresh ordinary append advances its scope once. Restore at current epoch
  appends only changed keys through history CAS and advances once even with
  zero children. Verify epoch equals ordinary revision count plus restore
  count. Check sequence, receipt, header, contiguous key-ordered children
  and canonical `.r<R>.<N>` revision links both ways including scope and key.
  Accept these private deliveries in verified scans and watermark framing
  only with matching records. Reject them from public input.
* With retention present advance generation once per commit changing roots
  or blobs, including capture, pin transitions, stage, release, nonempty GC
  and every fresh restore. Invalidate projection on any revision append,
  including restore children and equal updates. A childless restore preserves
  the mark. Rebuild and query retain full history and two-way head checks.
  Reject overflow atomically. Retries and refusals change neither counter.
* Extend collection evidence, token framing, locked recheck and SQL delete
  guards to both member tables wherever present. Include expired and unpinned
  rows, all scopes, restore sources and children, all historical revisions,
  active and pending bytes. Fail closed on broken ownership or links.
  Require every admission condition above including exact replan, identity,
  verified bytes, complete evidence, known nonfuture time and no roots.
  Never replace shared bytes or use projection as authority.

### Acceptance after approval

1. Resolve the five conflicts in place. Keep public imports and private Hako
   ownership. Dispatch `snapshot capture|list|inspect` by exact subcommand
   and `snapshot --id` by options in any allowed order. Reject hybrids before
   open. Exercise both help paths, restore, all retention and old history forms.
   Keep ordinal 78, Store_Write, private root, put-only initialization, key CAS,
   delivery replay, scope CAS and exact GC token conditions visible together.
   Preserve all 119 operations, doctor and unrelated host, usage and service work.
2. In the existing gated store and CLI suites run both orders on separate
   synthetic roots. Put alpha, create either v2, reopen and exercise it before
   adding the other with the same ID. Verify exact v3 and both manifests.
   Pin, share bytes across scopes, update to beta, add a key, rebuild and plan
   GC. Restore at epoch 3. Require alpha at version 3, beta at 2, a new
   tombstone, epoch 4, stale query and rejected old token. Rebuild, query,
   replay after reopen, test no-op restore, unpin, expire and release staged
   shared and unique bytes. Apply a fresh plan and prove only the dated orphan
   vanished. Recheck both histories, receipts, retention reads and foreign scope.
3. Inject wrong tags, partial and mixed catalogs, changed DDL, missing indexes
   or singleton rows, broken seals, members, epochs, child deliveries, output
   owners and blob bytes. Check refusal before effects, unchanged probe files
   and journals, rollback from both upgrades and exact reopened contents.
   Retain every schema negative including v3 on base alone. Also test an unknown version.
   Keep existing assertions and gate entry points, Lean proofs, Quint production
   replay, independent failure controls, allocation checks and debug and speed
   runs. SQL completeness and crash behavior require native evidence.
   Verification owns commands, exit statuses and complete logs. All gates remain open.

The original handoff below records the earlier standalone plan. For this
integration keep existing pins, tasks and verification commands unchanged.

## Integration handoff

After approval add scoped proof, model, replay, boundary, store and binary
tasks in `mise.toml`. Join in `verify:memory-retention` and include in `test`.
Keep memory-history proofs, gates, discovery and dependency gitlinks intact.
Merge only additive registry and task entries with parallel lanes.

Use locked mise tools offline. Fail on missing tools, witnesses or incomplete
logs. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP.
Separate run-specific build, trace, scratch and log paths under `.raven`.
Use synthetic private stores, isolated HOME and owned child processes only.
No personal data, secrets, providers, user workspaces, UI, network or services.
Run in foreground and reap children. Clean only owned scratch and temporary
paths. Retain evidence.

Verification owns the following commands and records each final exit and
complete log path. The coordinator runs `mise run test` on integrated sources.

```sh
git diff --check HEAD
mise run --jobs 1 verify:memory-retention ::: verify:discovery
```
