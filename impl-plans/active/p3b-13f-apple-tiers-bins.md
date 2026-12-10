# IMPL-03B-CONT Wave 3: Apple Tier Isolation, Standalone Binaries & Linked-CLI Plist Gate

**Plan ID**: `p3b-13f-apple-tiers-bins`
**Status**: In Progress
**Parent Plan**: `impl-plans/active/p3b-13-apple-macos.md`
**Depends On**: `["p3b-13a-apple-foundation", "p3b-13b-apple-gql-schema-cli-core", "p3b-13c-apple-permissions-calendar-phone", "p3b-13d-apple-notes-mail-clock", "p3b-13e-apple-notifications-bundle"]`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.4, §6.1–§6.2, §9.2); `design-docs/specs/decisions.md` (`D16`)

---

## 1. Intent, Context, and Non-Goals

Implement the read/write GraphQL resolver layers (`crates/plugins/apple/{read,write}`), the compile-time tier-isolated CLI crates (`crates/plugins/apple/{cli-reader,cli-full}`), and both standalone binaries (`bins/noko-apple-reader`, `bins/noko-apple`), enforcing `IMPL-03B-CONT-DREV-02` (hidden `__phone-audio-player` and `__phone-audio-listener` dispatch strictly inside `cli-full` / `bins/noko-apple`, completely absent from `cli-reader` / `bins/noko-apple-reader`) and `IMPL-03B-CONT-DREV-03` / `PREV-01` (building `noko-apple` with `target/apple-bundle/NokoAppleInfo.plist` linked into Mach-O `__TEXT,__info_plist` via `cargo rustc` and verifying `com.tacogips.noko-apple`, all 6 upstream TCC keys + non-empty `NSMicrophoneUsageDescription`, and zero `"gateway"` wording directly via `/usr/bin/otool -P` + `/usr/bin/plutil -lint -`).

**Non-Goals**:
- Do NOT create `crates/plugins/apple/noko-plugin.toml`.
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `packaging/homebrew/units.toml`, or `scripts/*.sh` (final Homebrew tarball assembly and Developer ID signing stay in deferred `scripts/*.sh`).
- Do NOT touch live macOS frameworks, user DBs, or microphone/TCC prompts during automated verification.
- Keep every Rust source file strictly under 1,000 lines and inherit workspace `unsafe_code = "forbid"`.

### Write Ownership

