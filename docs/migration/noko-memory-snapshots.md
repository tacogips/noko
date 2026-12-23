# Scoped memory snapshots

First design. All gates are open. Require explicit approval by read-only design review before implementation. Keep the [history contract](noko-memory-history.md) and its independent gate.

## Authority and interface

The caller controls a private store. The selected root and one explicit scope are the authority for this call. This assumes a trusted local owner. It provides no authentication between users of the same owner account. Bind the selection separately from the request. Check binary equality before lookup, including retry. Never derive authority from a snapshot, enumerate scopes or accept a second root. Scope every join, count, cursor, receipt and write. A foreign ID looks missing.

Each form below also requires `--store DIR --scope S` once.

```text
noko memory snapshot capture --id I --expected E --delivery D --expires-at T
noko memory snapshot list [--after I] [--limit N]
noko memory snapshot inspect --id I
noko memory restore --id I --expected E --delivery D
```

Use history identifiers and canonical nonnegative signed 64-bit decimals. T is absolute UTC Unix seconds. Reject duplicate, missing, unknown and extra arguments. Never read stdin. Standalone help and usage errors open nothing. Extend memory discovery and help in place. Keep operator ordinal 78 and existing commands.

Emit ASCII tab-separated rows with LF. List starts with `epoch E` as two fields even when empty. E is the current scope revision for CAS. Follow with active headers in binary ID order strictly after the cursor. Default to 32 and allow 1 through 100. A header gives ID, captured epoch, expiry, entry count and lowercase manifest SHA-256. Capture returns the header. Inspect returns the header then binary key order rows of key, source version, state and digest using history spelling. Restore returns ID, expected epoch, committed epoch and changed key count. Never print values. Each read sees one transaction. Pages across calls can change.

Use history exits and fixed diagnostics. Usage exits 2. Missing, expired, revoked, conflict, corruption, unsafe paths, clock failure, busy, resource and IO errors exit 1. Validate the complete result before stdout. Never echo input, SQL or foreign metadata. Success exits 0 with empty stderr. Output failure may leave a prefix after commit. Retry the exact delivery to resolve uncertain publication.

## Checked transition

For scope S let E be its durable invalidation epoch and H its current map of heads including tombstones. An absent scope starts at zero. A cache observation is valid only for the same store, scope and E. Snapshot availability also requires a fresh lifetime check.

1. Use the existing confined Hako SQLite connection and fixed `memory.sqlite`. Only put can initialize a store. Use BEGIN IMMEDIATE for publication. Under the lock validate format, selection and receipt before CAS. Bind a snapshot delivery within S to verb, ID, expected epoch and supplied expiry where present. A different tuple conflicts. An exact retry returns only the verified original acknowledgement even after later writes or expiry. It cannot renew a pin, fetch content or reapply a restore. Keep receipt metadata independent of payload lifetime.
2. A new capture requires E equal to expected and a never-used ID in S. Record all heads of S at that cut, including deleted keys and empty live bytes. Empty capture is valid in an existing store. Publish immutable header, members, pin and receipt together. Capture, list and inspect leave E and H unchanged.
3. A fresh restore requires current E equal to expected, not necessarily the captured epoch. Validate the active manifest and all sources before mutation. Walk the sorted union of captured and current keys. Target the captured live bytes. Absence and deletion both target non-live. Skip equal states and bytes. Append put for recreation, update for changed live bytes and delete for a live key absent or deleted at capture. Use the production history decision with the current parent for each append. Give each child an internal revision delivery of the form `.r<R>.<N>` in ASCII. R is a store-wide monotonic restore record number from a metadata counter and N is the zero-based child index in key order. Each number is a canonical unsigned decimal of at most 20 digits, so the delivery is at most 44 bytes and fits the existing 128 byte `revisions.delivery` check and binding limit. The leading dot lies outside the public identifier grammar, so no public delivery can collide. The delivery does not embed scope, restore delivery or key. Injectivity comes from the unique R and N, and the restore record and its ordered child table map each internal delivery back to exactly one scope, restore delivery and key. Validate on every internal read that the revision delivery parses canonically, that its record exists in the same scope and that its child key matches the revision key. Never admit this form as public input. Never rebuild or widen `revisions`.
4. Publish all children, the restore record with ordered child references, receipt and E + 1 in one commit. Even a new zero-change restore invalidates once. Each ordinary successful new put, update or delete advances its own scope once in the same transaction. Retries and failures advance nothing. Never reset versions, erase descendants, replace a database or assign E from a snapshot. Reject overflow before publication. Two writers at the same E cannot both restore. A writer serialized first invalidates a stale restore even after an ABA change. A later ordinary writer keeps its existing per-key CAS semantics.
5. Recheck lifetime and selection before publication. Roll back every staged change on precommit failure. Use the existing one-second busy bound and durability settings. A crash exposes the complete old or new transaction. Resolve ambiguous commit errors by reopening and checking the receipt.

