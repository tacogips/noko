# IMPL-05-CONT Wave 2: Package Manager Crate (`crates/core/noko-pkg`)

**Plan ID**: `p5-07-noko-pkg`
**Status**: Completed
**Parent Umbrellas**: `impl-plans/active/p5-pkg-registry.md` (T1–T2)
**Plan Path**: `impl-plans/completed/p5-07-noko-pkg.md`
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
| T1 | Use the accepted registry view to implement §3.1 manifest conversion, integrity, legacy checksum and archive I/O. Test each package shape, archive branch and error outcome in §4. | Verified |
| T2 | Use T1 for §3.2 installed reads, transactions, locked replay, source/runner, publish/index, scan and projections. Exercise public package operations with the §4 local fixtures. | In progress |

`noko_registry::PackageManifestView` is the public, registry-owned package description shared between waves. It carries package name, version, normalized kind, workflow entries, integrity status (`verified`, `mismatch`, `unverified`) and plugin action views. Each action binds plugin ID, action name, workflow IDs, pinned executable and declared host scopes as modeled by `PluginActionBinding` in `formal/NokoSpec/Runtime/PkgRegistryResolve.lean`. Package decoding and digest verification belong to `noko-pkg`. Catalog selection, ambiguity and effective-scope decisions belong to `noko-registry`. A higher-ranked mismatch must reach the resolver as a failure, never disappear from the candidates.

Use the public view produced in p5-06 and inspect its exports before writing the conversion. For IMPL-05-CONT-DES-01/03, use `crates/foundation/noko-flock/src/file_unix.rs:LockFile::from_file` after the §5.3 safe descriptor checks. In a serial package-only dependency synchronization before locked checks, add `rustix = { workspace = true, features = ["fs"] }` under `cfg(unix)` in `crates/core/noko-pkg/Cargo.toml`, run `cargo metadata --offline --format-version 1`, and inspect `git diff -- Cargo.lock`. The initial lockfile delta adds `rustix` to the `noko-pkg` dependency list. T2 also adds the already-pinned workspace `http-body-util` edge for incremental reads from the existing `noko-httpx` response. The resulting lockfile delta is limited to these two direct entries. Resolve unrelated drift serially before verification.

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
- Limit dependency changes to the existing workspace Rustix filesystem edge for Unix and the existing workspace `http-body-util` edge for streaming archive downloads. Update only the `noko-pkg` entry in `Cargo.lock`.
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
- [x] The three installed-integrity regressions demonstrate trusted-lock verification for both resolver paths and locked replay, including matching-digest controls and preserved state on rejection.
- [x] All `noko-pkg` modules (T1–T2) implemented under `unsafe_code = "forbid"` with every `.rs` file `< 1000` lines
- [x] All `PkgRegistryResolve.lean`, `D21-W6-05`..`D21-W6-07`, `D21-W6-09`, and `IMPL-05-DR-03` (including 32-bit & ZIP64 descriptors and streaming output bounds) regressions pass
- [x] Both IMPL-05-CONT-DES-01 and IMPL-05-CONT-DES-02 public-entry regressions pass
- [x] All verification commands exit `0` and Progress Log updated
- [x] Record every §§1, 3 and 4 requirement and each completion item against a normal public entry point, a named regression with its observed result, and the corresponding Lean definition/theorem where modeled. Explain filesystem and other integration assertions outside the model. Keep the coverage record with the task-local evidence.
- [x] Independent defensive source review confirms the public paths enforce the contracts. Fix findings, repeat the relevant checks, and record the final logs and positive executed count in this plan's progress log.

---

## 6. Progress Log

Update only this plan's progress after each session with completed and pending tasks, named tests, counts, findings, fixes, exit statuses and evidence paths. The runner owns local Git commits and the AGENTS.md Git Email Privacy Gate. At serial integration, verify both waves together with `cargo fmt -- --check`, `cargo clippy --all-targets --locked -- -D warnings`, `cargo nextest run -p noko-archtest --locked --offline`, and `cargo nextest run --locked` in the declared environment. Check every repository Rust source for fewer than 1000 lines, including new files. Reconcile any drift and reverify fixes before updating Phase 5 progress and `impl-plans/HANDOVER.md`; the workflow's `plan-archive` node moves the two completed plans to `impl-plans/completed/`.

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Creation)
**Tasks Completed**: Authored Wave 5 `noko-pkg` implementation plan.
**Notes**: Depends on `p5-05-noko-dirtxn` and `p5-06-noko-registry`.

### Session: 2026-11-29 (IMPL-05-CONT checkpoint planning)

Checkpoint wave 2 is planned. Implementation, public-entry tests and independent review are pending.

### Start of T1

The registry plan cleared its final independent review with 235 registry tests and 28 architecture tests passing. The registry-owned package view is available for T1. The serial Unix Rustix filesystem dependency update passed offline Cargo metadata. The lockfile adds only the existing Rustix version to the noko-pkg dependency list. See target/IMPL-05-CONT/p5-07-noko-pkg/serial-rustix/ for the original files, hashes, Cargo status and exact delta check.

T1 implementation is dispatched. The installed-package and transaction work remains sequenced after T1.

### T1 first implementation handoff

The first Riela implementation step completed with a partial handoff. The
wrapper reached its one-step limit. The saved implementation result records
draft archive, ZIP64, integrity and manifest modules and reports the opened
file identity gap in live integrity verification. Intermediate tests passed
10 package cases, six archive cases and two integrity cases on their respective
source revisions. The final source has eight Rust files and a maximum of 265
lines per file. Final package format, Clippy, nextest and architecture
verification remain pending.

Independent checks replayed 288 reference MD5 inputs against a byte-identical
snapshot of the legacy module and confirmed the archive fixture checksums and
ZIP descriptor layouts. Observations from the moving archive draft identify
whole-file buffering, physical archive range checks and staged publication for
remediation. The package source is now split by file ownership between manifest
and integrity work and the archive work. The existing descriptor-relative
copy and private capture APIs are candidates for a scoped identity repair.
Evidence is under `target/IMPL-05-CONT/p5-07-noko-pkg/`. T2 remains
sequenced after accepted T1.

### T1 frozen archive and integrity follow-up

The package archive now uses bounded compressed and decoded buffers,
checked ZIP64 and local record ranges, Store and Deflate packing, an
owner-private stage, and exclusive publication. The package extraction
entry point selects root-level or single-wrapper manifests before
publication. The source and destination checks use the shared regular-file
descriptor identity helper. The archive tests generate their own fixtures.

The frozen archive scope passed 20 focused tests, including 65,536 ZIP64
entries in both extraction and repacking. Owned formatting and all seven
file fingerprints matched. The combined Clippy run still reports two
legacy MD5 chunking lints. The other T1 scope previously passed 16 focused
tests. Its bounded inspection is moving to direct checked file streaming
so it can skip ignored directories without a tree copy. Combined source
verification and both independent review gates remain pending. Evidence is
under `native-t1-archive/`, `native-t1-manifest-integrity/`, and
`parallel-t1-checkpoint/` in this plan's target directory.

### T1 combined run and independent review repair