- **writePaths**: `crates/plugins/apple/read/src`, `crates/plugins/apple/read/tests`, `crates/plugins/apple/write/src`, `crates/plugins/apple/write/tests`, `crates/plugins/apple/cli-reader/src`, `crates/plugins/apple/cli-reader/tests`, `crates/plugins/apple/cli-full/src`, `crates/plugins/apple/cli-full/tests`, `bins/noko-apple/src`, `bins/noko-apple/tests`, `bins/noko-apple-reader/src`, `bins/noko-apple-reader/tests`, `impl-plans/active/p3b-13f-apple-tiers-bins.md`, `impl-plans/active/p3b-13-apple-macos.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `bins/noko-webhooky/src/main.rs` (thin `EnvMap` snapshot entrypoint) and `crates/plugins/notion/{read,write}/src/lib.rs`.

1. **`crates/plugins/apple/read/src/` (`noko-plugin-apple-read`)**:
   - `ReaderRegistry`: wires all read-only GraphQL query resolvers across all 7 domains (`permissions`, `calendar`, `notes`, `mail`, `notifications`, `clock`, `phone` read models) + `file download` + `cache prune` + `permissions status`.
   - Zero mutation handlers; any mutation request fails with `ErrorCode::WriteDisabledInReader`.
2. **`crates/plugins/apple/write/src/` (`noko-plugin-apple-write`)**:
   - `FullRegistry`: extends `ReaderRegistry` with all mutating GraphQL resolvers (`calendar` save/remove, `notes` create/replace/move/delete, `mail` setRead/setFlagged/move/delete, `notifications` post/dismiss/dismissAll, `clock` create/toggle/update/delete, `phone` 8 call actions, `permissions request`).
3. **`crates/plugins/apple/cli-reader/src/` & `bins/noko-apple-reader/src/main.rs`**:
   - Dispatches `version`, `config validate`, `graphql`, `graphql operation`, `permissions status`, `file download`, `cache prune`, `schema print`, `schema search` under `AppleRole::Reader`.
   - Rejects ALL GraphQL mutations with `WRITE_DISABLED_IN_READER`, rejects `permissions request`, and rejects `__phone-audio-player` / `__phone-audio-listener` as unknown/unsupported commands (never linking `write` or `cli-full`).
   - `bins/noko-apple-reader/src/main.rs`: thin composition root snapshotting `args` and `EnvMap` (`std::env::vars().collect()`) and wiring production reader deps.
4. **`crates/plugins/apple/cli-full/src/` & `bins/noko-apple/src/main.rs`**:
   - Dispatches all `cli-reader` commands + `permissions request` + GraphQL mutations under `AppleRole::Full`.
   - Owns hidden `__phone-audio-player` and `__phone-audio-listener` subcommand dispatch strictly inside `crates/plugins/apple/cli-full/src/audiocmd.rs` (consuming `noko-plugin-apple-phone` session/RMS state machine types and injectable `AudioSessionDeps` fake for tests, managing `<cache_dir>/phone-audio/session.json` and `<cache_dir>/phone-listener/{session.json,audio-input-events.jsonl,chunks/}`).
   - `bins/noko-apple/src/main.rs`: thin composition root snapshotting `args` and `EnvMap`, wiring production full deps, and referencing `noko_plugin_apple_notifier_helper::APPLE_INFO_PLIST` as canonical metadata.
5. **`impl-plans/active/p3b-13-apple-macos.md`**:
   - Update completion checkboxes and Progress Log (recording macOS verification evidence and explicit Linux `x86_64` verification gap if running on macOS arm64 without an authorized Linux runner).

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Keep `audiocmd` strictly inside `cli-full` so `bins/noko-apple-reader` never links it (`noko-archtest` verifies `noko-apple-reader` forbids `noko-plugin-apple-write` and `noko-plugin-apple-cli-full`). Keep D12 zero `"gateway"` in `--help`, `--version`, and user-facing error text. When running the macOS linked-CLI command, ensure `target/apple-bundle/NokoAppleInfo.plist` is freshly staged first via `cargo nextest run -p noko-plugin-apple-notifier-helper -p noko-release-units --locked`.
- **Required Tests (`DREV-02` + `DREV-03` + `ApplePlatformGate.lean`)**:
  - `cli-reader`: executing any GraphQL mutation -> `WRITE_DISABLED_IN_READER`; invoking `__phone-audio-player` or `__phone-audio-listener` -> rejected (absent from reader dispatch); `schema print` omits mutations; `--help`/`--version` exit `0` with zero `"gateway"`.
  - `cli-full`: executing mutations against fake deps succeeds; invoking `__phone-audio-player` and `__phone-audio-listener` with injected fake audio session writes `<cache_dir>/phone-audio/session.json` and `<cache_dir>/phone-listener/{session.json,audio-input-events.jsonl,chunks/}` with strictly increasing event sequences.
  - `noko-archtest` + `noko-release-units`: 0 violations, `noko-apple-reader` excludes `write` and `cli-full`, zero `crates/plugins/apple/noko-plugin.toml`.
  - macOS linked-CLI Mach-O plist check (`IMPL-03B-CONT-DREV-03` / `PREV-01`): `set -o pipefail && /usr/bin/otool -P target/apple-bundle/cargo/debug/noko-apple | tail -n +3 | /usr/bin/plutil -lint -` exits `0` (`<stdin>: OK`), and `/usr/bin/otool -P target/apple-bundle/cargo/debug/noko-apple` output contains `com.tacogips.noko-apple`, all 6 upstream TCC keys + a non-empty `NSMicrophoneUsageDescription`, and zero `"gateway"` wording without contacting launchd or requesting microphone access.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-apple -p noko-apple-reader -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-apple -p noko-apple-reader --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest -p noko-release-units -p noko-plugin-apple-notifier-helper -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-apple -p noko-apple-reader --locked` -> exit 0.
4. On macOS (`IMPL-03B-CONT-DREV-03` / `PREV-01` linked standalone full CLI metadata gate):
   - `CARGO_TERM_QUIET=true cargo rustc --offline --locked -p noko-apple --bin noko-apple --target-dir target/apple-bundle/cargo -- -C "link-arg=-Wl,-sectcreate,__TEXT,__info_plist,$PWD/target/apple-bundle/NokoAppleInfo.plist"` -> exit 0.
   - `set -o pipefail && /usr/bin/otool -P target/apple-bundle/cargo/debug/noko-apple | tail -n +3 | /usr/bin/plutil -lint -` -> exit 0 (`<stdin>: OK`), and verify `/usr/bin/otool -P target/apple-bundle/cargo/debug/noko-apple` output contains `com.tacogips.noko-apple`, all 6 upstream TCC keys + non-empty `NSMicrophoneUsageDescription`, and zero `"gateway"` wording.
5. Aggregate 23-package Apple offline test suite:
   - `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-plugin-apple-clock -p noko-plugin-apple-phone -p noko-plugin-apple-permissions -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-plugin-apple-notifier-helper -p noko-apple -p noko-apple-reader --locked` -> exit 0.
6. Linux `x86_64-unknown-linux-gnu` cross-platform build/nextest of the 23 Apple packages executing `#[cfg(not(target_os = "macos"))]` `AppleError::PlatformUnavailable` assertions if an authorized Linux runner is available; otherwise record explicitly as a verification gap in the Progress Log.