## Storage and lifetime

Use one reviewed MEM1 schema upgrade. Keep v1 readable by new code. On first snapshot mutation migrate exact v1 inside the transaction. For v1 list and migration define E as the count of committed revisions per scope. This counts every legacy append including recreation. Validate contiguous histories, legal parents, states, deliveries and blob hashes during migration. Preserve rows and receipts and leave the `revisions` table and its 128 byte delivery check unmodified. Install strict extension tables and bump user version atomically. Old binaries must reject the upgraded format. Reject unknown, mixed, partial or malformed schemas without repair. Test both sides of the upgrade and interrupted migration. Coordinate the final version and schema validator with retention before merging. Never ship two meanings for one version.

Key the epoch ledger by scope, headers by scope and ID, members by scope, ID and key, and operation receipts by scope and delivery. Enforce composite references and uniqueness. Store references to revisions, never database images or duplicate value archives. Commit counts and ordered checksums for the scope history, snapshot inventory and restore children so missing tails, whole records and partial sets are detectable. Keep independent scope totals anchored in store metadata. Use domain tags, length-prefixed byte strings and fixed big-endian u64 integers. Bind the manifest to scope, ID, cut, expiry, count and every projected field. Check selected records against their commitments, parent chains and actual blob lengths and hashes before use. Reject gaps, duplicates, mismatched links and missing pins. Never fall back to a shorter history. This detects inconsistent data. It cannot detect coordinated rewriting of all commitments or replacement by a consistent older store.

Bound each capture and restore union to 1024 keys and 16 MiB of logical live bytes per map. Keep the 65536 byte value bound. Allow 64 active snapshots, 64 MiB active logical pins and 4096 snapshot operation receipts per scope including expired acknowledgements. Count shared values per reference. Check sums before addition and probe one extra row. Reject excess without truncation or eviction. Preserve ordinary history writes at snapshot limits. The receipt ceiling can stop new snapshot mutations. No general history space bound is promised.

Require a trusted clock and `now < T <= now + 2592000` at capture with checked arithmetic. At equality the pin expires. Hide expired entries and deny new use. For an upgraded scope with pins use the greater of wall time and its persisted time floor. Take the write lock even for list and inspect when advancing this floor. Commit the floor before returning a successful read or an expiry denial. This is the only metadata exception to rollback on denial. Never advance E for clock observation. Fail closed on clock or persistence failure. Do not expose a caller clock flag. Legacy stores have no pins. List returns only their computed epoch and inspect reports missing without migration.

Retention owns purge, rotation and physical reclamation. Share its transaction and eligibility rules. Active pins protect exact source revisions until expiry unless explicitly revoked. A purge must invalidate affected pins and advance the scope epoch atomically. Check revocation and purge markers even when identical bytes survive elsewhere. Never reconstruct purged keys from shared blobs. Distinguish authorized pruning with validated retention evidence from missing history. Reject unsupported retention formats. Until the shared contract exists accept only intact unpruned history. No background sweeper or alternate retention policy.

## Ownership and integration

Use new snapshot files in `odin/memory` for pure selection, lifetime, CAS and projection decisions. Keep IO, SQL, providers and CLI out. Put private schema, clock, transaction and statement code in `odin/memory/store`. Reuse its root checks, bound parameters, journaling and pinned Darwin Hako archive. Limit shared edits to schema dispatch, history publication and validation hooks, `odin/memorycli` dispatch, `odin/operator` discovery and task registration. Keep dependency pins unchanged.

Borrow arguments through return. Copy SQLite views before stepping or finalizing. Check sizes before C conversions. Return caller-allocated results with one destroy procedure. Free partial results on every failure. Finalize statements, roll back pending work and close handles. Keep test clocks and crash barriers out of release builds.

## Acceptance plan

The pinned Rust snapshot tests cover scoped head CAS, retained reads after reopen, sorted bounded scans and expiry during rotation. Carry those observations into the cases below. Whole-scope restore, epoch invalidation and opaque byte projection are new obligations. No Rust database import or rotation command is implied.