Frozen source passed all 38 package tests and 28 architecture tests.
Strict Clippy, formatting, dependency scope, artifacts, whitespace and
file-length checks passed. All 1,181 hashed inputs and both author
fingerprints matched. A separate normal-entry round trip passed for
Store and Deflate, verified the combined package's digest and registry
view, and reported mismatch after an action-file edit.

The Riela test-integrity review requested five corrections. The
manifest scope will bind the independent exact frames to decoded typed
manifests and canonicalize the digest on emission. The archive scope
will enforce declared size before creating its stage, resolve classic
ZIP64 count sentinels independently, and verify isolated local-header
agreement. The coordinator will replay the original nine ZIP fixtures
on the revised source, including the 65,536 regular files. T1 status
remains in progress. Results and the original coverage are in
`independent-t1-package-final/`.

### T1 first review corrections verified

The two manifest findings are covered by a direct literal-digest JSON
check and by three real typed package shapes matched against independent
canonical metadata bytes, complete frames and live tree hashes. Archive
repairs now reject declared limits before staging, accept both legitimate
mixed classic count sentinel orders, and isolate ordinary and streamed
local-header tuple checks.

The frozen revised package passed 44 tests with zero skips, 28
architecture tests and all six focused repair tests. Formatting, strict
Clippy and all scoped checks passed on 1,181 matching inputs. All nine
original ZIP fixture hashes and all extracted bytes matched, including
65,536 regular files in the original ZIP64 archive. The original replay
and package checks agree on all 15 package Rust file hashes. The revised
T1 test-integrity review is underway. Logs and proof crosswalk are under
`independent-t1-package-repair-final/` and
`original-zip-current-source-replay/` in the package evidence directory.

### T1 follow-up review

Test integrity verified the seven earlier repair postimages, the six
added regressions, and the preserved prior coverage. The reviewer
identified explicit null tags compatibility with the pinned Swift
decoder and requested independent trusted-versus-declared digest
mismatch controls and a precise short decoded-length regression. Those
three follow-ups are in progress. The revised Store and Deflate
combined-package round trip also passed on matching package hashes.
The current scoped review record is in
`independent-t1-package-repair-final/riela-test-integrity-repair.json`.

### T1 manifest and decoded-length follow-ups verified

Current and legacy manifests distinguish an omitted tags field from an
explicit malformed value and preserve an explicit empty array. The
registry-view regression independently proves failure for a wrong
trusted digest and for a stale declared digest. A public Store fixture
with matching headers and CRC rejects output one byte shorter than
declared without leaving staging. Restoring the exact length extracts
the expected bytes.

The frozen package passed 46 named tests, all three exact review cases,
and 28 architecture tests. Formatting, strict Clippy, dependency scope,
file length, artifacts and whitespace passed with 1,181 matched input
hashes. Seven archive producer hashes bind the original nine replay
results to the latest archive implementation. Current evidence is under
`independent-t1-package-strictness-final/`. Independent review has
resumed on this scope.

### T1 first adversarial package-admission review

The independent test-integrity gate accepted all 46 package tests and
the prior repair evidence on 1,181 matching inputs. The adversarial
gate then found three package-admission defects. A package-relative
action could receive a verified binding without digest coverage for
its file. Packing could publish an archive with a stale declared
SHA-256. Package extraction could publish an invalid root before typed
manifest validation. The repair checks admitted action paths against
the hashed inventory, checks the exact staged package before archive
publication, and runs typed root admission before extraction
publication. The generic ZIP reader and writer retain their separate
archive contract. Evidence and both current Riela dispositions are
under `independent-t1-package-strictness-final/`.

### T1 exact staged admission repairs verified

Verified package-relative actions now require regular executable
payload coverage from the admitted digest inventory. Checked Store
and Deflate packing verifies the exact staged ZIP and rejects stale
input declarations before publication. Checked extraction validates
typed direct and wrapped package roots before publishing. The
regressions exercise same-destination retry, explicit legacy read-only
behavior and preserved plugin-only shape.

The frozen implementation passed all 54 package tests and all 12
focused admission and generic archive tests. Formatting, strict
Clippy, source, artifact, dependency and whitespace checks passed.
The 28-test architecture run had one leak marker in parallel, which
did not recur in the serial 28-test check. All 1,182 workspace inputs
and the native scope fingerprints matched. The original nine-archive
replay on this frozen tree is in progress. See
`independent-t1-package-admission-final/`.

The checked public Store and Deflate round trips passed with matching
package source hashes. Each rejected a stale declared checksum and
a different trusted digest while preserving the source and leaving
no output, then packed and extracted the restored package and verified
its bound action bytes. The nine original ZIP files also replayed on
the admission repair, including an exact-byte check of 65,536 regular
files in the large ZIP64 case. The current evidence links 47 named
contract tests from 54 passing tests. The independent package-admission
review is running.

### T1 version-control archive follow-up

The independent test-integrity gate accepted the staged admission
repairs on the 54-test source. Adversarial review closed the
action-coverage, checked packing and typed extraction findings. Its
remaining finding is that checked packing includes version-control
members even though the digest excludes them. The follow-up omits
version-control directories and file markers from checked output,
preserves the source and unsafe-entry checks, and verifies actual
Store and Deflate member lists. Evidence for the current decisions is
in `independent-t1-package-admission-final/riela-before-vcs-repair.json`.

The frozen follow-up omits version-control members from checked
package output and verifies unsafe entries even beneath omitted
paths. Store and Deflate passed a separate central-directory probe
which compared checked omission, generic retention, intended
package bytes and intact inert source fixtures.

The named package run passed 56 tests and the serial architecture
run passed 28 tests. Exact, formatting, strict Clippy, artifact,
dependency, file-length and whitespace checks passed. All 1,182
input pairs matched. Eleven reader and shared production hashes
bind the completed nine original ZIP replays to the current raw
extraction path. Evidence is under
`independent-t1-package-vcs-final/` in the package evidence root.
Independent review is running on this frozen source.

### T1 accepted and T2 started

The combined package source passed 56 named tests with zero skips and 28
architecture tests. Formatting, strict all-target Clippy, dependency scope,
artifact and whitespace checks passed. All 1,182 source fingerprints and
both owner-recorded manifests matched. The longest package Rust file is 925
lines. The Package Registry Lean model matched the prior successful
130-job build input. The existing Cargo notice for the unused future-T2
noko-httpx manifest dependency remains pending T2.

The independent Riela test-integrity and adversarial gates accepted the
frozen T1 source after the review corrections. The original nine archives replayed with all extracted regular-file bytes matched, including 65,536 files in the ZIP64 directory fixture. See target/IMPL-05-CONT/p5-07-noko-pkg/independent-t1-package-vcs-final/
for the named tests, crosswalk, matching inputs and gate records. The
package lockfile and persistent store-lock foundation are the first T2
implementation assignment. Full p5-07 acceptance remains pending T2 and
serial Phase 5 integration.

The T2 lockfile and store-lock foundation is running in Riela and
has begun writing the lockfile module. Separate Rust coding scopes
are active for registry discovery and index generation, and for
pre-install policy, loop readiness and skill projection. Their
ownership is disjoint while the foundation owns the crate module
declarations. The installed transaction, source and publish
integration, and runner remain in the T2 workstream.

