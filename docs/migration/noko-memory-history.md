# R5 durable memory and scoped history

First design. Explicit approval from read-only design review is required before implementation. All gates remain open.

## Boundary

Follow [runtime R5](runtime.md) and the source ranges in `ODIN-HANDOFF-memorycore-index.md`.
Keep the SHA-256 byte digest from digest, bounded compare and exchange from kvstore,
owner and content binding from write_intent, and parented revisions from schema.
Use a new private format. One SQLite transaction replaces the two intent slots.
Values are opaque bytes. JSON canonicalization and import of schema eight are outside this slice.

* `odin/memory` owns the pure decision and public request, revision and outcome types.
  Replay imports this package without SQLite, files, CLI or providers.
* `odin/memory/store` imports memory and owns schema, hashing, transactions and private C handles.
  Follow `odin/catalog/sqlite_darwin.odin` for the pinned Hako archive built by `build:hako-sqlite`.
  No system SQLite, Turso or network fallback.
* `odin/memorycli` borrows argv and streams for one call. Add one exact memory branch
  in `odin/cmd/noko` and discovery entries in `odin/operator`. Preserve other routes,
  including topics and knowledge. No shared tables or dependency changes.

Borrow request bytes through return. Copy SQLite results before stepping or finalizing.
Return owned results in the caller allocator with one destroy operation. On every exit
release partial allocations, finalize statements, roll back pending work and close handles.
Check sizes before conversion to C i32 and versions before signed i64 arithmetic.

## Public observations

These commands form one executable example. DIR is an existing private directory.

```sh
noko --help
noko memory --help
printf alpha | noko memory put --store "$DIR" --scope a --key k --expected 0 --delivery d1
printf beta | noko memory update --store "$DIR" --scope a --key k --expected 1 --delivery d2
noko memory get --store "$DIR" --scope a --key k
noko memory get --store "$DIR" --scope a --key k --version 1
noko memory delete --store "$DIR" --scope a --key k --expected 2 --delivery d3
noko memory history --store "$DIR" --scope a --key k --before 4 --limit 3
noko memory diff --store "$DIR" --scope a --key k --from 1 --to 3
```

Every verb accepts standalone `--help` without store access. Require each shown flag once
except optional get version and history bounds. Reject extra arguments. Scope, key and
delivery each match `[A-Za-z0-9_-]{1,128}` with binary equality. Use canonical decimal
integers through 2^63 minus 1. Only expected may be zero. Bound stdin at 65536 bytes
plus one overflow probe for put and update. Empty is live. Other verbs never read stdin.

Success exits 0 with empty stderr. Get writes exact live bytes without a newline.
Each mutation returns one LF-terminated row of tab-separated version, parent,
state and digest. Parent starts at 0. State is `live` with lowercase SHA-256 hex
or `deleted` with `-`. History returns these rows newest first, strictly below
optional before. Limit defaults to 32 and ranges from 1 through 100.
An exhausted page for an existing stream is empty. An unknown stream fails.
Diff emits the two rows in argument order then `same` or `changed` and LF.
Compare state and content independent of revision number. Both versions must exist
under the requested pair. In the example get returns beta then alpha. History
returns 3, 2, 1. Diff ends in changed. Current get now fails.

Use root conventions. Exit 2 for usage before opening storage. Exit 1 for missing
key or version, deleted get, conflict, invalid data, resource, lock or IO failure.
Emit one fixed `noko: error: ` diagnostic per category on stderr. Never echo input,
paths or SQLite errors. Verify the complete result before stdout. Handle short writes
and broken pipes. Output failure can leave a prefix and cannot undo a commit.

## Publication contract

Use a caller-owned 0700 root and fixed `memory.sqlite` with private 0600 files.
Reject unsafe ownership, links, substitutions and foreign formats without repair.
No default root or payload-selected paths. Only put may initialize a fresh database.
Serialize initialization and validate application ID, schema version and table constraints
before use. Allow recovery of an interrupted empty initialization on put.
Use bound statements, enforced foreign keys, durable rollback journaling and FULL sync.
Bound busy waiting to one second per operation. Fail closed on contention.

1. Identify a stream by the exact pair (scope, key). Its head is the greatest committed
   revision by indexed lookup. No row means version 0. Keep immutable rows keyed by
   pair and version with parent, operation, delivery and nullable blob digest.
   Unique delivery across this database makes the row its own receipt.
   Bind a pending decision to the exact pair and parent through publication.
   Reject a mismatched selection even if both heads have the same version.
2. Under BEGIN IMMEDIATE, resolve delivery before testing freshness. Match scope,
   key, verb, expected parent and exact value including presence. An identical retry
   returns the original verified row even after later commits. Any mismatch conflicts.
   Neither outcome changes history. Never expose the other scope's receipt.
3. For a fresh delivery require expected equal to the selected version. Put accepts
   absent or deleted only. Update and delete require live. Reject overflow.
   Append exactly expected plus one, even for an unchanged update. Delete appends
   a tombstone. Recreation compares against that tombstone. Never reset or reuse a version.