* Register `verify:memory-snapshots` in `mise.toml` alongside `verify:memory-history` and include it in `test`. Follow `tests/memory/check.py` for pinned tools, Hako linkage, exact test counts, fatal bad-memory checks and negative controls. Check transitive imports and compile a separate public consumer. Require private handle access to fail for the intended reason. Exercise allocator failure, cleanup and repeated open and close.
* Run real debug and `-o:speed` noko children on fresh synthetic SQLite roots in both modes. Assert exact bytes, status, stderr and reopened database state. Put alpha, capture at 1, update to beta, add another key and restore at 3. Require alpha at version 3, beta still readable at 2, a new tombstone for the added key and E equal to 4. Retry after restart and after another write. Require the original acknowledgement and unchanged heads. Test new no-op restore, empty capture, recreation, binary and empty values, same IDs and keys in two scopes, wrong selection, changed delivery tuple, maximum length scope, delivery and key names (128 bytes each) on restore, v1 upgrade without rebuilding revisions, sorted pagination, expiry boundary, rollback of time, revocation and quota edges.
* Race independent connections with barriers. Cover capture against write, two restores, restore against update, ABA, duplicate delivery and lock timeout. Kill a harness after partial children and after commit before reply. Reopen and compare complete histories, pins, receipts and epochs. Inject missing middle and final rows, altered blob, bad count, dangling member, malformed schema and overflow. Check unsafe modes, symlinks, missing roots, malformed flags and output failure. Require no unintended writes or foreign disclosure. Exercise real purge integration when available. Synthetic markers alone cannot certify retention.
* Add a runnable Lean proof beside memory. For any finite sequence of accepted, rejected and replayed operations prove each scope's final epoch equals its initial epoch plus the count of fresh invalidating commits for that scope. Derive monotonicity, strict increase on restore and foreign preservation. Include checked signed maximum rejection. Compile with pinned Lean and audit axioms. No placeholders. This proves arithmetic and transition logic only.
* Model two scopes and two keys in Quint. Record init and every operation and input. Require deterministic ITF witnesses for stale and foreign denial, expiry, retry after intervening write, late key deletion, recreation, no-op and exhaustion. Replay decoded inputs through public production decisions from a separate package. Compare outcomes, heads, parents, pins, receipts and epochs at init and each step. Require a clean baseline and specific divergences for missing scope check, stale acceptance, epoch rewind, double retry increment, omitted delete and inclusive expiry. Reject compile failures as mutant evidence. Bounded replay does not prove SQLite durability or all interleavings.

Use only isolated synthetic fixtures. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP and TEMP. Separate build and trace outputs under `.raven`. Clean only owned scratch. Preserve minimized failing regressions under tests. No live providers, secrets, user workspaces, UI, network or external services. Fail on missing prerequisites or incomplete logs.

Verification owns the following foreground checks and records each exit status and complete log path.

```sh
git diff --check HEAD
mise run --jobs 1 verify:memory-snapshots ::: verify:memory-history
```

The coordinator runs `mise run test` on integrated sources. Report proof, bounded replay, native and CLI coverage separately. No checks have run for this design.

## Implementation status

Written without a local compile. The verification node owns every result. Nothing below is claimed as passing.

Implemented files.

* `odin/memory/snapshot.odin` and `snapshot_test.odin` hold the pure epoch, expiry, receipt, restore projection, manifest and child delivery decisions with unit tests.
* `odin/memory/store/snapshot_darwin.odin` holds the version 2 schema, the in-transaction v1 migration, capture, list, inspect and restore. `store_darwin.odin` and `ops_darwin.odin` only gain version dispatch and the per-write epoch advance. `snapshot_test.odin` runs them on real private SQLite files.
* `odin/memorycli` parses and runs `snapshot capture|list|inspect` and `restore`. `odin/operator` text for ordinal 78 names the new forms.
* `odin/memory/proofs/Snapshot.lean` proves the epoch arithmetic with an axiom print.
* `tests/memory/snapshot_check.py` is the `verify:memory-snapshots` gate. `tests/memory/snapshot_cli_check.py` runs real debug and speed children.

Known gaps against this design. These contracts stay open.

* No Quint model, ITF witnesses or production replay with the six named mutants exist yet. The four decision mutants in the gate are unit controls only.
* No kill harness covers restore publication barriers. The fault hook covers only an injected error before commit in the store tests.
* History commitments cover the manifest and per-record relations. The whole-scope ordered history checksums and store metadata totals are not implemented, so a removed tail of ordinary history is not detected.
* The persisted time floor exists per scope and advances on every snapshot operation, not only for scopes with pins.
* A store that also holds retention state uses the combined version 3 form. See the integrated MEM1 contract in `noko-memory-retention.md`.
* Expired and revoked snapshots both read as missing. There is no revoke command and no retention hook yet. Expired headers stay stored.
* Internal child deliveries are validated through the restore tables, not by parsing on every ordinary read.
* Output failure after commit and a real purge integration are not exercised.
