# Local SQLite compaction

First design for the joined release on `8560d038`. Neon approval is pending. All acceptance checks remain open. Keep the joined Hako `f25e9017`, odin-graphql `fe4816fa`, Soko and Miko pins and all existing gates.

The reference at `a5e62e1a` is `src/commands/maintenance.rs`, its `maintenance/storage.rs` handler, the surface catalog and arity table, and `src/compact.rs` in both `noko-retention` and `noko-store-sqlite`. Preserve the retention tests and `tests/integration/cli_maintenance.rs` round trip and usage cases. Extend the Rust suffix filter to include real `.db` stores. Replace saturating estimates with checked arithmetic.

## Command and ownership

```text
noko storage compact [--memory-root PATH] [--kv-root PATH] [--cache-root PATH]
                     [--output json|text] [--apply] [--allow-live-vacuum]
```

The joined main already calls `storagecli.run`. Take only exact first token `compact` there before grant parsing, signals, stdin or worker launch. Keep the five Soko verbs, their descriptor authority, service routes, help contracts and operator ordinals intact. This is a local CLI operation. The public object grant has no SQLite maintenance effect. Never encode it as an object write or dispatch it through a service.

* Parse before observation. Accept separate or nonempty attached values, last value wins. Both switches are standalone presence flags. Repetition is idempotent. Only a separate `--apply` requests writes. The live flag alone still plans. Help via `-h` or `--help` after syntax checking exits 0 without observation.
* Exit 2 with bounded usage on stderr and empty stdout for missing or empty values, attached booleans including `--apply=true`, extra words, unknown options, invalid output or retention controls. Reject `--max-batch`, `--abandoned-after-hours` and both age and byte limits for messages and results.
* Keep pure typed measurements, admission and result transitions in `odin/storagecompact`. Reuse public `doctorstorage` limits, `charge`, `admits` and `path_compare` where applicable. Keep Darwin descriptors and private Hako bindings in `odin/storagecompact/local`. Doctor's private walker aggregates partial sizes and cannot authorize writes. Follow its descriptor pattern once for both modes. Keep argv, environment, rendering and exit mapping in `odin/storagecli`.
* Borrow inputs through each call. Copy retained paths with the caller allocator. Destroy partial and complete reports once. Defer iterator, statement, connection, buffer and descriptor cleanup on every path. Keep pinned file descriptors open until SQLite closes to preserve process locks. Check finalize and close results.

## Selecting the complete plan

Use absolute HOME and the doctor app root `HOME/.noko/nokoapp`. Select exactly the runtime database file and the memory, kv and cache subtrees. Each supplied root replaces its own default and can name a file. Resolve relative overrides from invocation cwd. Never scan the database parent implicitly.

Follow `src/composition/config.rs` and the joined GC binding. Check `noko/config.toml` under absolute nonempty XDG_CONFIG_HOME or otherwise `HOME/.config` without following links. Only proven absence selects `sessions/runtime-message-log.sqlite` under the app root. A valid configured `paths.database` must replace that file. **Open gap** — doctor and GC have no public full runtime TOML admission. Until a trusted resolver is available, fail the whole command on present or indeterminate config with a binding error. Never guess a path, scrape TOML or silently omit the database.

Walk from trusted descriptors component by component with no-follow opens, entry and descriptor identity comparisons and no lexical cancellation of `..`. Reject parent traversal. Skip absent roots, symlink entries and unrelated files. Refuse unsafe intermediate components, mount escapes within a store, special candidates, multiple links, unreadable entries and changes after discovery. Require native effective-user ownership and private permissions on managed directories and files. Check ancestors against untrusted replacement. Never repair permissions.

Collect regular files with a nonempty stem and exact lowercase `.db` or `.sqlite` suffix recursively. Sort absolute paths by Rust component order. Collapse overlapping roots and repeated identities by device and inode, retaining the first sorted spelling. Reject inconsistent observations. Bound depth, visits, examined entries, rows and owned report bytes by the corresponding doctor constants. Check before allocation or narrowing. A cutoff fails the plan.

## Observation and mutation invariant

Planning leaves all file bytes, mtimes, directory entries and journal state unchanged, including on error. Finish every measurement before the first writable open. Never accept a supplied plan as authority.

1. Use the pinned `build:hako-sqlite` archive as in `odin/eventhistory/replies_darwin.odin`. Check the SQLite header, file length and sibling `-journal`, `-wal` and `-shm` entries before and after reading. Refuse links, recovery, active sidecars and uncertain state without opening them through SQLite. Use a single read transaction with READONLY and NOFOLLOW for clean rollback databases. For clean checkpointed WAL use the event history read-only deserialized copy pattern with its 256 MiB image ceiling. Change journal header bytes only in that private copy. No on-disk create, checkpoint, migration, mode change, extension loading or external tool.
2. Require a successful SQLite integrity check and exactly one integer then DONE for each of `page_count`, `freelist_count` and `page_size`. Check signed native values before conversion. Counts fit u32, pages are positive, free pages are at most total pages and page size is a power of two from 512 through 65536. Require checked u64 pages times size equal to observed bytes. Reclaimable bytes equal checked free pages times size. Zero free pages is valid. The estimate promises no particular shrinkage.
3. Bind each row to its root and parent chain, file identity, owner, mode, link count, size, nanosecond modification and change times, journal state and measurements. Recheck descriptor and name after observation, on reopen and immediately before use. Check configuration stability too. Reject missing, replaced or changed stores without retry. Compare directory identity and safety independently of incidental sibling journal creation by earlier successful rows.
4. Only explicit apply may open an eligible existing file READWRITE with NOFOLLOW, without CREATE. Verify writable mode, zero busy timeout and SQLite's moved-file check on the same connection. By default require confirmed exclusive locking mode and successful `BEGIN EXCLUSIVE` then `COMMIT`. Retain the exclusive lock through remeasurement and `VACUUM` outside the transaction. Refuse contention as database in use. Never release and reacquire between admission and execution.
5. With both switches omit only that exclusive preflight. Still check every other guard and propagate SQLite busy, locked and execution failures. Never retry under weaker guards. Run one fixed `VACUUM` per admitted row in order. Measure actual bytes again after successful completion and close against the same file. A post-write identity or measurement failure cannot establish success.