### T2 store foundation and parallel implementation

The Riela lockfile and store-lock node completed. Its final source
passed 61 package tests, 28 architecture tests, formatting and
strict Clippy. The five scoped verification files matched the
author fingerprints and passed independent focused checks. The
independent reviewer found that both lock acquisitions must recheck
the stored leaf inode after acquiring flock. That repair is running
as a separate store-only scope.

The policy, registry/index, GitHub transport and journal foundations
now have source files in the worktree. Package policy and registry
module declarations are linked. The GitHub and journal modules are
staged for their respective integration points. The installed-reader
scope has started against the shared lock and accepted package
verification APIs. T2 remains in progress for installed recovery
and mutation, source and publishing integration, and the combined
verification and review.

### T2 installed reader and transaction checkpoints

Native verification after linking the installed reader passed 21 focused
tests across installed integrity, persistent lock, registry index and
GitHub source contracts. The installed cases exercise workflow and plugin
ranking, denial while a transaction journal exists, and shared-lock
retention during a callback. The durable canonical workflow locator
still requires transaction integration.

The Riela lock repair rechecks the current leaf inode after both shared
and exclusive acquisition. Both focused regression tests and all 28
architecture checks passed. The registry/index owner froze its scope
after six focused tests, formatting and strict Clippy passed.

The first transaction engine attempt found that the recovery classifier
required an existing lock digest. Fresh install requires an explicit
absent before-state and a real replacement lock at commit. The journal
interface is being corrected and filesystem implementation has resumed
against that interface. The package runner and publication are active
separately. Whole-package verification and independent review are pending.

The corrected journal and recovery classifier passed 11 isolated
tests, including the fresh-install commit boundary. The policy owner
froze the scanner, loop readiness and five-vendor skill staging after
11 focused tests and strict Clippy passed. Its independent replay
matched the pinned Swift classification and order for 157 findings.
The combined 21-test installed/registry/source/lock scope also passed
strict Clippy after the concurrent scanner edit was reconciled.

Installed reader review identified a missing durable locator and the
need to revalidate tree and lockfile evidence after the callback.
Follow-up implementation is active. The publication draft is linked,
but its initial fixture run failed and the live publication path is
still in progress. Package source materialization and installed
workflow plugin verification have been assigned. The durable engine,
locked replay integration and combined gates remain open.

### T2 execution capture and recovery integration

Independent testing confirmed both stale-inode lock regressions and
the four installed-reader cases. It identified gaps in callback-time
drift detection, rank preservation and durable provenance. The
installed reader follow-up is adding exact post-callback evidence and
testing real plugin inspection. The admission receipt is a private
detached store record, bound to the lock entry and verified stage,
to be written and removed by the same transaction as package trees.
This permits unchanged-lock replay to preserve the original lock
bytes and leaves portable lockfiles independent of local paths.

The linked runner draft exposed a compile error in its legacy
execution check. The follow-up implements a verified private capture
for installed workloads and resolves in-package node references.
Materialization and plugin verification are linked. The install
planner is building dependency order and exact-byte locked replay
plans separately from filesystem mutation.

The transaction helper is moving to audited Root operations to
preserve the package-only scope and the design's filesystem boundary.
A dedicated private staging directory contains temporary artifacts.
The authoritative journal still changes at one same-directory rename.
This implementation has not passed the whole-package gates.

A combined run using the default temporary directory passed all 30
focused tests across seven binaries. The independent architecture
run passed all 28 tests. The only hash change during the 30-test
run was in the unlinked transaction engine. The install planner
then passed four focused tests and its recorded 113-test package
and 28-test architecture runs. Its locked replay plan retains the
exact trusted input bytes.

The journal I/O helper passed six isolated tests. The receipt kind
is now constrained to an authorized package-keyed namespace with
an exact backup sibling. Journal record and recovery classification
passed 13 isolated tests with strict Clippy and format checks. The
receipt reader/capture is connected on the read side. Durable engine
integration and write-side recovery remain in progress.

Four publication tests passed, including rollback when indexing
fails. The original Swift implementation now pins the exact five
metadata projection schemas for the publication follow-up.
Materialization review identified a raw archive descriptor-binding
gap and incomplete remote and installed provenance. Those repairs
are active. A visibility-only registry bundle seam exposing existing
origin-aware node materialization passed 14 scoped tests and is
available to the runner follow-up. Store orchestration is active.

### T2 package store read and recovery wiring

The installed receipt passed 12 independent tests against frozen
source. The plugin verifier passed four independent cases, including
direct user-scope selection and an invalid higher-ranked project
candidate. The skills correction compares ancestor identity while
retaining exact target-leaf evidence. Five skill checks passed in
repeated parallel and serial runs. The 120-test package run passed
before the package-store declaration was linked.

The Unix package-store module is linked. All four independent focused
store tests passed. Review identified exact administrative leaf
spelling, retention of the persistent lock inode across recovery
upgrades, and cleanup after partial staging as follow-up work.
The lock helper is adding a reopen-only exclusive mode for recovery,
so a missing lock inode cannot be silently recreated by a reader.

The first complete-phase engine draft passed six isolated tests. It
remains unlinked while the production restart entry point, audited
journal I/O and target digests are connected. Target digests bind
actual files or trees, including prior trees with invalid manifests,
while package authorization binds the independently verified framed
package digest. Type authorization must be checked separately so a file
digest can never qualify a receipt as a tree. The final package
operation API and full recovery matrix remain in progress.

The lock-upgrade helper now reopens the existing lock through the
same checked read-only descriptor path as Shared. Explicit lock
initialization uses the audited filesystem API. Its eight focused
tests passed, including exclusive locking of a 0400 file on macOS,
case alias rejection and stale inode rejection. The raw transaction
target observer separately passed three harness tests and strict
Clippy. It is available to the durable engine wiring.

The runner's origin-aware node reference, installed capture, exit
mapping and substituted-leaf tests passed in the 141-test package
run. All 28 architecture tests passed. Strict Clippy reported a
mutex guard across await in the concurrently edited materialization
test. Runner cleanup still needs an owned temporary capture when a
tree copy fails before returning an inode. That follow-up is active.

The project's installed trees and portable lockfile must support
separate pinned roots. The reference project layout uses a hidden
package directory under the working directory and a lockfile at the
working directory root. The package-store and engine wiring must
preserve that layout and keep exact raw legacy lock bytes during
unchanged-lock replay. The pinned reference files are in
`t2-engine-link-checkpoint/` with their hashes.

The materializer passed nine independent linked tests and the GitHub
transport passed nine more. The store-entry implementation passed
five focused tests. Their Riela package runs passed 143 tests and
all 28 architecture checks on their respective inputs. The runner's
partial-capture cleanup then passed ten focused tests and strict
Clippy. Publication and engine sources were still changing during
the coordinator's separate 144-test run.

