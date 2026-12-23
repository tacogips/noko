# R5 local search generations

First design. Await explicit approval from the read-only design reviewer before implementation. This covers the persistent lexical increment of retrieval item 4 in [surfaces](surfaces.md). Workboard and knowledge remain authoritative. Remote search, providers, graph scoring and optional reranking stay unchanged.

## Integration at `8560d038`

After design approval, resolve the four diff3 files in `odin/operator` and `tests/operator_consumer/main.odin` by retaining the entire current catalog and appending one final group, `Search_Index`. Freeze rows 0..118 including topic at 98 and worker at 115..118. In `tests/check.py` snapshot the 119 IDs after worker separately from the historical lineage prefix. Require 123 unique ordered IDs and one help block per row. Keep every help route, bound, inspector, mutation, worker and rerun check.

Each new ID is `noko.search-index.` plus the action. All four return `Report` and include `Reads_Store`. Only rebuild and sync add `Writes_Store`, confined to the derived index.

| Ordinal | Action | Grant | Limit meaning |
| --- | --- | --- | --- |
| 119 | rebuild | Store_Write | derived and rebuildable, no network |
| 120 | sync | Store_Write | derived and rebuildable, no network |
| 121 | status | None | derived and rebuildable, no network |
| 122 | query | None | query 1..4096 bytes, limit 1..50, local lexical coverage only |

Extend `discovery.qnt` and `tests/quint_check.py` with independent lookup and ordinal witnesses for every new row. Cap the worker invariant at 118. Check exact production limit text including punctuation, with no wildcards on new rows. In `replay/main.odin` drive public operator calls from inputs alone and compare hit, ID, ordinal, group, grant, effects, result and bound from init through every step. Derive boundary probes from the checked count. Keep 118 as a hit, convert 119 and 120 to hits, require 122 to hit and −1, 123 and 124 to miss. Retain near misses, malformed traces, field mismatches, all production mutants and restored replay.

Trace exact `search-index` dispatch to `process_index_main`. Compare write reports with the reopened immutable head, status applied versions with its manifest, current versions with pinned stores and query rows with authorized live revisions. Exercise failure and retry at the rename boundary under the durable invariant below.

**Open binding issue.** In `odin/searchcli/index_darwin.odin`, status frees the stored identity without comparing it. Hold versions, images and grants fixed and vary directory identity, board topic or note scope. Require refusal before reporting another binding's watermark. Query checks requested components and sync checks the full identity. A CLI repair needs separate scope approval.

Verification owns the supplied inventory and preflight checks and `mise run --jobs 1 verify:search-index ::: verify:search-operator ::: verify:discovery`. Preserve the prepared tasks, pins, Lean proofs, production replay, independent failure controls, memory checks and both build modes. Require complete log paths and exit codes before Neon reviews the whole candidate. No checks are claimed here.

## Operator contract

Keep plain `noko search` disposable. It never consults or creates an index path. Keep its route, effects, help behavior and refusal rules. Add an explicit sibling `noko search-index ACTION --index DIR` through the existing operator and CLI dispatch. Append route entries without renumbering existing operations. Declare local derived writes only for rebuild and sync.

| Action | Inputs and result |
| --- | --- |
| rebuild | Use existing source bindings and scope. Build from complete committed snapshots even when no index exists. |
| sync | Require a valid matching base. Apply the exact difference since its watermark. |
| status | Report active generation, format, per-source applied versions and freshness against the bound snapshots. Return no document data. |
| query | Use existing search arguments and output. Require a fresh matching generation. Never auto-sync or silently switch to disposable search. |

Bind one private directory to one principal, source set and coverage scope. Use the same board topic and exact note library, notebook and optional topic bindings as search. Build both modes without query filters. Query may narrow coverage. Never open an unrequested source. Validate only the requested component for a narrower read and use only its eligible records. Reject widening. Require current authority for status too. Usage errors exit 2 before IO. Operational failures exit 1 with no partial output. Success exits 0.

## Ownership