- [ ] `read`, `write`, `cli-reader`, `cli-full`, `bins/noko-apple-reader`, and `bins/noko-apple` implemented (`< 1000` lines/file, `unsafe_code = "forbid"`, zero `noko-plugin.toml`).
- [ ] All tier-isolation, `noko-archtest`, `noko-release-units`, notifier-bundle, and macOS linked-CLI `/usr/bin/otool -P` + `/usr/bin/plutil -lint -` checks pass under `--locked`; Progress Logs updated in both this plan and `impl-plans/active/p3b-13-apple-macos.md`.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B-CONT` Wave 3.

### Session: 2026-12-03 (P11-FIX-BIN-APPLE)
- **Status**: In progress; partial standalone entrypoints and shared CLI dispatch added for help, version, configuration validation, and reader permission denial.
- **Blockers**: GraphQL, schema, read/write registries, permissions, phone, and multiple domain crates are empty scaffolds. Their production backends and the hidden audio commands remain to be implemented; native command dispatch is fail-closed and is not complete. The full plan criteria remain unchecked.
- **Verification**: See `target/IMPL-07/evidence/P11-FIX-BIN-APPLE/` for this slice's command logs and exit statuses. Non-macOS execution requires a Linux runner.

### Session: 2026-12-03 (P11 review repair)
- Wired cache pruning and signed file downloads through the existing filestore, and routed permissions through an injected native capability adapter. Help now identifies each tier and lists available commands; tests cover fixtures, config errors, tier gating, and native dispatch without prompting.
- The existing macOS native adapter still returns `NATIVE_FAILURE` for permission status and does not implement permission requests; completing the upstream native implementation remains outstanding. GraphQL, schema, registries, and audio helpers remain dependent on other unfinished slices.
- The `noko-verify` guest is aarch64 and lacks Cargo, mise, and the checkout; Linux tests were not executed (`target/IMPL-07/evidence/P11-FIX-BIN-APPLE/linux-guest.log`, exit 1). The Linux x86_64 verification remains open.
- The linked-CLI metadata gate passed with a manually copied canonical plist template (`plist-link.log`, `plist-inspect.log`); automated staging and the binary reference to the canonical constant remain open.
- Scoped verification evidence is under `target/IMPL-07/evidence/P11-FIX-BIN-APPLE/`; see individual logs for exact commands and exit statuses. This plan remains In Progress.

### Session: 2026-12-03 (P11 second review repair)
- Added the full binary's reference to the notifier-helper canonical plist, plus a signed download fixture and a precise native failure assertion. Hakari generation and verification passed.
- Re-ran the notifier-helper and release-unit tests (`plist-stage.log`, exit 0), but they do not stage the plist: its timestamp remained unchanged. The target-directory link and plist inspection passed using the previously manually staged template (`plist-link-target-dir.log`, `plist-inspect-target-dir.log`); automated staging remains an upstream gap.
- Re-ran scoped checks, architecture tests, release builds and smoke tests after the final source edit; see `target/IMPL-07/evidence/P11-FIX-BIN-APPLE/` for commands and exit statuses. Linux execution and the other incomplete Apple slices remain open.

### Session: 2026-12-03 (P11-PLUG-APPLE-CLI-BINS)
- Implemented tier-aware GraphQL and schema dispatch, production binary composition, and mailbox-safe identifiers and scoped cursors. Reader mutation and hidden-command gates and full fake mutation coverage were exercised.
- Evidence: `target/IMPL-07/evidence/P11-PLUG-APPLE-CLI-BINS/summary.md`. Formatting, strict clippy, 116 Apple-only tests, architecture, release build, smoke, plist link and inspection passed. The combined suite and plist staging command remain blocked by the `noko-release-units::release::incremental_catalog_and_tier_bindings` workspace catalog assertion; the helper staging test passed and the plist freshness check passed separately.
- Linux x86_64 verification remains unexecuted; the available Lima guest is aarch64 and lacks the required toolchain and checkout. Completion criteria remain open.

### Session: 2026-12-03 (P11 CLI review repair)
- Added positional global flag and terminator coverage, GraphQL input cases, reader composition mutation gates, and a full-tier fake data mutation.
- The Apple-only suite passed 120 tests; formatting, strict clippy, architecture, release, smoke, plist linking and inspection, hygiene and freshness passed. The combined suite and plist-stage still fail the release-unit workspace catalog assertion; helper staging and plist freshness passed separately. See `target/IMPL-07/evidence/P11-PLUG-APPLE-CLI-BINS/summary.md`.
- Linux x86_64 verification remains unexecuted; the available guest is aarch64 and lacks the toolchain and checkout. Completion criteria remain open.