Independent HTTP review found that a normal full response could be
buffered up to the archive's wire limit, and a large ranged download
could require tens of thousands of requests. The incremental repair
uses the existing HTTP response and the already-locked body utility
from the workspace. The package manifest and lockfile changes were
verified as one existing dependency edge. Work remains on stream
handling, separate lockfile root wiring, and converting authorized
skill paths into transaction destinations.

### T2 production transaction and publication review

The separated package and lockfile roots are now available in
PackageStore. Its focused, formatting and strict Clippy checks
passed. That run passed all 159 package tests and all 28 architecture
tests. The same-scope engine passed 10 isolated tests. Its independent
review identified required startup authorization, target-kind binding,
parent synchronization and safe restart after partial retirement.
The cross-root engine and public same-guard operations are active.

The verified external vendor path and target placement helpers passed
15 isolated checks with strict Clippy. They preserve a pinned sibling
parent so a configured Codex home can use another volume. Publication
passed nine independent tests. The publisher outcome follow-up covers
precommit rollback and uncertain remote outcomes. The selected registry
also needs to match Git's effective fetch and push destinations.

The HTTP adapter now streams a single bounded response to a checked
private stage and verifies it independently before extraction. All
14 focused tests and strict Clippy passed on matching source hashes.
Public transaction recovery, commit and locked replay gates remain
open. No Phase 5 commit or merge was performed at this checkpoint.

The transaction, journal, target observer and layout modules are now
declared in the package crate. The focused Nextest run compiled the
crate and passed all 41 selected tests with matching Rust source
fingerprints. The current Lean worktree build passed all 130 jobs,
with matching formal source fingerprints. That does not establish
the public mutation path. Strict Clippy still flags draft engine
code before its public consumers are linked, and package formatting
still tracks concurrent publication changes.

The next integration connects pinned-root commit and restart recovery
through install, update, remove and locked replay. The publication
destination helper is independently verified and requires the
effective fetch and push repository to match the configured GitHub
registry. Its transport call sites remain to be connected.

The journal can now bind an exact configured lockfile root and
persist a canonical or unchanged legacy selector. Its Riela run
passed all 197 package and 28 architecture tests at its recorded
revision. The separate lock parent still needs to be used by the
engine for actual file reads, staging and durable replacement.
A scoped repair is active. The public CI entry is being wired to
acquire source material outside the exclusive store lock and
revalidate the original lock snapshot before staging.

The new read-only manifest synthesis helper passed three isolated
tests. Publication will write the generated manifest only inside a
checked private copy before publishing. The interrupted-retirement
helper is also in progress so package recovery need not rehash
partially deleted retired files.

### T2 public store bridge and engine rooting

Public install, update, remove and locked replay now enter the real
engine under a retained package guard and independently configured
lockfile root. The public suite passed four of six tests. The lock
replay test first proved rejected source mismatch preserves the
live package and raw lock bytes. The install/update/remove test
passed initial install and overwrite rejection. Both later positive
paths stopped at the same engine invariant. The engine compared
raw live rollback evidence with the framed package admission digest.
The workflow follow-up also needs to bind recreated receipts to the
separate lockfile root.

The private restart-safe retirement helper passed four isolated
tests, strict Clippy and formatting. It is linked for the engine
to consume. Publication now has outcome types and keeps its lock
through transport. Its source and destination admission follow-up
is active. Full package gates and the Phase 5 merge remain pending.

The linked separate-lock-root and retirement run passed 18 focused
tests. It includes canonical install in separate directories,
unchanged legacy replay with no canonical file, and recovery from
an interrupted lock rename.

A controlled workspace copy reproduced the package-store scope and
changed only the engine's live raw tree observer and receipt lockfile
root. All six public contract tests passed in that copy, including
the two previously failing positive paths. The exact engine delta
and test log are in `t2-preimage-controlled-replay/`. The shared
engine is still owned by its live workflow run and needs the fixes
applied and rerun there. Mixed package, receipt and external skill
recovery remains open.

The publication admission workflow now calls the verified effective
Git destination check and uses private manifest synthesis. Its
source passed 12 publication integration tests and six unit tests.
The independent shared-worktree publication run also passed all 12
integration cases. The remaining outcome and behavioral follow-up
covers partial Git staging rollback, typed errors after a successful
push, and manifestless publication through the public entry point.

The external-volume skill transfer helper was linked after four
focused tests, strict Clippy and formatting passed. It verifies the
source and bounded staged bytes and leaves the live target untouched.
The current engine still needs to call it from mixed-target commit
and recovery. The shared engine lease remains with the active
separate-lock-root workflow, so the two verified package-store fixes
have yet to be applied on that tree.

The expanded controlled replay passed nine of ten public store
tests with the same two engine corrections. New passing cases
cover fresh project initialization, stale portable lock root
rejection, and unchanged legacy replay followed by canonical
publication on a real update. The external skill test stopped in
its current-manifest fixture before entering the engine. Its
fixture and the mixed-target engine remain under implementation.
A separate workflow is implementing the typed physical-target
observation and movement needed for cross-root transactions.

The separate-lock-root implementation passed 14 focused engine
tests. After its workflow released ownership, the exact two
controlled fixes were applied to the shared source. The first
public run passed nine of ten tests, including positive locked
replay and public install, update and removal. The follow-up
non-skill scope passed 15 tests, including writable recovery and
an exact legacy-to-canonical migration.

The corrected external skill fixture now reaches the shared
engine and exposes its mixed-batch rejection. The mixed-target
workflow is active. Its typed movement helper will use the
existing audited relative rename under the pinned scoped parent,
with private artifact directory checks and retained writer guard.
The engine must preserve pending journal evidence if an identity
changes during movement. Phase 5 remains unmerged.

The realized publication outcome workflow and its independent
shared-source replay each passed 15 public tests. The cases cover
failed partial Git staging with owned index restoration and a
confirmed push followed by failure to write local projections.
Public manifestless and remote-admission checks are still being
added. The source was fingerprinted before and after replay.

The typed physical-target helper passed four tests and strict
Clippy. The helper is linked under Unix. The mixed transaction
engine still needs to use it for actual staged paths and recovery.
Independent store review identified a missing persistent-lock check
when a transaction residue already exists, and a need to bind the
legacy fallback bytes during a canonical migration. The bootstrap
repair is active. The migration evidence and mixed recovery remain
open before the final Phase 5 verification.

The bootstrap guard now refuses to recreate a missing persistent
lock over existing transaction evidence. The independently replayed
non-skill PackageStore suite passed all 16 tests with matching
source hashes. The mixed-target transaction remains in its active
workflow. Its recovery work also needs to bind the original legacy
lock bytes when migrating to the canonical lockfile.

The new public publication-admission tests proved that dry run,
independent framed integrity, and effective remote rejection work.
The live manifestless case exposed a version-control directory leak
in the temporary synthesis path. The repair routes the private
synthesized package through the checked distribution path before
copying it to the registry.

The manifestless publication repair passed all 18 public
publication tests. The new live case verifies an independently
calculated digest and excludes version-control entries from the
registry copy while preserving the authored files. Remote mismatch,
multiple push destinations, and sensitive diagnostics are also
covered by fake Git tests.

