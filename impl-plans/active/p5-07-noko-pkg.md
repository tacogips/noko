# IMPL-05-CONT Wave 2: Package Manager Crate (`crates/core/noko-pkg`)

**Plan ID**: `p5-07-noko-pkg`
**Status**: Ready
**Parent Umbrellas**: `impl-plans/active/p5-pkg-registry.md` (T1–T2)
**Plan Path**: `impl-plans/active/p5-07-noko-pkg.md`
**Depends On**: `p5-06-noko-registry`
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md` (§§1.1–1.3, 5.1–5.3, 7.4, 9.1 `D21-W6-05`..`D21-W6-07`, `D21-W6-09`, 10.1 `IMPL-05-DR-02`, `IMPL-05-DR-03`, `IMPL-05-DR-06`); `design-docs/specs/dependencies.md` (`IMPL-05-DR-03`); `formal/NokoSpec/Runtime/PkgRegistryResolve.lean`

---

## 1. Intent, Context, and Ownership

Implement the complete **Package Manager** crate (`crates/core/noko-pkg`, named `noko-pkgmanager` in earlier Wave 6 drafts) strictly one-way over `noko-registry` and `noko-dirtxn`:

1. Workflow & D20 plugin package manifests (`noko-package.json` with `riela-package.json` fallback and `DUPLICATE_MANIFEST` rejection; `noko-plugin.toml` with duplicate-key rejection; legacy `native-bundle` read-only inspection failing closed before execution).
2. Framed SHA-256 integrity (`noko-pkg-sha256-v1`) binding typed canonical workflow-only / plugin-only / combined manifest metadata and Unicode NFC-normalized (`icu_normalizer::ComposingNormalizer::new_nfc()`) UTF-8 sorted files via pinned `noko-fsafe::Root` with fail-closed `UnsafeEntry` and `DuplicateNormalizedPath`, plus isolated safe pure-Rust RFC 1321 `legacy_md5.rs`.
3. Safe pure-Rust bounded streaming `.nokopkg`/`.rielapkg`/`.zip` archive reader & writer (`miniz_oxide`, Store + Deflate, checked ZIP64 directory/extra-field resolution `PK\x06\x07`/`PK\x06\x06`/`0x0001` before `MAX_ENTRIES = 100_000` or seeking, ordinary bit-3-clear local/central matching, streamed bit-3 resolved local placeholder checks + trailing 12/16-byte 32-bit and 20/24-byte ZIP64 data-descriptor validation at `data_start + resolved_central.compressed_size`, actual per-entry and cumulative streaming decoded-output bounds BEFORE buffering/writing each chunk, exact decoded-length and CRC-32 verification in private staging before publication, staging cleanup on failure).
4. Lockfiles (`noko-lock.json` / `riela-lock.json`), registry selection/ordered search roots/cache refresh (`noko-httpx`)/search/list/status/index (`generate_index` verifying `noko-pkg-sha256-v1`, single-percent-encoded `archiveURL`, dual-schema reader), `run`/`temp-run` with consumer-side `WorkflowExecutor`, GitHub sparse checkout & publish staging/dry-run/git/PR transport (argv-only `noko-procrun`, stdout-only `rev-parse HEAD` validated `^[0-9a-f]{40}$`, `NOKO_GIT_EXECUTABLE`/`RIELA_GIT_EXECUTABLE`, injected `Clock`), 7-rule static pre-install scanner, `pluginverify`, loop readiness, 5-vendor skill projection, and unified single-file `.pkg-txn.json` recoverable `pkgtxn` commit protocol with universal reader isolation.

### Checkpoint tasks and handoff

The checkpoint at `3fde090` includes the Phase 5 scaffolds, foundation APIs and directory transaction implementation. Use the accepted design, including the §1.2 read-only lock clarification, and preserve Option A and D12, D16, D20 and D22. Dispatch uses `impl-plans/active/impl-05-cont-pkg-registry-dispatch.json`.

| Task | Deliverable and dependency | Status |
|---|---|---|
| T1 | Use the accepted registry view to implement §3.1 manifest conversion, integrity, legacy checksum and archive I/O. Test each package shape, archive branch and error outcome in §4. | After p5-06 |
| T2 | Use T1 for §3.2 installed reads, transactions, locked replay, source/runner, publish/index, scan and projections. Exercise public package operations with the §4 local fixtures. | After T1 |

`noko_registry::PackageManifestView` is the public, registry-owned package description shared between waves. It carries package name, version, normalized kind, workflow entries, integrity status (`verified`, `mismatch`, `unverified`) and plugin action views. Each action binds plugin ID, action name, workflow IDs, pinned executable and declared host scopes as modeled by `PluginActionBinding` in `formal/NokoSpec/Runtime/PkgRegistryResolve.lean`. Package decoding and digest verification belong to `noko-pkg`. Catalog selection, ambiguity and effective-scope decisions belong to `noko-registry`. A higher-ranked mismatch must reach the resolver as a failure, never disappear from the candidates.

Use the public view produced in p5-06 and inspect its exports before writing the conversion. For IMPL-05-CONT-DES-01/03, use `crates/foundation/noko-flock/src/file_unix.rs:LockFile::from_file` after the §5.3 safe descriptor checks. In a serial package-only dependency synchronization before locked checks, add `rustix = { workspace = true, features = ["fs"] }` under `cfg(unix)` in `crates/core/noko-pkg/Cargo.toml`, run `cargo metadata --offline --format-version 1`, and inspect `git diff -- Cargo.lock`. The only permitted lockfile delta adds `rustix` to the `noko-pkg` dependency list. Resolve unrelated drift serially before verification.

### T2 installed digest authority (IMPL-05-CONT-PLAN-02)

For public installed workflow and plugin resolution, use the §5.3 shared lock for journal inspection, the trusted matching `noko-lock.json` entry, the installed manifest and files, and view construction. Recompute the installed tree's framed `noko-pkg-sha256-v1` digest and compare it to that lock entry before constructing a verified `PackageManifestView`. An internally consistent manifest alone cannot establish verification. Retain the failing candidate's rank and surface `DigestMismatch` for a winning mismatch. For public `ci` / `install --locked`, compare the freshly computed materialized digest to the trusted entry before publishing installed state or writing the lockfile (design §5.2, lines 365–366).

In `tests/installed_integrity.rs`, add `installed_integrity_workflow_resolution` and `installed_integrity_plugin_resolution`. Each uses an ordinary local higher-ranked tree and manifest consistent at digest B, a matching-identity lock entry expecting digest A, and a valid lower-ranked candidate for the same workflow or plugin binding. Public resolution must return `DigestMismatch` without selecting the shadow. Change the expected digest to B and require resolution of the higher-ranked candidate. Add `installed_integrity_locked_replay`: replaying materialized B against lock A fails with a lock mismatch and preserves the entire installed state and lockfile bytes. With lock B the same public locked replay succeeds.

Run `cargo nextest run -p noko-pkg --locked --offline -E 'test(/^installed_integrity_/)'` with the §5 environment and evidence procedure. Retain the complete log, exit status 0 and executed count covering all three named tests, in addition to the full scoped suite.

### Write Ownership

- **writePaths**: `crates/core/noko-pkg/Cargo.toml`, `Cargo.lock`, `crates/core/noko-pkg/src`, `crates/core/noko-pkg/tests`, `impl-plans/active/p5-07-noko-pkg.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT import `noko-work`, `noko-retention`, SQLite crates, or any Layer 3/5 crate (`noko-plugin`, `noko-graphql`, `crates/plugins/*`).
- Limit dependency changes to adding the existing workspace Rustix dependency with its filesystem feature to the Unix target of `noko-pkg` and updating that package entry in `Cargo.lock`.
- Do NOT edit workspace `Cargo.toml`, `crates/core/noko-registry/`, `crates/core/noko-dirtxn/`, `AGENTS.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT spawn external `ditto`, `zip`, `unzip`, or `zipinfo` subprocesses, and NEVER load `native-bundle` via `dlopen`.
- Do NOT emit two separate files for `.pkg-txn.json` + `.pkg-txn.json.sha256`; `.pkg-txn.json` is ONE single self-checksummed atomic file published via `write_atomic` and retired via single `unlink_at`.
- Do NOT attempt ordinary `rename(backup, live)` over an occupied nonempty replacement directory during rollback; ALWAYS vacate `live` to `.noko-*-discard-<txn>` via `rename_at` + `sync_dir`, then restore via `rename_exclusive(backup, live)` + `sync_dir`.
- Do NOT expose package state to any reader (writable or read-only) while `.pkg-txn.json` exists.
- Do NOT call `std::env::var`, `SystemTime::now()`, or `Utc::now()` in `src/`; inject `EnvMap`, `Arc<dyn Clock>`, `HttpClient`, `ProcessRunner`, and `WorkflowExecutor`.
- Do NOT exceed 1,000 lines in any `.rs` file; keep `[lints] workspace = true` (`unsafe_code = "forbid"`).

---

## 2. Repository Patterns to Follow

- `noko-registry` `PackageManifestView` & `bundle`/`catalog`: `crates/core/noko-registry/src/{package_view.rs,bundle/,catalog/}`.
- `noko-dirtxn::pinfs` & `noko-fsafe` additive `Root` methods: `crates/core/noko-dirtxn/src/pinfs/`, `crates/foundation/noko-fsafe/src/ops.rs`.
- `noko-httpx` ephemeral client & `noko-procrun` argv-only runner: `crates/foundation/noko-httpx/src/lib.rs`, `crates/foundation/noko-procrun/src/lib.rs`.
- Pure-Rust ZIP structure reference (remember to add ZIP64 + bit-3 descriptors + streaming chunk caps beyond `anydoc`'s simple reader): `crates/plugins/anydoc/native/src/archive.rs`.
- Formal specification: `formal/NokoSpec/Runtime/PkgRegistryResolve.lean`.

---

## 3. Deliverables and Contracts

### 3.1 Manifests, Integrity, Legacy MD5, and Bounded Streaming ZIP (`src/{lib.rs,error.rs,manifest.rs,plugin_manifest.rs,integrity.rs,legacy_md5.rs,archive.rs,archive_zip64.rs}`)
- `manifest.rs` & `plugin_manifest.rs`: strict unknown-key rejection (`DecodeError::UnsupportedKey { path, key }`), `PackageKind::{Workflow, Plugin}` (reading legacy `"node-addon"`), safe package name regex, `integrity` with `format: "noko-pkg-sha256-v1"` (required on newly emitted `noko` manifests, optional ONLY on legacy `riela-package.json`, unknown format -> `INVALID_MANIFEST`), `DUPLICATE_MANIFEST` when both `noko-package.json` and `riela-package.json` exist, `noko-plugin.toml` strict decode via `toml`, `NativeBundleInspection` (`cache_status = "unsupported_legacy_dlopen"`, fail-closed before execution), and conversion to `noko_registry::PackageManifestView`.
- `integrity.rs` (`D21-W6-06`): pinned `noko-fsafe::Root` walk skipping `.DS_Store`, `__MACOSX`, `.git`, `.hg`, `.svn` and excluding root manifest file(s) from raw `files`; `UnsafeEntry` on symlinked root or any symlink/FIFO/socket/device; Unicode NFC via `icu_normalizer::ComposingNormalizer::new_nfc()` failing closed with `DuplicateNormalizedPath { normalized, first_raw, second_raw }` on collision; exact framed byte stream (`"noko-pkg-sha256-v1\0"` + `"meta\0"` + `u64_be(meta_bytes.len())` + `meta_bytes` + `"files\0"` + `u64_be(file_count)` + sorted `"file\0"` entries with `exec_bit` and length-prefixed path & content) distinguishing `workflow`, `plugin`, and `combined` shapes via `ring::digest::SHA256`.
- `legacy_md5.rs`: isolated safe pure-Rust RFC 1321 MD5 (`verify_legacy_md5`) for read-only `.rielapkg`/`riela-package.json` compat only.
- `archive.rs` & `archive_zip64.rs` (`IMPL-05-DR-03`):
  - Checked ZIP64 EOCD Locator (`PK\x06\x07`), ZIP64 EOCD Record (`PK\x06\x06`), and per-entry ZIP64 extra field (`0x0001`) resolution with single-disk (`disk == 0`, `cd_disk == 0`, `total_disks <= 1`), non-sentinel agreement, and archive-bounds checks BEFORE enforcing `MAX_ENTRIES = 100_000`, `MAX_ENTRY_BYTES`, `MAX_EXPANDED_BYTES = 4 GiB` or seeking.
  - Local vs central `name`, `method` (`0` Store or `8` Deflate), and general-purpose bit-3 (`0x0008`) agreement:
    - Ordinary (bit 3 clear): exact resolved local-vs-central `(crc32, compressed_size, uncompressed_size)` equality.
    - Streamed (bit 3 set): valid resolved local placeholders (`(0, 0, 0)` including ZIP64 `0xFFFFFFFF` sentinels resolving to `0u64` via local `0x0001`, or exact resolved central values), plus trailing data descriptor at `data_start + resolved_central.compressed_size` matching resolved central `(crc32, compressed_size, uncompressed_size)` — accepting 24-byte signed (`PK\x07\x08`) / 20-byte signatureless when `is_zip64_entry == true` and 16-byte signed (`PK\x07\x08`) / 12-byte signatureless when `is_zip64_entry == false`, failing closed on missing, truncated, or mismatched descriptors.
  - Streaming bounded decode via `miniz_oxide::inflate::stream::inflate` into a fixed-size chunk buffer (e.g., 32 KiB) enforcing `entry_limit = min(resolved_central.uncompressed_size, MAX_ENTRY_BYTES, remaining_total_budget)` BEFORE buffering or writing each chunk; immediate abort if actual output exceeds `entry_limit`; verify `actual_bytes == resolved_central.uncompressed_size` and `actual_crc32 == resolved_central.crc32` for every entry in private staging before publication; remove staging on any error; reject `..`, absolute/Windows-absolute paths, symlinks, special files; strip set-id/sticky bits; skip `__MACOSX`/`.DS_Store`; pure-Rust ZIP packer (`pack_archive`).

### 3.2 Lockfiles, Registries, Runner, GitHub/Publish, Scanner, Skills, and `pkgtxn` (`src/{lockfile.rs,registries.rs,search.rs,index.rs,runner.rs,github.rs,publish.rs,scanner.rs,pluginverify.rs,loop_readiness.rs,skills.rs,pkgtxn.rs,pkgtxn_recover.rs}`)
- `lockfile.rs`, `registries.rs`, `search.rs`, `index.rs`: `noko-lock.json` (fallback `riela-lock.json`), `select_registries` precedence, candidate root ordering, `noko-httpx` atomic cache refresh, sorted search/list/status & text/table renderers, `generate_index` verifying `noko-pkg-sha256-v1` + single-percent-encoded `archiveURL` + `--check` staleness + dual-schema reader.
- `publish.rs` and `index.rs` (IMPL-05-CONT-DES-02) preserve plugin-only shape. Publish records the validated tree's framed digest in `registry/<key>.json` field `checksum` before indexing. Index verifies the registry ID, package name (plugin ID), derived key and source path, then matches the current tree to that independent expectation before publishing. See design §5.3 for record fields and failure behavior.
- `runner.rs`: `run` & `temp-run` (temp extraction under `<wd>/.noko/tmp/nokopkg/<uuid>` with `Drop` cleanup, `--dry-run`, consumer-side `WorkflowExecutor::run_package_workflow`, exact `exit_code` propagation, `--scope direct` -> exit `2`).
- `github.rs`, `publish.rs` (`D21-W6-07`): strict GitHub URL parser, argv-only `noko-procrun` honoring `NOKO_GIT_EXECUTABLE` (fallback `RIELA_GIT_EXECUTABLE`) in both checkout & publish, stdout-only `rev-parse HEAD` validated `^[0-9a-f]{40}$`, publish staging under `<wd>/.noko/`, `--dry-run` non-mutating `PublishRecord`, `Direct`/`PullRequest` (`noko/publish-<key>`) using injected `Clock`.
- `scanner.rs`, `pluginverify.rs`, `loop_readiness.rs`, `skills.rs`: `Off|Warn|Reject` 7-rule static scanner (`<= 512 KiB` UTF-8 via `noko-fsafe::Root`, `[REDACTED]` excerpts `<= 160` chars), `pluginverify` fail-closed digest & action binding check, `loop_readiness_issues` / `loop_notification_warnings`, 5-vendor skill projection (`codex|claude|cursor|agents|gemini`).
- `pkgtxn.rs` & `pkgtxn_recover.rs` (`D21-W6-05`): exclusive `noko-flock` on `<scope-root>/packages/.packages.lock` + startup `recover_pkg_txn()`, single self-checksummed atomic `.pkg-txn.json` (`{ schemaVersion: 1, digest, record }`, `write_atomic` / single `unlink_at`, zero separate sidecar), topological sort with cycle detection, dual-path single durable commit point (`lock_changed == true` -> lockfile swap in `CommittingLock`; `lock_changed == false` unchanged-lock `ci` -> single-file `write_atomic(".pkg-txn.json", Committed)`), Step A/B/C idempotent rollback (vacate live to `.noko-*-discard-<txn>` + `rename_exclusive(backup, live)` with zero `ENOTEMPTY`), universal reader isolation (use a package-local, descriptor-relative read-only opener as specified in IMPL-05-CONT-DES-01 and `LockFile::from_file`; hold `Shared` from journal inspection through the final installed tree, lockfile and verified registry-view reads; an unavailable lock fails closed; a journal found in read-only mode yields `PendingPackageTransaction`; writable stores drop `Shared` -> `Exclusive` -> `recover_pkg_txn()` -> `Shared` -> verify `.pkg-txn.json` absent -> read), and locked `ci`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - In `archive.rs`, NEVER use `inflate_to_vec` without a hard chunk/total cap; use `miniz_oxide::inflate::stream::inflate` with a fixed 32 KiB buffer checking `entry_written + produced > entry_limit` BEFORE copying/writing!
  - In `archive_zip64.rs`, remember Python `zipfile(..., force_zip64=True)` puts `0xFFFFFFFF` sentinels + `0x0001` extra field (`0u64, 0u64`) in the local header even when the central header fits in 32 bits — setting `is_zip64_entry = true` whenever local `0x0001` is present ensures 24-byte signed / 20-byte signatureless descriptors parse cleanly.
  - Keep every `.rs` file strictly `< 1000` lines (split `archive.rs`/`archive_zip64.rs` and `pkgtxn.rs`/`pkgtxn_recover.rs`).
- **Required test cases (`crates/core/noko-pkg/tests/*.rs`, input -> expected)**:
  - **`noko-pkg-sha256-v1` & manifests (`D21-W6-06`)**: exact byte vectors for workflow-only, plugin-only, and combined shapes; workflow-selection or `noko-plugin.toml` `actions[0].executable`/`workflow_ids`/`host_scopes` tamper -> digest mismatch; collision fixture `{"a": "alpha\npath:b\nbeta"}` vs `{"a": "alpha", "b": "beta"}` -> distinct digests; standalone NFC `"caf\u{00e9}.txt"` == NFD `"cafe\u{0301}.txt"`; both present -> `DuplicateNormalizedPath`; strict decode of `integrity.format = "noko-pkg-sha256-v1"` passes; unknown format -> `INVALID_MANIFEST`; coexisting `noko-package.json` + `riela-package.json` -> `DUPLICATE_MANIFEST`; symlink -> `UnsafeEntry`; legacy `native-bundle` -> inspected read-only, fails closed before execution.
  - **Bounded streaming ZIP & ZIP64 (`IMPL-05-DR-03`)**:
    - Understated-size fixture (local & central declare `1` byte; DEFLATE emits `1 MiB` with matching CRC-32) -> rejected at `1`-byte boundary, zero files published.
    - Cumulative `MAX_EXPANDED_BYTES` exhaustion across multiple entries -> rejected at budget boundary, zero files published.
    - Valid ordinary `Store` & `Deflate` `.nokopkg`/`.rielapkg`/`.zip` -> round-trip cleanly.
    - Valid 32-bit streamed bit-3 `Store` & `Deflate` (16-byte signed `PK\x07\x08` AND 12-byte signatureless) -> extract cleanly; mismatched/truncated 32-bit descriptor -> fails closed, zero published files.
    - Valid small streamed ZIP64 `Store` & `Deflate` (local `0xFFFFFFFF` + `0x0001` zeroes, 24-byte signed `PK\x07\x08` AND 20-byte signatureless) -> extract cleanly; mismatched/truncated ZIP64 descriptor -> fails closed, zero published files.
    - Valid ZIP64 directory count within `MAX_ENTRIES = 100_000` (e.g., `65,536` entries via `PK\x06\x07`/`PK\x06\x06`) -> accepted; `> MAX_ENTRIES` or malformed ZIP64 EOCD -> rejected fail-closed.
  - **`pkgtxn` crash & reader-isolation matrix (`D21-W6-05`)**: interrupt before/after `Preparing` swap, before/after unchanged-lock `ci` `ApplyingTrees -> Committed` swap, before/after lockfile swap (`lock_changed == true`), before/after single `unlink_at(".pkg-txn.json")`; nonempty-directory overwrite rollback interrupted before vacate, after vacate to `.noko-pkg-discard-<txn>`, and after `rename_exclusive(backup, live)` -> all restore cleanly with zero `ENOTEMPTY`; unexplained live v3 -> `AmbiguousPackageTransaction` mutating nothing; crashed `.pkg-txn.json` -> read-only store fails `PendingPackageTransaction`, writable store auto-recovers before read; tampered `.pkg-txn.json` -> `AmbiguousPackageTransaction`.
  - **Installed reader interleaving (IMPL-05-CONT-DES-01).** Use barriers with public read-only status and installed plugin/workflow resolution on A v1. Pause each reader after its journal check, have a v2 updater attempt the exclusive lock, and establish that it cannot enter the swap until the reader returns the v1 tree and v1 lock digest. A subsequent read returns v2 with the v2 digest. Exercise an existing readable lock with write access denied, a missing lock and an unopenable lock. Only the first permits a read, with no files created or modified. Retain the pending-journal rejection and writable recovery/relock cases above.
  - **Plugin-only publish/index (IMPL-05-CONT-DES-02).** Publish a local plugin manifest and benign action file, then generate and check the index using its publication record. Assert the tree is still plugin-only. Remove the expected checksum and require failure. Restore the original record, change only the action file and require a digest mismatch. Both failures preserve the last good index, including when archive bytes have a valid `archiveSHA256`. Retain the workflow-only and combined vectors.
  - **Registry/Runner/GitHub/Publish (`D21-W6-07`)**: search auto-refresh via `wiremock`, `temp-run` exit-code propagation & temp cleanup, `--dry-run` publish non-mutating, stderr warning on `rev-parse HEAD` never contaminates `git_revision`, `NOKO_GIT_EXECUTABLE` honored in both checkout & publish, `FakeClock` timestamps.

---

## 5. Verification Commands and Completion Criteria

Use `.claude/agents/rust-coding.md` and `.codex/skills/rust-coding-standards/SKILL.md` for implementation. Invoke `.claude/agents/check-and-test-after-modify.md` after Rust changes. For each edit, freshly read the target and record its SHA-256 (or absence), expected edit and path in an immutable task-local intent snapshot. Check the preimage immediately before writing and record the postimage hash afterwards. On drift, preserve both intents, reread current source and reconcile serially after join before repeating affected checks. Keep these snapshots and command logs under this plan's evidence directory in `target/`.

Run in the foreground from the worktree root. Export this environment in each command shell:

- `CARGO_TERM_QUIET=true`, `RUSTC_WRAPPER=sccache`, `CARGO_TARGET_DIR="$PWD/target"`
- `CARGO_HOME=/Users/taco/gits/tacogips/noko/.mise/cache/cargo`, `SCCACHE_DIR=/Users/taco/gits/tacogips/noko/.mise/cache/sccache`
- `NEXTEST_STATUS_LEVEL=fail`, `NEXTEST_FAILURE_OUTPUT=immediate-final`, `NEXTEST_HIDE_PROGRESS_BAR=1`

For every command retain complete stdout/stderr under `target/IMPL-05-CONT/p5-07-noko-pkg/` with a distinct log per run. Record the command, final process exit status and log path. Formatting must show clean owned files, Clippy must typecheck all owned targets with zero warnings, and nextest must report a **positive executed count** for the scoped crate and a passing architecture suite. A partial log or an empty test run cannot satisfy acceptance.

- `CARGO_TERM_QUIET=true cargo fmt -p noko-pkg -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-pkg --all-targets --locked --offline -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-pkg --locked --offline`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked --offline`

### Completion Criteria
- [ ] The three installed-integrity regressions demonstrate trusted-lock verification for both resolver paths and locked replay, including matching-digest controls and preserved state on rejection.
- [ ] All `noko-pkg` modules (T1–T2) implemented under `unsafe_code = "forbid"` with every `.rs` file `< 1000` lines
- [ ] All `PkgRegistryResolve.lean`, `D21-W6-05`..`D21-W6-07`, `D21-W6-09`, and `IMPL-05-DR-03` (including 32-bit & ZIP64 descriptors and streaming output bounds) regressions pass
- [ ] Both IMPL-05-CONT-DES-01 and IMPL-05-CONT-DES-02 public-entry regressions pass
- [ ] All verification commands exit `0` and Progress Log updated
- [ ] Record every §§1, 3 and 4 requirement and each completion item against a normal public entry point, a named regression with its observed result, and the corresponding Lean definition/theorem where modeled. Explain filesystem and other integration assertions outside the model. Keep the coverage record with the task-local evidence.
- [ ] Independent defensive source review confirms the public paths enforce the contracts. Fix findings, repeat the relevant checks, and record the final logs and positive executed count in this plan's progress log.

---

## 6. Progress Log

Update only this plan's progress after each session with completed and pending tasks, named tests, counts, findings, fixes, exit statuses and evidence paths. The runner owns local Git commits and the AGENTS.md Git Email Privacy Gate. At serial integration, verify both waves together with `cargo fmt -- --check`, `cargo clippy --all-targets --locked -- -D warnings`, `cargo nextest run -p noko-archtest --locked --offline`, and `cargo nextest run --locked` in the declared environment. Check every repository Rust source for fewer than 1000 lines, including new files. Reconcile any drift and reverify fixes before updating Phase 5 progress and `impl-plans/HANDOVER.md`; the workflow's `plan-archive` node moves the two completed plans to `impl-plans/completed/`.

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Creation)
**Tasks Completed**: Authored Wave 5 `noko-pkg` implementation plan.
**Notes**: Depends on `p5-05-noko-dirtxn` and `p5-06-noko-registry`.

### Session: 2026-11-29 (IMPL-05-CONT checkpoint planning)

Checkpoint wave 2 is planned. Implementation, public-entry tests and independent review are pending.
