# IMPL-03B-CONT Wave 1: Apple Foundation (`core`, `config`, `filestore`, `osa`, `writeretry`, `native`)

**Plan ID**: `p3b-13a-apple-foundation`
**Status**: In Progress
**Parent Plan**: `impl-plans/active/p3b-13-apple-macos.md`
**Depends On**: `[]`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§§1.1–1.4, §6.1–§6.2, §7.2(5)); `formal/NokoSpec/Plugins/SocialWebApple/ApplePlatformGate.lean`

---

## 1. Intent, Context, and Non-Goals

Complete the 6 Apple foundation crates (`crates/plugins/apple/{core,config,filestore,osa,writeretry,native}`) building directly on the partial implementation already committed at HEAD `d0ae18503f07c5cd5e2c5ea47e1c149cff8ac89d` (`core`: 122 lines, `native`: 47 lines, `osa`: 109 lines, `writeretry`: 66 lines), pinning every shared type, error code, config model, file-store/snapshot helper, OSA runner/classifier, write-retry executor, and `NativeCapabilities` trait consumed in parallel by Wave 2 (`p3b-13b`, `p3b-13c`, `p3b-13d`, `p3b-13e`) and Wave 3 (`p3b-13f`).

**Non-Goals**:
- Do NOT create `crates/plugins/apple/noko-plugin.toml` or any non-Cargo direct subdirectory under `crates/plugins/apple/`.
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or pull `objc2`.
- Do NOT call `std::env::var*` in any library crate (pass `&EnvMap` explicitly).
- Do NOT invoke live macOS frameworks, live Mail/Notes/Calendar DBs, or TCC prompts in automated tests (fail-closed fakes by default; live tests gated behind `NOKO_TEST_LIVE_APPLE=1`).
- Keep every Rust source file strictly under 1,000 lines and inherit workspace `unsafe_code = "forbid"`.

### Write Ownership

- **writePaths**: `crates/plugins/apple/core/src`, `crates/plugins/apple/core/tests`, `crates/plugins/apple/config/src`, `crates/plugins/apple/config/tests`, `crates/plugins/apple/filestore/src`, `crates/plugins/apple/filestore/tests`, `crates/plugins/apple/osa/src`, `crates/plugins/apple/osa/tests`, `crates/plugins/apple/writeretry/src`, `crates/plugins/apple/writeretry/tests`, `crates/plugins/apple/native/src`, `crates/plugins/apple/native/tests`, `impl-plans/active/p3b-13a-apple-foundation.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & Pinned Public Contracts

Preserve and extend the existing code in `crates/plugins/apple/{core,native,osa,writeretry}/src/lib.rs`; imitate `crates/foundation/noko-fsafe/src/root.rs` and `crates/foundation/noko-procrun/src/lib.rs`.

1. **`crates/plugins/apple/core/src/` (`noko-plugin-apple-core`)**:
   - Preserve existing `TargetOs`, `AppleRole`, `AppleCapabilityKind`, `GateResult`, `evaluate_platform_gate`, `is_apple_workflow_id`, `validate_workflow_plugin_manifest`, `resolve_workflow_plugin_id`, `AppleOpKind`, `authorize_apple_op`.
   - Pin shared write-proof struct `pub struct AppleWriteFailure { pub definitely_not_dispatched: bool, pub transient: bool }` in `noko-plugin-apple-core` (so sibling crates `noko-plugin-apple-osa` and `noko-plugin-apple-writeretry` share one canonical nominal type without editing locked `Cargo.toml`, per `PREV-02`).
   - Add all **27** `ErrorCode` variants with `as_str() -> &'static str` and exact exit codes (`0..=6`): `InvalidArgument`, `InvalidConfig`, `ConfigNotFound`, `PermissionDenied`, `FullDiskAccessRequired`, `MailStoreNotFound`, `AppUnavailable`, `AppleEventTimeout`, `Timeout`, `NotFound`, `Conflict`, `AmbiguousTarget`, `DomainDisabled`, `WriteDisabledInReader`, `PlatformUnavailable`, `ExcludedByD16`, `UnsupportedOperation`, `GraphqlSyntaxError`, `GraphqlValidationError`, `InvalidDownloadKey`, `FileTooLarge`, `StorageError`, `HelperUnavailable`, `AudioDeviceUnavailable`, `WriteOutcomeUnknown`, `NativeFailure`, `InternalError`.
   - Extend `AppleError` (retaining `PlatformUnavailable`, `NativeFailure`, `ExcludedByD16` plus structured `Coded { code: ErrorCode, message: String, details: BTreeMap<String, String> }`, helpers `coded(...)`, `exit_code()`, `code()`, `with_detail(...)`).
   - Add JSON `Encoder { pretty: bool }` (`encode_ok`, `encode_error`) scrubbing secrets before formatting and emitting zero `"gateway"` wording in user-facing messages.