* Keep source locks, snapshots, grants, projection, hydration and final publication checks in `odin/searchcli`. Share the existing eligibility walk with a fallible row sink. Reuse `retrieval`, `workboard`, `knowledge` and their existing store adapters. Keep parsing and dispatch in the current host.
* Add `odin/searchindex` for rebuild, sync, inspect and query over borrowed validated projections. Keep Hako handles, manifest codec, locks and file operations private. Expose no raw unscoped query. Put pure publication and visibility decisions in `odin/searchindex/policy` so replay imports production code without SQLite, CLI or stores.
* Borrow input rows only during the call. Copy retained keys and text. Return owned results with the caller allocator and explicit release. Close handles before releasing pins. Free Hako records and hits, temporary fields and partial outputs on all exits. Check sizes, integer conversions, quotas and allocation failures before use. Never wrap versions or generation IDs.

## Durable invariant

An absent head has no watermark. A published head names exactly one immutable generation. Its manifest binds the generation ID, source directory identities and bindings, coverage, principal and grant snapshot, schema and analyzer versions, file lengths and digests, and a canonical inventory. Record each selected source's committed version and exact image fingerprint separately. Absence differs from version zero. Inventory keys include source, kind and ID. Bind each to its revision or exact projected content fingerprint and eligibility metadata.

For each mode the live keys and fields equal the complete eligible projection at that vector. No removed key has postings. Both databases and the manifest belong to the same successful build. A watermark never describes attempted work. Historical Rust `indexer_tests.rs` at `a5e62e1` injects failure before commit and expects task sequence zero then one on retry. Preserve that regression with real local snapshots. Do not assume a replayable Rust feed exists.

1. Lock and pin requested committed stores in board then notes order. Capture complete snapshots and current grants. Serialize writers with a bounded exclusive index writer lock. Read the base under lock. Refuse unsafe paths, aliases with stores, links, foreign files and nonprivate ownership. Use a dedicated local directory with owner-only files and directories. Assume cooperating writers and local atomic rename and durable flush support.
2. Walk all eligible rows to exhaustion. Reject duplicate keys, incomplete pages, invalid objects and ambiguous revisions. Sync compares this inventory with the validated base. Refuse source regression, changed image at equal version, wrong binding or incompatible format. A changed grant must be reconciled even at unchanged source versions. Missing keys become tombstones only after a complete authorized walk. Loss of authority to perform the walk aborts it.
3. Rebuild into fresh shadow files. Sync copies closed, clean immutable base databases into independent shadow files. Use pinned Hako `remove` and `upsert` only for deleted and changed keys in each mode. Never hardlink. A metadata-only advance still publishes the correct vector. An identical sync does no writes to the generation or head. Full comparison and file copying are allowed costs. Measure actual posting mutations.
4. Check every operation and close. Reject pending journals or sidecars. Reopen and check the inventory and stored fields against the target. Flush completed files, manifest and generation directory and persist its directory entry. Revalidate pins, snapshots, grants, cancellation and expected base under the publication lock. Flush a temporary head binding the manifest digest. Atomically rename it over the head in the same directory and flush the parent before acknowledging success.
5. Rename is the visibility point. Before it, failure leaves the prior head intact. After rename a failed flush or lost reply has uncertain durability. Report failure and reopen the validated head on retry. Never infer success from a shadow or choose the largest directory. Accept only an intact old or new tuple after interruption. Refuse missing or corrupt state for sync and reads. Recover by explicit rebuild from authoritative stores into a fresh identity. Never overwrite an unknown directory.
6. Readers take a shared publication lock through head validation and acquisition of a shared generation pin. Release the publication lock before querying. Writers retire only unreferenced owned generations under the publication lock with an exclusive generation pin. Defer busy cleanup. A pinned reader may finish on its old complete view if sources and authority still match. New readers see the new head. A stale reader emits nothing.

## Visibility invariant

Check the current principal, active grant, epoch, exact rights, source pins, versions and fingerprints before ranking. Reject stale or revoked coverage. Intersect authority with requested scope and filters. Require actual tasks, readable parents and comments, and verified knowledge content under list, read and content permissions. Preserve Markdown preparation, class matching, topicless handling and empty unknown-topic results.