The mixed-target workflow tightened lock artifact permissions
and removed the retry under a new operation's narrower authority.
Its audit exposed a gap in nested artifact renames. The audited
filesystem rename opens each relative parent, which can revisit
a substituted artifact directory. Mixed transactions now use
direct reserved physical sibling names under each pinned target
parent. The logical journal paths remain unchanged. With both
rename arguments limited to one leaf, the audited helper only
duplicates the existing physical parent descriptor. The physical
layout repair and the engine wiring have disjoint active owners.


The flat target layout, verified sibling movement, and stage transfer
are implemented and frozen. The exact helper sources passed all 20
focused tests, strict Clippy, and scoped formatting. Evidence is in
`target/IMPL-05-CONT/p5-07-noko-pkg/native-t2-txn-flat-targets`.
The current formal specification built successfully with 130 jobs.

For canonical migration, the pending record must bind the exact legacy
fallback selected under the exclusive lock, separately from the absent
canonical preimage. The public recovery regression will change the
legacy bytes after journaling and verify that both the journal and every
package artifact remain intact. A matching fallback must allow recovery
without changing the legacy inode or bytes. Recovery also needs a
verified terminal path when removal's old package and lock backup have
already been retired. That path can clear journal bookkeeping after
checking terminal state, without granting the journal authority to move
or remove any target.


The first real flat PackageStore and transaction run passed all 32
focused cases, including fresh external Codex skill installation,
repeated locked replay, update, and explicit overwrite. All 28
architecture tests also passed. Strict package lint and public
restart tests remain open.

Independent recovery review found that moving the old lock backup even
to a private retirement bucket can strand a committed removal before
the package backup is gone. Fresh rollback can likewise lose the
staged lock and verified package recipe needed to authorize skill paths.
Live recovery must remain independent of journal-supplied names. Keep
the checked lock and package sources available until they have served
as authority for all dependent cleanup, and prove terminal cleanup
under the bound physical parents. An impossible artifact role cannot
authorize removal of a fabricated retirement entry.

The publication test-integrity review completed and identified six
contract gaps. It confirmed the earlier manifestless fix. Repairs are
running for exact Git index ownership, the pushed commit object,
regular-file replacement during finalization, changed descendants
during tree cleanup, trusted-record collisions, and optional cache
backend fields. Publication acceptance remains open.


The frozen mixed engine passed 54 focused tests with formatting and
strict package Clippy. The public legacy migration regression then
reproduced acceptance of a re-encoded legacy lock with equivalent
JSON. Canonical recovery now binds the exact legacy bytes selected
before journal publication. It rejects drift before cleanup and is
able to resume when the original bytes return, preserving the legacy
file inode. All 32 focused store and journal tests passed after that
change. Evidence is in
`target/IMPL-05-CONT/p5-07-noko-pkg/native-legacy-migration`.
Retirement now reissues a parent durability barrier even when its
bucket was removed during an earlier attempt. All four focused
retirement tests passed. Durable skill-parent identity, retirement
ordering, and terminal restart coverage remain in progress.

The first publication repair passed the 18 publication tests and
completed the optional cache field change. It partially addressed
exact-commit push, projection finalization and collision handling.
Its whole-package run encountered the intentional legacy-migration
red checkpoint, later repaired above. The publication-specific
ownership and filesystem regression cases still need to pass
before the publication changes can be accepted.


Durable flat recovery now binds the package store, the independent
lock parent, the original persistent flock, and the physical parent
of each package, receipt, or skill. An alternate Codex home or
a replaced parent is rejected before tree movement. Live receipts
are checked for owner-private permissions and one link. Preparation
also rejects overlapping physical destinations. The exact frozen
47-test replay and scoped strict Clippy passed. The binding evidence
is in
`target/IMPL-05-CONT/p5-07-noko-pkg/native-package-store-orchestration/flat-restart-binding`.

Publication's new public tests reproduced recursive deletion of an
independently added descendant and finalization through a detached
staging directory. Cleanup now revalidates bounded descendant paths,
bytes, modes and inodes before recursive retirement. Retained staging
and projection parents are rebound before finalization. Trusted record
and post-push file publication use exclusive sibling moves so a newly
appearing destination cannot be overwritten. The scoped publication,
tree digest, and injected destination replacement run passed all 10
tests in `target/IMPL-05-CONT/p5-07-noko-pkg/native-publish-ownership`.
Git ownership tests are being reconciled with the private-index
transport. Ordered and terminal retirement remain open.


Public writable recovery now has an observed red/green regression for
interruption after committed removal swept the last old-lock backup.
Restarts retain and reject an unexpected backup without change.
The normal sweep keeps checked administrative files at their original
names through target and journal-temp cleanup. The journal-only tail
checks pinned parents and terminal target state. The first combined
recovery gate passed 52 tests. The follow-up mixed rollback regression
reproduced a separate failure after restoration of a preexisting
standalone skill. Its checkpoint and owned assembly cleanup are being
integrated. The resumed target bucket sweep still needs durable
pre-move inode receipts for each retired entry.

The publication Git freeze passed all 24 public contracts with strict
Clippy and formatting. The implementation stages exact owned leaves
in a private index and pushes the retained commit object from a
dedicated publication ref. The caller's checked-out HEAD and shared
index stay in place. Disposable Git tests exercise failure, a moving
HEAD, content filters and file-to-directory replacement. A Riela
test-integrity re-review of all six publication findings is running.


The restored standalone skill and terminal journal regressions now
pass together with the retirement helpers (six tests). A reconstructed
bucket entry with a correct self-described inode fails verification
against the recorded original inode. The helper implementation and
forged-slot regression are ready; the engine still needs to persist
the proof before moving targets and to check it before any resumed sweep.
Owned assembly cleanup has a separate checkpoint before removal of the
last independently verified package source.

Riela's publication re-review identified five further cases. The two
Git corrections passed a red/green run of 27 publication tests.
The private index rejects inherited leaves outside the admitted set.
A known failed tree write can roll back the publication when ownership
and HEAD still match, and failure to retain a known commit reports its
SHA. Evidence is in
`target/IMPL-05-CONT/p5-07-noko-pkg/native-t2-publish-git-review-followup`.
The three initial-projection, tree-retirement, and late-record conflict
findings remain in the active scoped Riela repair.


The target retirement inode evidence is now written into the same journal
before the first retirement rename. Recovery refuses pre-checkpoint
buckets, newly introduced slots, or occupant inodes that differ from the
recorded ones. An end-to-end public restart fixture rejects a
self-consistent replacement slot while preserving its sentinel and the
pending journal. Replacing the authentic retired entry allows recovery.
The full focused retirement/PackageStore replay passed 28 tests after
the assembly fault fixture was moved to interrupt its exact intended
checkpoint. Its earlier combined run had interrupted the newly added
target checkpoint instead and is superseded for that case.

The real plugin-only publish-to-index DES-02 regression now uses the
record actually emitted by publication. It verifies the independently
hashed release archive, preserves the plugin-only tree shape, and
requires the emitted record's expected tree checksum even when the
archive remains available and unchanged. The six index tests passed in
`target/IMPL-05-CONT/p5-07-noko-pkg/native-des02-publish-index`.
Lake completed all 130 jobs on the current formal tree.