2. **`crates/plugins/apple/config/src/` (`noko-plugin-apple-config`)**:
   - `AppleConfig`: strict TOML subset loader rejecting unknown keys/tables; sections `write_retry` (`max_retries`, `initial_delay_secs`, `deadline_secs`), `storage` (`cache_dir`, `max_cache_bytes`, `download_ttl_secs`, `download_secret`), `limits` (`max_items`, `max_body_bytes`, `max_attachment_bytes`), `domains` (7 booleans: `permissions`, `calendar`, `notes`, `mail`, `notifications`, `clock`, `phone_calls`), `mail`, `notifications` (`helper_app_path`), `phone_calls`.
   - `env.rs`: internal lookup table resolving config/cache paths from `&EnvMap` (`NOKO_APPLE_*` with `APPLE_GATEWAY_*` legacy fallbacks and conflict fail-closed; `~/.config/apple-gateway/config.toml` internal compat path never printed in D12 user prose).
   - `host_owned_equal` config ownership/mode check via `noko_fsafe::check_owner_policy`.
3. **`crates/plugins/apple/filestore/src/` (`noko-plugin-apple-filestore`)**:
   - `DownloadKey { domain, item_id, filename, expires_at }`, `pub trait KeyCodec: Send + Sync` (`sign`, `verify`), `HmacKeyCodec` using `ring::hmac::HMAC_SHA256` + `subtle::ConstantTimeEq`.
   - `CacheStore` confined via `noko_fsafe::Root` (write/read/prune artifacts, rejecting symlinks/`..`).
   - `snapshot_sqlite_db(source: &Path, cache_root: &Path, label: &str) -> Result<PathBuf, AppleError>` copying live SQLite DB + `-wal`/`-shm` into a private snapshot (never opening live Apple DBs directly).
4. **`crates/plugins/apple/osa/src/` (`noko-plugin-apple-osa`)**:
   - Preserve `OsaError`, `OsaRunner`, `SystemOsaRunner`, `WRITE_MARKER`, `frame_write_script`.
   - Add `OsaOutput { stdout: String, stderr: String, saw_write_marker: bool }`, `run_with_evidence(&self, script: &str)` detecting `appleGatewayWillWrite` in stderr/output, and `classify_osa_error(err: &OsaError, saw_write_marker: bool) -> (noko_plugin_apple_core::AppleWriteFailure, ErrorCode)` (explicitly using `noko_plugin_apple_core::AppleWriteFailure` because locked `crates/plugins/apple/osa/Cargo.toml` depends only on `core` and `config`, not `writeretry`): ONLY pre-marker JXA `-1712`, `-600`, `-609` and process launch `EAGAIN`/`ENOMEM` set `definitely_not_dispatched: true, transient: true`; timeouts and post-marker errors always set `definitely_not_dispatched: false`.
5. **`crates/plugins/apple/writeretry/src/` (`noko-plugin-apple-writeretry`)**:
   - Re-export `pub use noko_plugin_apple_core::AppleWriteFailure;` and preserve `AppleWriteState`, `AppleWriteDecision`, `decide_apple_write_retry`, `apple_retry_delay` so existing `noko_plugin_apple_writeretry::AppleWriteFailure` paths and tests remain 100% compatible with zero `Cargo.toml` edits.
   - Add `WriteOutcomeMeta { write_outcome: &'static str, retry_safe: &'static str, write_attempts: u32 }`, `execute_write_with_retry` (async executor annotating `writeOutcome: "unknown"`, `retrySafe: "false"`, `writeAttempts` whenever `!definitely_not_dispatched`), and `should_retry_readback(code: ErrorCode) -> bool` (true ONLY for `Timeout`, `AppUnavailable`, `AppleEventTimeout`).
6. **`crates/plugins/apple/native/src/` (`noko-plugin-apple-native`)**:
   - Domain-agnostic DTOs (`PermissionDomain`, `PermissionState`, `PermissionEntry`, `CalendarEventDto`, `ReminderDto`, `CalendarFilter`, `ContactDto`, `AudioDeviceDto`, `AxNodeDto`, `PhoneActionKind`, `PhoneActionResult`).
   - Object-safe `pub trait NativeCapabilities: Send + Sync`: `permissions_status`, `request_permission`, `calendar_sources`, `calendar_list`, `calendar_events`, `calendar_reminders`, `calendar_save`, `calendar_remove`, `contacts_search`, `phone_action`, `ax_snapshot`, `audio_devices`, `darwin_user_dir`.
   - `PlatformCapabilities` (`<dyn NativeCapabilities>::default_platform()`): on `#[cfg(not(target_os = "macos"))]` EVERY native method returns `Err(AppleError::PlatformUnavailable)`; on `#[cfg(target_os = "macos")]` invokes safe `noko-procrun` adapters (`/usr/bin/getconf DARWIN_USER_DIR`, `/usr/bin/osascript`) and fails closed without touching live TCC/EventKit unless explicitly wired in production.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Keep `#[cfg(not(target_os = "macos"))]` `PlatformUnavailable` assertions intact so Linux builds and tests pass cleanly. Never retry writes when `saw_write_marker == true` or on `osascript` timeout. Never print `APPLE_GATEWAY_*` in D12 user-facing error text.