**Safety boundary** — Hako search exposes no guarded maintenance handle. Use private fixed-width C calls to its SQLite archive as other joined stores do. SQLite opens by pathname. Its locks do not exclude directory renames or bind the live override to a snapshot. Require a trusted private namespace stable during the native call. Refuse detected drift and any journal mode where safe admission cannot be established before a writable open. Live WAL recovery, protection against hostile same-owner races inside SQLite and atomic multi-file rollback remain outside this contract.

## Observable result

Exit 0 only after complete output. Default JSON is one newline-terminated object with boolean `applied` matching the request and ordered array `stores`, including an empty array for no matches. Plan rows contain exactly `path`, `bytes`, `reclaimable_bytes`, `page_count`, `freelist_count`. Apply rows contain exactly `path`, `bytes_before`, `bytes_after`. Encode counts as numbers and escape paths once. Text uses the matching header and one newline-terminated row per file.

```text
Compaction plan
{path}: {bytes} bytes, {reclaimable_bytes} reclaimable

Compaction applied
{path}: {bytes_before} -> {bytes_after} bytes
```

Reject unrepresentable paths before effects. Buffer the report. Stop on first failure with exit 1 and bounded typed stderr identifying the stage, row and completed count. Distinguish refused, busy, corrupt, changed, limit, allocation, SQLite, cleanup and output errors. Withhold success on failure. Report uncertain effects after execution starts and preserve known prior completions. A broken output stream may have received a prefix. Never imply rollback.

## Acceptance after approval

* Prove in owner-local Lean that admitted estimates are exact and bounded by bytes and that each issued vacuum implies explicit apply, valid unchanged evidence and either retained exclusive admission or explicit live permission. Prove terminal refusal prevents further issues. Cover zero, exact bounds and overflow without placeholders or new axioms. Native observations, ABI and lock retention require separate evidence.
* Model discovery, measurement, apply request, drift, lock result, issue, completion and failure in Quint. Record operation and inputs from init onward. Require deterministic witnesses for overlap, zero free, bad counts, overflow, plan with live flag, busy default, live success and busy failure, swap and partial completion. Replay only decoded inputs through the same public Odin decisions used at the effect site from an external consumer. Compare phase, estimate, refusal, issue count and completed rows at every step. Require a compiled isolated mutant bypassing apply to diverge at the intended witness and clean replay afterward. Retain seed and minimized failing ITF for regressions.
* Check compiler dependencies and private access with the package helper and consumer probes. Keep IO, SQLite, Soko and host imports out of the pure decision. Verify actual archive linkage. Run checked and `-o:speed` native tests with bad memory fatal, allocation failures, descriptor balance and limit boundaries.
* Drive the joined production CLI in both modes. Vary paths, page sizes and contents. Compare independent SQLite measurements, exact streams and exits for both formats, defaults, overrides, repeated options, missing roots, nested overlap, escaped names, both suffixes and usage failures. Snapshot whole trees including hashes, mtimes, links and sidecars across repeated plans. Delete a 524288-byte blob beside retained sentinel rows, require positive free space, measured shrink on apply, integrity and exact sentinel values after fresh reopen.
* Hold a synthetic writer with `BEGIN IMMEDIATE`, exercise both apply modes and verify refusal without damage. Test clean live override separately. Include active WAL, hot journal, malformed and truncated files, links at each level, hard links, insecure modes, wrong owner evidence and config refusal. Synchronize a replacement between plan and use in a test-only build of the real CLI. Verify original, replacement and outside canaries untouched. Fail a later row and check prior effects and untouched tail. No release fault switches. Check adjacent storage and service behavior without starting services.
* Add `verify:storage-compact` once to `tasks.test.depends` with the existing Raven, package, Hako and production build prerequisites. Keep tests in `tests/storage_compact` and preserve every existing task, count, model and mutant. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP. Use only new synthetic private fixtures with isolated HOME, XDG and cwd. Keep generated binaries and traces under the private Raven run in `.raven`. Clean only owned runs.

Verification owns the supplied diff and joined inventory checks and `mise run --jobs 1 --continue-on-error verify:storage-compact ::: verify:storage-soko ::: verify:doctor-storage`. Record complete foreground logs and final exits. The coordinator owns `mise run test`. Neon reviews hardcoding, readability, behavior, proof and test integrity and reports remaining gaps separately. Missing evidence stays open.
