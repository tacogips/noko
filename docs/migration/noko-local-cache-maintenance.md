# Local workflow cache and maintenance

First design. Implementation waits for explicit approval from read-only design review.
The reference is Rust a5e62e1aa6e2420f1a24de437dcba95ebf516340.
Read the surface catalog together with both maintenance parsers, the workflow
cache adapter and the core cache, admission, authority and exchange modules.
The checks below are acceptance requirements. None have run in this stage.

## Ownership and publication

Add one cache branch beside memory in `odin/cmd/noko/main.odin`.
`odin/cachecli` borrows argv and streams and owns parsing, files, help and output.
`odin/workflowcache` accepts host grants and authored requests.
Both import `odin/cache` for typed operations on the same owner store.
Only cache owns Hako SQLite handles, admission, statements and transactions.
Keep pure validation and victim selection in `odin/cachepolicy` so replay
can import production decisions without SQLite. Keep storage helpers private.
No reverse imports, provider, Turso, memory, knowledge or data dependencies.
Leave other routes, operator tables, spellings, pins and proofs intact.

Borrow inputs through the call. Copy results into the caller allocator with
one destroy operation. Release partial results, locks and handles on every exit.
Commit is the publication point for one ID. Within an immediate transaction
read policy and rows again, check all preconditions, stage changes and bound
the encoded response before commit. Emit only after success. A refusal preserves
rows, protection, policy, sequence and access order, including tentative expiry.
Report postcommit stream failure separately. Never retry a committed mutation.

## Admission

Use `--cache-root` or the host app root joined with `cache`. Resolve one
`<id>.cache.sqlite` per ID. Require 1–128 ASCII bytes starting alphanumeric.
Allow alphanumerics, dot, underscore and hyphen. Reserve `x-gateway-` and
`x-plugin-` for existing-only keys and authorized maintenance.

Validate all arguments, file contents and store-independent limits before
opening or creating the root. A root that is empty, longer than 1024 bytes or
holds a NUL is invalid and reaches no system call. Pin private owner directory identity. Serialize
creation and revalidate device, inode, ownership, single links and sidecars
under lock through SQLite handoff. Refuse path drift and symlinks.
For absence only, sync a private identity seed, publish without replacement
and sync the directory. A crash may leave a valid retryable seed.
Never adopt a preexisting empty file. The stage is checked against the
identity it was created with up to the exclusive rename, and only that file is
ever removed. SQLite opens by path, so each handoff requires the path to reach
the pinned root and the expected file. Inspection records every identity and
absence, and they are rechecked before chmod and before the writable open.
The path is also checked again after inspection, so a root moved by then is
refused before any mode changes.
These checks cover changes visible when they run, not an atomic open.

Inspect existing files read-only before writable access, chmod, recovery or
journal changes. Require SQLite, application ID 1380533064, generation 0–2
and a recognized seed or exact historical layout. Check columns, keys,
indexes, policy singleton and values. Refuse unexpected objects, ambiguous
NFC pairs, forged lookalikes, foreign and future files without changing bytes,
mode or sidecars. Recheck identity and generation under transaction lock.
Eviction orders names as bytes. Require UTF-8 storage, a binary effective
collation on every `cache_entries` column as SQLite's column metadata reports
it (any spelling of `COLLATE BINARY` is accepted), an ascending binary primary key on
(scope, key) and, when `cache_lru` exists, a full ascending binary index on
(access_seq, scope, key). No layout has a generated or hidden `cache_entries` column,
so each one is refused. When `cache_expiry` exists it is a full, nonunique,
ascending binary index on fetched_ms. Refuse other layouts as foreign before
and under the writer lock. A missing index is created in that form.
Both inspections read every row without copying it. They refuse names or
revisions no put accepts, a protection flag other than integer 0 or 1, and a
policy sequence below any access rank or any sequence an exchange revision
names.
A failed close of an inspected header or of either end of a probe copy fails
the admission.
Upgrade only recognized layouts to version 2 with missing protection default
zero. Preserve `cache_policy` sequence and `cache_entries` keyed by scope and key,
with LRU and expiry indexes. Keep host `durable_bindings` outside eviction
and row access. Preserve pinned-owner, exact-scope insert-if-absent authority.