4. For live data insert the immutable digest-keyed blob first or verify existing
   length, hash and byte equality. Never replace it. Append the referencing row
   in the same transaction. Commit alone selects it. Tombstones have no blob.
   No other stream changes. Scope is a namespace within one trusted owner.
5. Read both diff endpoints or a page in one snapshot. Check types, bounds, parent,
   stream, state and referenced bytes before returning any row. Cap SQLite lengths
   before materializing data and check blob size before copying. Stream verification
   one blob at a time. Reject corruption without falling back to an older head.
6. A precommit interruption leaves the old snapshot after recovery. A lost reply
   after commit leaves the complete new snapshot. On uncertain commit report failure,
   reopen through SQLite recovery and resolve by the same delivery on retry.
   Never infer success from a blob or manually discard a journal.

Retain every committed blob and revision indefinitely. No pruning, orphan sweep,
cache lookup or background cleanup. This preserves active, pinned, shared and historical
references at the cost of unbounded disk growth. Disk full must fail safely.
Defer owner-bound disposable cache admission, commit invalidation, snapshot export,
index rebuild with a committed watermark and stale-index rejection. Before collection,
add durable active and pin roots, trace all references including in-flight outputs,
plan age and quota candidates, then recheck reachability and confined identity under
writer exclusion. Test active collection, replacements and future timestamps as in
retention and gc. No cache or collector coverage is claimed here.

## Acceptance obligations

* Prove a runnable Lean theorem over finite committed maps and pending publication.
  Assume all live rows resolve to matching immutable bytes. Show each accepted append
  preserves that invariant, increments exactly one matching stream and preserves all
  old rows. Show rejection and replay preserve state and reopen discards pending work.
  Run the pinned proof without admits, sorry or new axioms. Exercise empty, maximum
  and overflow decisions. Hash correctness and SQLite durability remain native obligations.
* In Quint use two scopes sharing a key, two values, contending writers and bounded
  revisions. Record init and each operation with inputs. Witness stage, append,
  crash on both sides of commit, reopen, stale compare, duplicate after advancement,
  changed delivery payload, delete and recreation. Check visibility, scope isolation,
  monotonicity and receipt uniqueness. Require deterministic ITF witnesses for each case.
  Replay inputs through the production decision from a separate consumer. Drive
  the same prepare, select and discard decisions used by the store. Derive simulated
  storage effects only from actual decisions and decoded inputs. Compare
  heads, history, published blobs, pending state, receipts and outcome at every step
  including init. Reject test mutants that select early, leak scope, accept stale writes,
  reset tombstones, append retries or promote pending work on reopen. Require actual
  mismatches. Keep seed and minimized reproducible failures under tests when promoted.
* Run the example and help through real debug and `-o:speed` noko binaries.
  Assert exact streams, statuses and independent hashes. Cover empty, NUL, limit
  and limit plus one, reordered JSON bytes, paging, same content, unknown versions,
  malformed flags, private modes, unsafe paths, wrong schema and broken output.
  Check a second scope with the same key and a second key in the same scope.
  Reject reuse of a delivery with any field changed. Retry d2 after d3.
  Reject stale put at zero. Recreate at 3 and verify version 4 and all prior reads.
* Race separate CLI processes on one private database with a start barrier.
  Distinct deliveries against one parent yield one append and one conflict.
  Identical deliveries yield two identical successes and one row. Verify independent
  scopes both advance. Reopen from a third process and inspect committed rows.
  Hold a reader snapshot across commit and verify fresh reads advance.
* Use test-only barriers in a store harness for process exits after blob insertion,
  after row insertion and after commit before reply. Reopen with the real CLI.
  Assert exact old or new state and one append after retry. Inject lock exhaustion,
  allocation and IO failures. Seed missing, oversized and altered blobs, including
  digest reuse with unequal bytes. Check rollback and tracked allocator and handle
  cleanup. Verify shared and historical blobs survive deletion and reopen.
  No production fault flags or timing sleeps.
* Compile an external public consumer and negative probes for private SQL helpers.
  Check transitive imports with the package design dependency helper and inspect
  native linkage. Require the pinned archive and exclude provider and UI imports
  from the memory packages. Keep existing package and discovery checks intact.

## Integration handoff

After approval add scoped proof, model, replay, boundary, store and CLI tasks to
`mise.toml`. Join them in `verify:memory-history` and include it in `test`.
Use locked mise tools and fail on any missing prerequisite or witness.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Create `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP.
Use separate run-specific build, trace, log and scratch directories under checkout
`.raven`. Confine synthetic stores, process fixtures and isolated HOME to scratch.
Use no live data, providers, secrets, user workspaces, GUI, listeners or services.
Reap all children. Clean only owned scratch and temporary paths. Preserve evidence.

Verification owns `git diff --check HEAD` and `mise run --jobs 1 verify:memory-history`.
Record final exits and complete log paths for both. Incomplete logs cannot pass.
The coordinator runs `mise run test` on integrated sources. Merge only the additive
dispatch, registry and task entries alongside parallel lanes. Keep gitlinks unchanged.