The combined package, registry, and architecture checkpoint executed
522 tests with all 522 passing. Formatting and strict all-target
Clippy passed for the two Phase 5 crates. The architecture crate
continues to report its existing unused workspace-hack dependency
warning, tracked by the milestone's final cleanup gate. This
checkpoint precedes the final publication filesystem boundary tests
and the public reader isolation fixture.

The scoped Riela publication repair now checks admitted projection
preimages and restores the package after a confirmed late record
conflict. Its 28 focused tests passed. Deterministic late-conflict and
projection rollback coverage is in progress. The descendant retirement
finding needs descriptor-relative empty-only directory deletion. The
only existing audited directory removal recursively re-enumerates
descendants, so the narrow Layer 0 addition is pending scope approval.


DES-01 now has four passing public cases. Status and installed
workflow/plugin reads hold the persistent shared flock through their
v1 assertions while a public v2 updater contends. The next read
observes v2 tree and exact lock digest. The read-only control verifies
a 0400 lock, missing lock, and unopenable symlink without creating
or modifying files. Evidence is in
`target/IMPL-05-CONT/p5-07-noko-pkg/reader-isolation`.

Projection rollback now rebinds the exact retained parent and checks
the writer-confirmed file content and inode. Newly created files are
moved to a dedicated sibling and checked again before unlink, while
existing preimages go through exclusive checked replacement.
Deterministic faults during initial projection preparation and
rollback preserve the independent bytes and inode. Existing bytes
and original absence both have positive recovery controls. Nine scoped
publication tests passed in
`target/IMPL-05-CONT/p5-07-noko-pkg/local-projection-rollback`.


Late trusted-record collisions are now tested at both record staging
and exclusive installation. The repair holds the original registry
descriptor, preserves the independently placed record and index, and
restores the exact old package when publication never took effect.
Uncertain writes or restoration retain evidence with typed outcomes.
The frozen publication suite passed 42 tests and strict Clippy.
Evidence, including the controlled regression, is in
`target/IMPL-05-CONT/p5-07-noko-pkg/native-t2-publish-late-record`.

The changed-lock recovery test now injects immediately before and
after replacement of the administrative lockfile. An additional
case interrupts the single journal unlink after verified artifact
retirement and confirms idempotent recovery. Those cases and the
unchanged-lock commit boundaries passed together.

The publication's initial and Git-failure rollback paths now use
the same checked file restoration, including exact directory
bindings and the recorded file mode. All 41 focused tests passed
after the wiring. Riela is reviewing the file-level rollback and
late record follow-ups. The empty-directory scope request remains
pending.


The first combined reader test run passed lock acquisition, contention
and v1 assertions, then hit the 10-second watchdog waiting for the
durable updater. The test now separates the lock handoff from the
updater completion watchdog. The default-parallel combined run passed
all 534 tests with identical fingerprints for 1,224 inputs. The three
contender cases completed in 22 to 24 seconds. Evidence is in
`target/IMPL-05-CONT/p5-07-noko-pkg/reader-isolation-watchdog`.

Riela's file-level rollback review confirmed the retained-root record
work and identified one remaining projection failure at the public
operation boundary. A foreign projection first created after
admission is preserved by the projection writer, but the caller still
treats its presence as a general rollback uncertainty and leaves the
package, trust record, and index published. The scoped repair now in
progress will propagate the actual owned-write rollback outcome and
add a deterministic public reproduction. The empty-directory scope
request remains pending.


A separate read-only Riela adversarial run is reviewing the current
transaction and installed-trust paths against the fingerprinted
534-test run. Its scope includes wrong-root and inode rebinding,
receipt permissions, interrupted retirement, both commit points and
public restart behavior. The publication patch remains a separate
in-progress repair.


The late projection conflict now has a real public red/green regression.
Before repair, the foreign file survived and the package inode
remained on the replacement. After repair, the projection writer
reports whether its own changes were restored, and the publication
restores the original package, trust record and index on proven
rollback. The regression checks the independent projection's bytes
and inode and observes no mutating Git or PR operation. The frozen
43-test publication gate, formatting and strict Clippy passed.
Evidence is in
`target/IMPL-05-CONT/p5-07-noko-pkg/native-t2-publish-late-projection`.


The latest exact combined Phase 5 checkpoint passed build, formatting,
strict all-target Clippy for both crates, all 535 nextest tests
including architecture, and all 130 Lake jobs. Before and after
fingerprints match. Evidence is in
`target/IMPL-05-CONT/p5-07-noko-pkg/combined-with-late-projection`.

The independent Riela recovery review completed and opened
P507-REC-01 through P507-REC-03. Exact legacy removal authorization,
terminal rollback for an explicitly overwritten package that predates
its lock entry, and authenticated preparation scratch recovery are
being repaired within the Phase 5 scope. The first two have disjoint
native implementation scopes. A separate Riela implementation step
owns the preparation boundary. The verified combined test run
preceded regressions for these findings.


Both public rollback deficiencies now reproduce on the original
source. Interrupted legacy removal rejects its exact unchanged lock
and package backup. Interrupted retirement after restoring an
unlisted package leaves the exact original inode in place and
rejects the public reopening. The separate regression controls retain
the changed legacy inputs and backups on rejection. Repair and
verification are in progress.

The preparation repair initially inherited the read-only adversarial
dispatch and made no edits. It has been relaunched with exact
implementation paths for the preparation writer and its tests.
Other recovery writers and the foundation scope are excluded.


The legacy removal regression reached green on the actual package
store. It restores the original package and receipt, keeps the exact
legacy lock, and rejects drift in the legacy bytes or physical backup.
The final repair additionally requires the exact canonical result of
the removal plan for that proven legacy preimage.

The unlisted-package terminal regression reached green on the
read-only retirement path. The public overwrite also accepts an
existing private receipt, so the same pending fixture now covers the
exact package-and-receipt pair. The authorized preparation writer is
running on the separate abrupt-stop case.

The final legacy recovery fingerprint passed all four focused recovery
tests, scoped Rust formatting, and strict all-target Clippy. The
earlier broad run encountered an `EPERM` while checking subprocess
group cleanup in the Git file-to-directory publication test. The
same test passed in isolation on the current source. Both observations
are retained in `native-t2-recovery-legacy-removal/nextest.log` and
`git-cleanup-isolated/nextest.log` under the Phase 5 package evidence root.

The final REC-02 package-and-private-receipt regression passed both
focused tests. A public forced overwrite of the unlisted package
reopens twice after terminal rollback, preserving the original
package, receipt, and selected-lock bytes and inodes. Changed
preimages and foreign scratch fail closed. Both final formatting and
strict all-target Clippy passed on the recorded terminal source
fingerprint in `native-p507-rec-02`.

The subsequent package-wide run passed all 274 tests, including the
Git file-to-directory publication case.
`native-t2-recovery-legacy-removal/nextest-final.log` records the
result. Riela's separate preparation baseline also passed all 274
before the abrupt-stop repair.