Probe nonempty WAL or journal state on a private bounded copy within the
historical 256 MiB copy limit. Require pinned main and sidecar identities
through recovery. Preserve committed WAL rows and return to DELETE mode.
A nonempty WAL beside a main database whose original SQLite format bytes
are other than 2/2 is an unsupported transition. After successful private
inspection, refuse the pair as foreign and preserve both files for independent
recovery.
If Hako cannot guarantee a transition, refuse before live writes and list
the unsupported state as an open gap. Never silently discard a journal.

## CLI contract

Use `noko cache` with one ID except maintain. Group alone, `-h` and `--help`
show help without store access. Preserve separate and attached option values
and last occurrence selection. All commands allow `--cache-root` and
`--output json`. The outer parser rejects text. Files contain UTF-8 JSON.
`-` reads stdin. Require `--scope` on put, get, keys, protect, delete and reconcile.
Reject unknown, missing, unsupported or mixed forms before dispatch.
Keep catalog help even for historically rejected switches such as put
`--request-file`. No cache dry run, cursor, offset or CLI limit exists.

| Operation | Accepted operation options and effect |
| --- | --- |
| configure | `--ttl-seconds` defaults to 86400 in 1–31536000. `--max-bytes` defaults to 268435456 in 1–68719476736. Expire under old policy, install both fields, expire again and evict. |
| put | `--entries-file` array of key, fetchedAt, payload and optional protectFromEviction default false, or `--key --fetched-at --payload-file`. Optional `--references-file` reconciles after expiry before upsert. |
| get | `--key` or `--keys-file` string array. `--max-output-bytes` defaults to 67108864 in 1–67108864. Return request order. |
| keys | Return the first 1000 stored keys in binary order as a JSON array. API limit is 1–1000. No expiry or touch. A new ordinary store returns `[]` and persists. |
| protect | `--key --expected-revision` sets true. Alternatively `--entries-file` requires key, revision and protectFromEviction per row. |
| delete | Same single form or `--entries-file` of key and revision. Count actual deletions. |
| reconcile | Require `--references-file` with an object or array snapshot. |
| maintain | No positional ID. Require `--cache-ids-file` of 1–1024 distinct IDs. `--max-duration-seconds` defaults to 120 in 1–3600. |
| prune | No operation options. Expire then evict across the ID. |

Use checked signed 64-bit policy, time, sequence and byte arithmetic.
Parse CLI duration as unsigned 64-bit seconds. Reject overflow and fractions.
Use an int local for Odin length subtraction before conversion to size_t.
Invalid arguments, JSON and core Invalid errors exit 2. IO, busy, conflict,
capacity, oversized and admission failures exit 1. Write a concise diagnostic
to stderr without payloads and no success output. Success exits 0 with one
compact JSON line.

Preserve typed field order and omit absent optionals. Results contain
`results, deletedCount, stats`. Lookups contain `key, status, reason?, entry?`.
Entries contain `key, scope, revision, fetchedAt, expiresAt, payload?, byteCount, protectFromEviction`.
Only get includes payload. Sort its object keys recursively.
Stats contain `entryCount, byteCount, expiredCount, evictedCount, protectedByteCount, policy`
with `ttlSeconds, maxBytes`. Count remaining rows across scopes and removals
in this operation. Only delete increments deletedCount. Delete, configure
and prune return empty results. Recursively sort configure and prune envelopes.

Maintain validates all IDs first. Visit sorted existing files independently
under stored policy. Skip absent, nonregular, multiply linked or foreign files.
A lookup that fails for any reason but absence is a failure of that ID.
Defer busy files and eligible files at or beyond the monotonic deadline.
Record other failures and continue. Emit `status, cacheCount, failedCacheCount,
failedCacheIds, deferredCacheCount, skippedCacheCount, entryCount, byteCount,
protectedByteCount, expiredEntryCount, evictedEntryCount`. Sum successes only.
Keep the first 32 failed IDs. Status precedence is failed, deferred, ok.
CLI emits even a failed report. Workflow fails on failed status.

## Row invariants