- **Required Tests** (`proptest` + unit, mapping 1:1 to `ApplePlatformGate.lean`):
  - All 27 `ErrorCode`s map to non-empty strings and exit codes in `0..=6`; JSON `Encoder` emits clean envelopes with zero `"gateway"` text.
  - `validate_workflow_plugin_manifest("apple")` and `resolve_workflow_plugin_id("noko/apple-*" | "riela/apple-gateway-*")` -> `ExcludedByD16`.
  - `evaluate_platform_gate(Linux, native_cap)` -> `PlatformUnavailable`; `evaluate_platform_gate(Linux, PureSchemaValidation)` -> `Allowed`.
  - Strict TOML config rejects unknown keys/tables and env-var conflicts between `NOKO_APPLE_*` and legacy `APPLE_GATEWAY_*`.
  - `HmacKeyCodec` roundtrip passes; tampered signature or expired token fails with `InvalidDownloadKey`; `CacheStore` rejects `..`/symlink escape.
  - `classify_osa_error` + `execute_write_with_retry`: pre-marker `-1712`/`-600`/`-609` and `EAGAIN`/`ENOMEM` retry within budget; post-marker error or timeout stops immediately on attempt 1 with `StopUnknown` + `writeOutcome: "unknown"`, `retrySafe: "false"`, `writeAttempts: 1`.
  - `#[cfg(not(target_os = "macos"))]` test directly calls `<dyn NativeCapabilities>::default_platform().permissions_status()` -> `Err(AppleError::PlatformUnavailable)`.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-native -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-native --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-native --locked` -> exit 0.

- [ ] All 6 Apple foundation crates implemented (`< 1000` lines/file, `unsafe_code = "forbid"`, zero ambient `std::env`, zero `noko-plugin.toml`).
- [ ] All Lean-invariant, retry-classification, config, filestore, and non-macOS stub tests pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B-CONT` Wave 1 (building on partial HEAD `d0ae185` baseline).

### Session: 2026-11-29 — Foundation implementation
- **Status**: In Progress; scoped gates and author self-check are pending.
- Added the shared write-failure type, error and JSON interfaces, strict configuration parsing and secure file loading, HMAC download keys and confined cache/snapshot operations, OSA evidence/classification, retry executor, and fail-closed native capability interfaces.
- Added focused unit tests for policy, secret redaction, key tampering and expiry, cache confinement, snapshotting, OSA classification, and retry outcomes.
- Exit-code mappings and config defaults were chosen pragmatically where this plan does not state exact values; they require verification against the accepted contract. Native capabilities other than the macOS `getconf` adapter fail closed pending production wiring.
- Completion criteria remain unchecked until required scoped commands and implementation review establish their outcomes. Formal review and workflow finalization belong to subsequent steps.
- A scoped nextest run passed 11 tests after fixing macOS system temp path handling (`final-nextest-3.log`); a subsequent cache-path resolution fix and regression test changed the source, so final-source gates must be rerun. The initial test failure and complete logs remain in the plan-local evidence directory.
- Final scoped macOS gates reported formatting exit 0, clippy exit 0, and nextest 13/13 passing with zero failures. Direct non-macOS `PlatformUnavailable` execution remains unverified because no Linux runner was available.
- The locked dependency graph prevents a single test in the assigned crates from invoking both the OSA classifier and retry executor; current tests exercise each side of their shared `AppleWriteFailure` seam separately. Exact error-code mappings remain a contract verification question, since the accepted plan lists variants but no per-variant table.

### Session: 2026-11-29 — Continuation
- Changed the native permission status seam to return permission entries and added fail-closed reminder save/remove methods; added regression coverage for the permission trait object and non-macOS reminder stubs.
- Cleaned user-facing structured error detail values and added a regression for the D12 wording rule.
- Current scoped macOS verification: formatting and clippy exited 0; nextest passed 14 of 14 tests. Non-macOS stub execution remains unverified: the running Colima aarch64 environment has no Rust toolchain, and no x86_64 Linux runner has been established.

### Session: 2026-12-03 — Native domain adapters
- Implemented macOS calendar, contacts, accessibility, phone action, and audio-device adapters with injectable runners and fake-only tests, addressing the native adapter gap recorded in p3b-13f. Platform framework integration remains unverified against live permissions.
- The existing calendar DTO and removal interface do not expose a recurrence span; event writes currently use the single-event span. Caller-selected recurrence span remains open pending a coordinated contract change.
- Non-macOS execution remains a verification gap until tested on Linux. See `target/IMPL-07/evidence/P11-PLUG-APPLE-NATIVE-DOMAINS/summary.md` for the scoped verification results.

### Session: 2026-12-03 — Native domain review repair
- Strengthened oversized-output tests with valid JSON, added an accepted size-boundary case and calendar input encoding coverage. Scoped verification passed; details and remaining Linux and recurrence-span gaps are recorded in the native domain evidence summary.