Riela's bounded preparation implementation attempt finished without a
patch. It confirmed that target scratch is exposed before its inode
can be recorded and that public writable reads recover only after
discovering the authoritative journal. A new focused Riela dispatch
is producing the subprocess regression at the initial journal rename
before implementing the recovery protocol.

A direct subprocess regression reproduced REC-03 through the public
writer. The child exited from the fault hook immediately before the
first journal rename, without unwinding. The parent confirmed that
the complete Preparing record, all three target stages, both lock
files, and the two assembly roots were present. Public recovery swept
the journal temporary and leaked the other seven paths. The live
package, skill, lock, and foreign lookalike kept their bytes and
inodes. Evidence is in `native-preparation-abrupt-stop/nextest-red.log`
and `red.sha256`.

The existing recovery authorization now verifies a decoded record
against the pinned roots, lock evidence, and package recipes
independently of the journal file read. The authoritative journal
caller still verifies the original file before returning that
authorization. The focused existing recovery suite passed all five
cases. Nextest's one process-leak marker did not recur in the isolated
legacy-removal rerun. Formatting and strict all-target Clippy passed.

P507-REC-03 is now resolved. `txn_journal_io` inspects, re-verifies, and
atomically promotes (`rename_exclusive`) a single canonical
`Phase::Preparing` candidate from `.pkg-txn-prepared-<uuid>` (or
`.pkg-txn-stage-<uuid>/journal`) when `.pkg-txn.json` is absent, only
after full independent authorization (`package_store::recovery`) and
read-only preflight (`flat::promote_preparing_candidate`: pinned roots,
assembly readiness, all-`None` rollback classification, lock artifacts,
and retirement preflight). Once promoted, the standard `flat::recover`
retirement pipeline reclaims all seven staging, assembly, and lock
paths, sweeps journal temps, and unlinks `.pkg-txn.json`. `pending` in
`package_store` also detects journal temp artifacts so read-only reads
fail closed with `PendingPackageTransaction` and writable reads reclaim
the interrupted preparation. All three preparation tests (public writer,
read-only/writable read, and tampered candidate fail-closed) passed.
`cargo fmt -p noko-pkg -- --check`, `cargo clippy -p noko-pkg
--all-targets -- -D warnings`, and `cargo nextest run -p noko-pkg`
passed all 278/278 tests.

On resumption, the combined architecture gate found that the
abrupt-stop fixture used ambient `std::env::var_os` to find its
temporary parent. The subprocess now receives the isolated working
directory explicitly and uses a fixture marker. All four focused
preparation cases passed after that change. The preceding mise-backed
run passed scoped formatting and strict Clippy, and Lake built all
130 jobs. The restarted full gate records final source fingerprints in
`resumed-fixture-gate` under the package evidence root.

The post-fixture combined gate completed 541/541 tests across
`noko-pkg`, `noko-registry`, and `noko-archtest` with zero skips.
Scoped formatting and strict all-target Clippy passed. Verification
used mise Rust 1.100.0 with matching before/after source hashes.
The separate publication empty-directory operation remains open.

Riela accepted the first authoritative rename boundary and reopened
REC-03 for earlier staging, reader admission, and exact writer ownership.
A real child exit after the journal scratch directory was synced and
before its first journal bytes confirmed the earlier bug. The writer
removed the empty journal directory and preserved preimages and an
unrelated neighbor, but left both assembly roots, the three target
stages, and both lock artifacts. The red evidence is
`native-preparation-abrupt-stop/early-stage-red.log`.

Reader admission is again based on the authoritative journal. Existing
post-publication recovery and reader isolation passed five targeted
tests. The updated pre-publication reader fixture is in progress.
Riela added a checked preflight for unexpected backup and discard
entries. It did not implement durable scratch ownership. Writer-side
identity recording is being repaired independently, and both it and
early interrupted scratch remain open.

The reader repair now passes both explicit pre-publication controls.
Read-only and writable reads return the old state without changing
scratch bytes or inodes for either a complete candidate or an empty
journal stage. The same mixed fixture confirmed the independent
ownership bug: a replacement skill-stage inode with matching bytes
was deleted by writer recovery. The positive reader results and
ownership red are in `native-preparation-abrupt-stop/reader-owner-focused.log`.
A follow-up gate passed eight selected package tests and all 28
architecture tests on matching source fingerprints. Two passing
tests had Nextest process-leak markers under parallel execution.

Remaining early-preparation work includes cross-volume transfer
temporaries, receipt input, flat stages, and portable lock artifacts.
The recovery evidence must precede payload construction in each
pinned physical parent. A complete stage must retain its original
inode across its construction and final names. Earlier recovery must
verify those bindings against configured roots and the retained store
flock before mutating any path, including on a second reopen. Existing
authoritative-journal recovery must run before retiring any assembly
recipe it still needs.

Complete Preparing candidates now include optional writer-established
target-stage and portable-lock identities in the same journal record.
Recovery checks these before promotion and retirement. The field is
cleared as ApplyingTrees begins, preserving the two commit points and
older published journals. The original byte-identical replacement
regression passed alongside the post-publication, reader, codec, and
both commit-point tests. The focused 10/10 run, strict Clippy, scoped
formatting, and matching source fingerprints are in
`native-preparation-abrupt-stop/owner-*`. EARLY remains open.

The two tests Nextest flagged during earlier parallel execution
passed serially without leak markers. All 28 architecture tests also
passed with the OWNER code present. The exact rerun is recorded in
`preparation-owner-reader-check`.

The assembly portion of early recovery now persists writer-observed
construction-root identities under the exclusive store guard before
repathing or populating them. A public install subprocess interrupted
during assembly left two checkpoints and no journal. Two public
writer reopens reclaimed the assembly directories while preserving
the original state and an unrelated lookalike. The same-content
replacement control was rejected. Initial focused tests passed.
Riela is implementing the separate transfer component.

With assembly and complete-candidate ownership present, the combined
package, registry, and architecture gate passed 547 tests under
pinned Rust 1.100.0. The run deliberately excluded the single known
red before-journal-bytes writer case. Before and after fingerprints
matched. Evidence is in `assembly-owner-combined-pinned`.

The remaining implementation uses one guarded pre-journal checkpoint
for flat targets and both administrative lock artifacts. The
administrative writer keeps prospective and backup bytes in a private
same-volume construction directory while it captures the actual inode
before publishing the derived lock sibling. The authority still
hands off to the single Preparing journal. Direct removals need the
same lock checkpoint even when no package assembly exists.

The unified pre-journal checkpoint now recovers package, skill,
receipt, and portable lock scratch before journal bytes exist.
Receipt bytes stage directly without a separate input directory.
Public fixtures verify that prepare checkpoints retain their bytes
and inodes for readers and disappear after writer recovery. The
full scoped gate passed 549/549 tests, scoped formatting and strict
Clippy. Its source fingerprint matches the 130-job Lean build and
the file-size audit. Evidence is in `unified-early-full-gate` and
`unified-early-formal-check`.

Earlier focused evidence covers genuine child exits after staging
and just before Preparing publication. The remaining allocation gap
is an empty private object before its first durable inode binding.
The low-level staging helper still relinquishes its assembly record
on return to its caller. Riela is assessing both boundaries against
the current source.