Use separate Hako files for encoded literal fields and word fields. Hako uses FTS5 unicode61 with diacritic removal off, trigram candidates and weighted BM25. Its `open_file` can create a file. Validate existing regular files under pin before opening and never repair on read. Test unchanged files on query and status.

Rank directly in the selected persisted file only when the entire corpus equals the current eligible set. For narrower requests fetch only verified eligible keys with Hako `get` into one temporary Hako index before querying. Never rank a superset or merge per-store scores. Excluded rows must affect neither statistics nor limits. Preserve strict word search with substring fallback, including scans below three scalars, and exact case-sensitive encoded literals. Keep binary key ties, distinct one-based ranks, 1 to 4096 query bytes, limit 1 to 50 with default 20, and escaped text and JSON with 200-scalar snippet bounds.

Hydrate only matching live revisions from pinned sources. Stage output privately. Repeat source, object, authority and cancellation checks before release. Any mismatch, busy lock, partial read, invalid index, quota failure or interruption discards the entire result. Never include cached text in diagnostics.

## Acceptance before merge

* Prove by induction in Lean over reachable transitions that each visible head and watermark equal the last atomically published complete projection vector. Staging, abort and retry cannot advance it. Model old reader pins separately. Prove every released hit belongs to the pinned projection and current authorized live revision under both checks. Include empty and failed builds, deletion and revocation. Run the theorem with pinned Lean and a negative control. No admits or new axioms. Flush, locking, FTS correctness and host observations remain native obligations.
* Model independent Quint actions for capture, delta, delete, build completion, interruption, publish, pin, revoke, query, release, recovery and cleanup. Record init and all action inputs. Require deterministic nonempty witnesses for interrupted rebuild and retry, revocation between checks, stale writer and reader turnover. Replay ITF from a separate Odin importer using only decoded inputs. Compare head, both cursors, live keys, pins, decisions and visible IDs initially and after every step. Require specific mismatches for early advancement, partial swap, ignored tombstone, premature reclamation and skipped grant recheck. Reject broken runners as evidence. Keep minimized confirmed regressions under tests.
* Exercise real Hako files across process reopen. Inject failure after one mode, before rename and after rename. Check old head bytes before publication, retry convergence, zero delta on repeat, one-key updates, empty corpus, deletion and re-add, version rollback, format drift, corrupt files and orphan shadows. Barrier-synchronize native readers across a writer swap and cleanup. Assert complete old and new results and refusal after source replacement or revocation. Check competing writers, cancellation, allocation failure and leak-free cleanup.
* Run real debug and `-o:speed` Noko binaries across all four actions and disposable search. Extend the existing synthetic operator corpus. Independently enumerate eligible source rows and brute-force matches without production selectors or index output. Compare exact keys and recall before truncation on bounded fixtures, then compare order, ties, snippets and limits with fixed expectations and disposable results. Include task titles, comment bodies, note pagination, mixed scopes, denied high-frequency decoys, class and topic filters, Japanese 日 and 日本 inside longer text, longer CJK, composed and decomposed accents, literal punctuation and word fallback. Require no stale hits after edits, deletion or revoked access. Check missing bindings, invalid limits, escaping, exits and no writes on disposable or refused reads. Record recall, p95 latency, peak allocations and index bytes with fixture size and mode.
* Check public imports with a real consumer and negative private-access controls. Inspect transitive dependencies and linked SQLite against the pinned Hako build. Keep policy free of IO and provider imports. Add `verify:search-index` to the `mise.toml` test aggregate alongside existing gates. Require every proof, witness, mutation, native and CLI check. Fail closed on missing pins, FTS5, tools or evidence.

Use synthetic local fixtures only. No network, credentials, external services, UI or personal stores. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, data and temporary paths. Set TMPDIR, TMP and TEMP there. Separate binaries and traces under run-specific `.raven` paths. Clean only owned scratch. Preserve full logs, exit codes and failing seeds.

The verification node owns `git diff --check HEAD` and `mise run --jobs 1 verify:search-index ::: verify:search-operator`. The coordinator runs `mise run test` after integration. Preserve existing proof contracts, command IDs, dependency gitlinks and unrelated lanes. This plan records no passing checks.