* Scope and key are nonempty UTF-8 up to 512 and 1024 bytes respectively.
  Reject NUL and edge whitespace or U+200B. Compare NFC pairs and retain
  stored spelling on update. Reject duplicate NFC keys and batches above
  1024. Only get accepts an empty key batch. Require 64 lowercase hex digits
  for revisions.
* Parse RFC3339 to epoch milliseconds. Require nonnegative fetched time
  through now and expiry strictly after now. Reject put over a strictly
  newer row. Equal times may replace. Encode UTC with three fractional digits.
  Use core Swift-compatible compact sorted JSON including numeric formatting.
  Ordinary revision is SHA-256 over input scope bytes, NUL and canonical
  JSON containing key, normalized fetchedAt and payload. Replace the first
  digit with 1 if the digest begins with 32 zero digits. It names content
  only: equal puts keep it, whatever their protection or recency.
* The last writable time is 9999-12-31T23:59:59.999Z. A put or exchange whose
  time plus TTL is later is refused as invalid. So is a longer TTL that would
  give a stored row such an expiry. Get and protect refuse an older row of
  that kind as a foreign database, publishing no part of the operation.
* Charge payload encoding bytes plus key and scope bytes plus 512 per row.
  Limit the batch to the smaller of policy capacity and 67108864.
  Preserve protection by OR on replacement. Require protected bytes outside
  the batch plus the whole batch to fit. Return stored metadata in input order.
  Increment durable sequence per write and touched hit. Refuse exhaustion.
* Get distinguishes miss reasons notFound and expired before global expiry.
  Return hit metadata and payload. Bound both the sum of the larger of
  recorded charge and actual payload bytes per hit and the complete encoded
  result. Roll back touches on either failure.
* Expire even protected rows when fetched milliseconds are at or below
  now minus TTL in milliseconds. Evict only while total bytes strictly
  exceed capacity. Remove the least unprotected tuple in ascending access
  sequence, binary scope, binary key order. Fail if none remains.
  Every rank type and the checked size total are read once. Over capacity the
  LRU index is then walked in pages of 64 rows, continued after the last rank
  of the page, so eviction scratch does not grow with the number of rows.
  A rank that cannot be held or a deletion that removes no single row fails
  the whole operation.
  Scope isolates row operations. Policy, expiry and capacity span the ID.
* Expire before protect, delete and reconcile. Check every live revision.
  Missing protect conflicts. Missing delete is a no-op. Exact delete can
  remove protected rows. Protect reports protected or released with metadata.
* Traverse snapshots from depth zero through 64 and at most 1000000 nodes.
  Treat objects containing key and revision as leaves. Ignore other string
  scopes. Keep up to 10000 NFC keys. Collapse identical references and
  reject conflicts. Validate live matches before releasing anything.
  Protect exactly retained rows. Empty snapshots release all in scope.
  Emit changed protected or released keys in stored order then missing
  keys in NFC order with notFound. Emit no entries for these changes.
  An explicit reconcile checks the revisions and collects the rows it reports
  in one scan and writes them after it, so scratch follows the references and
  the reply, which the frame bounds. The reconciliation inside a put builds no
  reply. It checks every referenced revision in one scan, skipped without
  references, then reads pages of 64 rows in binary (scope, key) order and
  writes each page before the next, so scratch does not grow with the number of
  rows or releases and no number of releases is refused.

## Workflow boundary

Recognize `noko/cache-` with the CLI verbs except keys, plus exchange.
Delegate unrelated calls unchanged. Require host-bound matching workflow,
uncancelled request and absent version or version 1. Deny unbound calls.
Bound object input, authored config and rendering to 1000000 bytes each.
Reject cacheRoot, root, owner and storeId in either source. Render dotted
input templates through depth 64. Preserve whole-value types and reject
malformed or unresolved paths. Rendered config takes precedence.
Default cacheId to retrieval-cache and scope to workflow ID. Require own
or explicitly granted scope and deny reserved IDs and scopes for row use.
Require every maintenance ID in the host grant. Accept finite workflow
seconds above zero through 3600 including fractions.