The package manager now applies one 16 MiB lockfile limit when
planning, reading, and entering flat staging. The public boundary
regression now accepts the exact limit and rejects one extra byte
before creating stage artifacts. The existing lock bytes and inode
stay intact and a later unrelated removal succeeds. Six focused
tests, strict Clippy, and formatting passed on matching file
fingerprints. Evidence is in `flat-lock-size-limit`.

Both private-receipt preflight cases now reproduce on the prior
source. A rejected remove or update of one package prevents a
subsequent unrelated remove. The targeted proof is in
`receipt-preflight/red.log`; implementation is in progress.

Receipt eligibility is now verified on the pinned live receipt before
direct removal or staged update creates a checkpoint. Final receipt
verification remains in the transaction path. Both public regressions
pass: the original package, receipt, and lock bytes, modes, and inodes
survive rejection, and removing an unrelated package succeeds with no
orphaned scratch. Existing preparation and receipt coverage passed
23/23, with strict Clippy and scoped formatting clean. Exact evidence
is in `receipt-preflight`.

Riela's implementation adds a bounded build witness before writing
the prospective checkpoint body. It binds the store and retained
flock, transaction, and private directory inode. Recovery reclaims
interrupted construction before opening the published checkpoint,
and preserves an unrelated directory with a different inode. Eleven
focused preparation tests passed, including child exits during direct
removal and mixed installation, both reader modes, and two writer
reopens. Exact evidence is in
`checkpoint-build-repair/p5-07-noko-pkg/nextest-final-3.log`.
The combined gate and the independent follow-up review are running.

The combined scoped gate passed 557 tests with zero skips and strict
Clippy passed. Its before and after fingerprints matched. The initial
format check found line wrapping in the new checkpoint fixture hook.
Rustfmt corrected this without changing tokens, and the subsequent
scoped format check passed. Evidence is in
`checkpoint-build-full-gate`. Independent architecture and Lake
results on the same surrounding source passed 28 tests and 130 jobs.
The checkpoint follow-up review is pending.

The follow-up Riela review accepted lock size and receipt preflight.
A separate witness-retirement boundary remains: an exit after removing
the witness body can leave an empty canonical witness directory, so
a later writer stops before recovering the published checkpoint.
The next bounded repair makes the authoritative witness a private
regular file with one final atomic unlink. The publication
empty-directory issue remains separate.

Riela replaced new authoritative build witness directories with
private regular files retired by one checked atomic unlink. Valid
legacy directory witnesses still work. An empty legacy directory is
preserved while recovery continues to the published checkpoint.
Twelve focused preparation tests and package formatting passed.
Evidence is in `witness-retirement-repair/p5-07-noko-pkg`. The
combined Cargo gate and independent architecture/Lake checks are
running on the resulting source.

Independent witness verification passed 28 architecture tests and
all 130 Lake jobs on 265 matching source fingerprints. The public
subprocess regression covers 16 restart scenarios and preserves live
and unrelated bytes and inodes. The combined format check passed.
Strict Clippy flagged one collapsible conditional in the new legacy
witness path. The lint correction will follow the current fingerprinted
Nextest run.

The fingerprinted package and registry suite passed 558 tests with no
skips in `witness-retirement-full-gate`. After folding the nested
conditional, scoped formatting, strict all-target Clippy for both
crates, and all 12 focused preparation tests passed. The post-fix
fingerprints matched in `witness-retirement-lint-final`.

Publication rollback still needs an empty-only removal operation.
`Root::remove_sealed_tree` walks the directory again after publication
has verified its contents, and `Root::unlink_at` uses non-directory unlink.
Replacing the empty path with `Root::rename_at` would leave a different
directory at that path. The Phase 5 scope currently permits changes to
`noko-pkg` and `noko-registry`, so the audited filesystem operation
remains a merge dependency.

The current scoped rerun passed 530 package and registry tests with no
skips, matching source fingerprints, and exit 0. The package acceptance
matrix maps 67 named passing regressions to public paths and modeled
contracts. Evidence is in acceptance-traceability/public-paths.md and
acceptance-traceability/current-scoped. Scoped formatting, strict
all-target Clippy, and the 28-test architecture gate also exited 0
in the same evidence directory. The earlier 558 count includes the
architecture tests.

The read-only Astra Riela intake independently confirmed that
publication rollback still needs an audited empty-only directory
removal. A newly inserted child must be preserved, with an incomplete
cleanup result instead of a recursive walk. The accepted report is in
publication-scope-intake/session.json. The one-step workflow returned
the configured step limit after intake completed. The intake changed
no source. Publication, serial integration and merge remain open.

The public late-child rollback now uses an empty-only removal within
`noko-pkg`. Publication records the actual directory created by its
writer and the parent identity. Both rollback paths reopen the parent
through the existing identity-checked descriptor helper. A child
arriving after the initial emptiness check stays in place and the
rollback reports incomplete cleanup. No change to `noko-fsafe` is needed
for this regression.

The kernel checks emptiness atomically. It has no portable operation to
compare a leaf inode and remove it in a single call. The implementation
rejects observed parent and leaf replacements and holds the publication
locks. An uncooperative empty-leaf substitution after the final check
remains possible. The read-only Astra intake and working-tree path
preflight are in `package-local-empty-removal-intake` and
`package-local-empty-removal-final`. The independent focused gate passed
24 tests with matching source fingerprints.

The final scoped gates passed 299 package tests and 235 registry tests,
with no skips. Scoped formatting and strict all-target Clippy passed,
as did all 28 architecture tests and the 130-job Lean build. Current
fingerprints matched across both crate trees. Compared with the prior
accepted crate snapshots, only the four publication files changed.
The latest path preflight found zero overlap with the main worktree's
committed changes or its 37 local paths.

The serial integration on the merged source passed 1,564 default-member
tests with three skipped, 28 architecture tests, strict Clippy,
formatting, and the 132-job Lean build. The dependency refresh found no
changes to generate. All 1,111 staged Rust files were below 1,000 lines.
Preserved evidence is under `target/phase5-completion`.

The read-only merge preflight compared the 195 current Phase 5 paths
with the 3 committed changes on main since the merge base and the
37 local main paths. Both intersections were empty. The exact heads
and path counts are in merge-preflight-readonly/overlap.txt. This
records path compatibility for the present snapshot. The publication
cleanup requirement still blocks the merge.

A deterministic regression in a scratch copy now reproduces the public
publisher failure. The fixture inserts an independent child after
rollback observes an empty provisional directory. The public call
reports the expected before-add failure and restores the original
package, but preservation fails with NotFound because recursive
cleanup consumes the newly inserted child. The copied test exited
101. Its patch only adds a test synchronization point and a synthetic
fixture. Original publisher and filesystem source fingerprints match
before and after. Evidence is in empty-publication-rollback-fixture.

The same scratch publisher binary passed all three existing late
record and projection cases. This control separates the late-child
preservation failure from the fixture setup and from the already
verified record and projection rollback behaviour. Evidence is in
empty-publication-rollback-fixture/publisher-existing-tests.log.