Use camelCase fields, entries or single values, keys or key, retainedReferences
for put and references for reconcile. Protect requires entries. Bound workflow
output to 67108864 bytes. Exchange requires explicit expectedRevision.
Null requires live absence. Otherwise require exact live revision. Check
freshness, charge and protected capacity as for a single write. Return only
revision within maxOutputBytes. Use 32 zero digits, 16 lowercase hex digits
of durable sequence and 16 zero digits. Never reuse after identical writes,
ordinary put, deletion, expiry or reopen.

## Acceptance and evidence

Add only `verify:cache-maintenance` to existing `tasks.test` dependencies.
Drive `tests/cache_maintenance/` with pinned mise tools and unchanged ODIN
flags, SQLite through Hako and current Sonnet 5.6 settings. Fail on missing
prerequisites, empty coverage or incomplete logs. Resolve the quoted root
with `python3 -B scripts/odin_paths.py` before changing HOME. Use a private
`mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP. Separate private
checkout `.raven` run paths for builds, traces, fixture HOME, XDG, databases
and logs. Clean only owned scratch. Keep evidence outside cleanup.
Use synthetic offline fixtures and owned foreground children only. Reap all.
No shared roots, symlink roots, broad globs, real accounts, credentials,
providers, UI, network or external services.

1. Build the real CLI in debug and `-o:speed`. Repeat Rust
   `cache_catalog_operations_execute` in separate processes with default
   and explicit roots. Save the get revision, protect, reconcile that exact
   snapshot, release with an empty array, maintain, delete and prune.
   Compare raw output, exits and files. Exercise group help, attached and
   repeated values, stdin, catalog refusals, invalid last rows and no creation.
   Check 1001 keys, all numeric endpoints and neighbors, empty and canonical
   duplicates, null payload, nested sorting and both output limits.
2. Run independent importing consumers against the same files. Use the Rust
   `revision_matches_swift_json_encoder_golden` vector and assert
   `8265d0f3c9646c182a5012d7f60ea478b359debcca49a83592a6ca02d26cb8ea`.
   Vary inputs to detect constant answers. Cross-read workflow and CLI.
   Exercise grant refusal, reserved maintenance, cancellation, template
   budgets, exchange ABA after reopen and failed output rollback.
   Check imports transitively and require private access probes to fail
   for the intended symbol. Track leaks and allocation failures in both modes.
3. Reopen after late delete conflict, stale retained references, failed
   policy shrink, sequence exhaustion and oversized get. Compare complete
   state before and after. Test TTL extension without resurrection, protected
   expiry, LRU touch and ties, mixed maintenance outcomes and deadline equality.
   Coordinate one writer contender with a barrier. Require exclusion, retry
   and readback. Interrupt seed staging and uncommitted writes, then reopen
   and retry. Check clean and committed WAL, empty journal, locked replacement,
   empty file, unrelated SQLite, copied application ID and future version.
   Compare bytes and metadata on refusal. Restore fixtures and require success.
4. Run a warning-free pinned Lean proof without placeholders or added axioms.
   Prove cutoff equivalence to elapsed time at least TTL under checked bounds,
   and that the eviction selector returns the minimum eligible tuple only
   above capacity. Use binary order ranks and test their Odin mapping.
   Evaluate equality and adjacent witnesses. This proves comparisons only.
5. Model two scopes, rows, revisions, policy, sequence, clock, staged and
   durable state, admission and contention in Quint. Model a transaction as
   begin, applied candidate, refused commit, rollback and reopen apart from
   the durable state, and a lost COMMIT as an ambiguous outcome. Record operation and
   inputs after init. Parenthesize boolean action expressions and avoid
   reserved names. Require deterministic commit, refusal, crash and retry
   witnesses. Replay decoded inputs through production decisions and compare
   every observable from init onward. Fail if isolated mutants survive
   changed equality, reversed ties, ignored protection, stale acceptance,
   partial commit or a fresh revision for an equal put. Each defect must fail
   exactly its unit tests and differ in its named field on its own witness,
   before and after shrinking. Restore and replay cleanly. Retain seeds and minimized
   failing traces under tests only when adopted as regressions.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:cache-maintenance`. Record final exit and complete
log path for each. The coordinator runs `mise run test` on integration.
Keep proof, model, process and durability evidence separate. Leave unmet
cases open for independent review.
