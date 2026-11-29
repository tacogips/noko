# IMPL-03B Wave 4: Standalone macOS Apple CLI (`crates/plugins/apple/*`, `bins/noko-apple`, `bins/noko-apple-reader`) — D16

**Plan ID**: `p3b-13-apple-macos`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-apple-macos.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4, §6.1–§6.2, §7.2(5), §8 W4-D21-12, §9.2); `design-docs/specs/decisions.md` (`D16`); `formal/NokoSpec/Plugins/SocialWebApple/ApplePlatformGate.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the D16 standalone-only Apple CLI across all 21 subcrates (`crates/plugins/apple/{core,config,filestore,osa,writeretry,gql,schema,native,calendar,notes,mail,notifications,clock,phone,permissions,read,write,cli,cli-reader,cli-full,notifier-helper}`) and both compile-time tier-isolated standalone binaries (`bins/noko-apple`, `bins/noko-apple-reader`), delivering all 7 Apple domains (Permissions, Calendar/Reminders, Notes, Mail, Notifications, Clock Alarms, Phone Calls), hand-written synchronous GraphQL engine, exact `AppleWriteRetry` transport-proof state machine, `NokoAppleInfo.plist.tmpl` with `NSMicrophoneUsageDescription` (W4-D21-12), `#[cfg(target_os = "macos")]` `noko-procrun` adapters, and clean `#[cfg(not(target_os = "macos"))]` `AppleError::PlatformUnavailable` stubs under `unsafe_code = "forbid"`.

**Non-Goals**:
- Do NOT create `crates/plugins/apple/noko-plugin.toml` (strictly forbidden by D16 and `noko-release-units`).
- Do NOT create any non-Cargo direct subdirectory under `crates/plugins/apple/` (keep `NokoAppleInfo.plist.tmpl` and helper bundle templates inside `crates/plugins/apple/notifier-helper/src/` or `crates/plugins/apple/notifier-helper/assets/`).
- Do NOT touch live macOS frameworks, user Mail/Notes/Calendar DBs, or trigger TCC prompts during automated tests (fail-closed fake deps by default; live tests gated behind `NOKO_TEST_LIVE_APPLE=1`).
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or pull `objc2`.

### Write Ownership

- **writePaths**: `crates/plugins/apple/core/src`, `crates/plugins/apple/core/tests`, `crates/plugins/apple/config/src`, `crates/plugins/apple/config/tests`, `crates/plugins/apple/filestore/src`, `crates/plugins/apple/filestore/tests`, `crates/plugins/apple/osa/src`, `crates/plugins/apple/osa/tests`, `crates/plugins/apple/writeretry/src`, `crates/plugins/apple/writeretry/tests`, `crates/plugins/apple/gql/src`, `crates/plugins/apple/gql/tests`, `crates/plugins/apple/schema/src`, `crates/plugins/apple/schema/tests`, `crates/plugins/apple/native/src`, `crates/plugins/apple/native/tests`, `crates/plugins/apple/calendar/src`, `crates/plugins/apple/calendar/tests`, `crates/plugins/apple/notes/src`, `crates/plugins/apple/notes/tests`, `crates/plugins/apple/mail/src`, `crates/plugins/apple/mail/tests`, `crates/plugins/apple/notifications/src`, `crates/plugins/apple/notifications/tests`, `crates/plugins/apple/clock/src`, `crates/plugins/apple/clock/tests`, `crates/plugins/apple/phone/src`, `crates/plugins/apple/phone/tests`, `crates/plugins/apple/permissions/src`, `crates/plugins/apple/permissions/tests`, `crates/plugins/apple/read/src`, `crates/plugins/apple/read/tests`, `crates/plugins/apple/write/src`, `crates/plugins/apple/write/tests`, `crates/plugins/apple/cli/src`, `crates/plugins/apple/cli/tests`, `crates/plugins/apple/cli-reader/src`, `crates/plugins/apple/cli-reader/tests`, `crates/plugins/apple/cli-full/src`, `crates/plugins/apple/cli-full/tests`, `crates/plugins/apple/notifier-helper/src`, `crates/plugins/apple/notifier-helper/tests`, `crates/plugins/apple/notifier-helper/assets`, `bins/noko-apple/src`, `bins/noko-apple-reader/src`, `impl-plans/active/p3b-13-apple-macos.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/notion/{core,read,write,cli}/src`, `crates/sdk/noko-tool-kit/src/graphql.rs`, and `crates/foundation/noko-procrun/src/lib.rs`.

1. **`core` + `config` + `filestore` + `osa` + `writeretry`**:
   - `core`: all 27 `ErrorCode` variants + exact exit codes (`0..=6`), `AppleError::PlatformUnavailable`, JSON `Encoder`, `AppleRole::{Full, Reader}`, `TargetOs::{Macos, Linux, Other}`, `AppleCapabilityKind`, pure `evaluate_platform_gate`, `is_apple_workflow_id`, `validate_workflow_plugin_manifest`, `resolve_workflow_plugin_id`, `authorize_apple_op` (matching `ApplePlatformGate.lean` 1:1).
   - `config`: strict TOML subset config (`~/.config/apple-gateway/config.toml`, `APPLE_GATEWAY_*` internal env fallbacks in `env.rs`, `WriteRetry`, `Storage`, `Limits`, 7 `Domains` toggles, `Mail`, `Notifications`, `PhoneCalls`), `host_owned_equal` config guard.
   - `filestore`: HMAC-SHA256 download-key codec (`ring::hmac` + `subtle::ConstantTimeEq`), `noko-fsafe` cache-dir containment (`~/.cache/apple-gateway`), safe SQLite snapshot copying (never opening live Apple DBs directly).
   - `osa`: `/usr/bin/osascript` runner trait + `noko-procrun` implementation (on macOS; `PlatformUnavailable` stub on non-macOS) with JXA write-wrapper framing (`appleGatewayWillWrite()`).
   - `writeretry`: exact `AppleWriteRetry` state machine (`decide_apple_write_retry(failure, state)` -> `Retry` iff `definitely_not_dispatched && transient && retries < max_retries && !deadline_exceeded`, `StopUnknown` whenever `!definitely_not_dispatched`, `StopFailed` otherwise; delay `min(initial * 2^min(attempt, 5), 60)`s). Only JXA pre-write errors (`-1712`, `-600`, `-609`) and launch `EAGAIN`/`ENOMEM` set `definitely_not_dispatched && transient`; `osascript` timeouts, EventKit `save`/`remove`, and all 8 phone actions execute once and annotate `writeOutcome: "unknown"`, `retrySafe: "false"`, `writeAttempts`. Readback retries only `timeout`, `appUnavailable`, and `APPLE_EVENT_TIMEOUT`.
2. **`gql` + `schema`**:
   - Hand-written synchronous GraphQL subset engine (lexer, parser rejecting fragments/spreads/subscriptions/multi-op, variable coercion preserving int vs float vs bool, validator, serial root executor, projection, SDL printer) + `schema` catalog export (`schema print`, `schema search`, `graphql operation <name>`).
3. **`native` + `notifier-helper` + 7 Domains (`permissions`, `calendar`, `notes`, `mail`, `notifications`, `clock`, `phone`)**:
   - `native`: consumer-side `NativeCapabilities` trait; `#[cfg(target_os = "macos")]` invokes `noko-procrun` helpers (`/usr/bin/osascript`, `/usr/bin/getconf`, `NokoAppleNotifier.app`) with zero `unsafe`; `#[cfg(not(target_os = "macos"))]` returns `AppleError::PlatformUnavailable`.
   - `notifier-helper`: JSON protocol v1 helper codec, search order (`config.helper_app_path` -> `<prefix>/libexec/NokoAppleNotifier.app` -> `/Applications` -> `~/Applications`, fallback `AppleGatewayNotifier.app`), and embedded `NokoAppleInfo.plist.tmpl` in `assets/` with all 6 upstream TCC keys PLUS `NSMicrophoneUsageDescription` (`com.tacogips.noko-apple`, D12-clean; W4-D21-12) and release signing caveat notes.
   - `permissions` (8 TCC probes), `calendar` (EventKit models, `EventKitDateTime`, `SelectOccurrence`, `PlanSearchWindows`, paging), `notes` (16 JXA templates + search/snippets/attachments), `mail` (`noko-sqlitex` over snapshotted `Envelope Index`, `MailboxURLParser`, `.emlx` parser, tolerant MIME parser, SHA-256 stable IDs, JXA writes), `notifications` (helper + `osascript` fallback + `usernoted` SQLite snapshot + binary plist reader), `clock` (JXA UI-scripting template with ambiguous-label rejection), `phone` (gated by `domains.phone_calls`, Continuity `tel:`, EN/JA Accessibility matcher, Contacts search, CoreAudio device resolver, session/RMS speech-detection state machine).
4. **`read` + `write` + `cli` + `cli-reader` + `cli-full` + `bins/noko-apple{,-reader}`**:
   - Commands: `version`, `config validate`, `graphql`, `graphql operation`, `permissions status|request`, `file download`, `cache prune`, `schema print`, `schema search`, global flags (`--config`, `--pretty`, `--version`, `--help`/`-h` at any position).
   - `cli-reader` + `bins/noko-apple-reader`: reader registry only; mutations fail with `WRITE_DISABLED_IN_READER`; hidden `__phone-audio-player` / `__phone-audio-listener` are strictly absent (defined ONLY inside `cli-full` / `bins/noko-apple`).

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Keep hidden `__phone-audio-player` and `__phone-audio-listener` dispatch strictly inside `cli-full` so `bins/noko-apple-reader` never links them. Never invoke live `/usr/bin/osascript` or read `~/Library/Mail` in default tests — inject fake `OsaRunner`/`NativeCapabilities` traits. Keep `#[cfg(not(target_os = "macos"))]` stub unit-testable on Linux (`cargo nextest run --workspace --locked` on Linux executes the real non-macOS stub returning `AppleError::PlatformUnavailable`).
- **Required Tests** (mapping 1:1 to `ApplePlatformGate.lean` + `proptest`):
  - `validate_workflow_plugin_manifest("apple")` -> `ExcludedByD16`; `resolve_workflow_plugin_id("noko/apple-notes")` and `"riela/apple-gateway-read"` -> `ExcludedByD16`.
  - `evaluate_platform_gate(Linux, native_cap)` -> `PlatformUnavailable`; `evaluate_platform_gate(Linux, PureSchemaValidation)` -> `Allowed`.
  - `#[cfg(not(target_os = "macos"))]` test directly invoking `NativeCapabilities::default_platform().permissions_status()` -> `Err(AppleError::PlatformUnavailable)` while pure schema validation passes (executes on authorized Linux runner per §9.2).
  - `noko-apple-reader` executing any mutation -> `WRITE_DISABLED_IN_READER`; hidden `__phone-audio-player` rejected in reader, accepted in `cli-full` with injected fake audio session.
  - `AppleWriteRetry` (`proptest` + unit): `!definitely_not_dispatched` -> always `StopUnknown`, never retries; `Retry` implies `definitely_not_dispatched && transient && retries < max_retries && !deadline_exceeded`; delay `<= 60` for all `(initial, attempt)`.
  - `NokoAppleInfo.plist.tmpl` test asserts all 6 upstream usage keys + `NSMicrophoneUsageDescription` + `com.tacogips.noko-apple` + zero `"gateway"`.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-plugin-apple-clock -p noko-plugin-apple-phone -p noko-plugin-apple-permissions -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-plugin-apple-notifier-helper -p noko-apple -p noko-apple-reader -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-plugin-apple-clock -p noko-plugin-apple-phone -p noko-plugin-apple-permissions -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-plugin-apple-notifier-helper -p noko-apple -p noko-apple-reader --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-plugin-apple-clock -p noko-plugin-apple-phone -p noko-plugin-apple-permissions -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-plugin-apple-notifier-helper -p noko-apple -p noko-apple-reader --locked` -> exit 0.
4. Per-plan Linux cross-platform verification (authorized Linux `x86_64-unknown-linux-gnu` runner, scoped strictly to Apple's 23 packages while sibling plans share Wave 4):
   - `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo build -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-plugin-apple-clock -p noko-plugin-apple-phone -p noko-plugin-apple-permissions -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-plugin-apple-notifier-helper -p noko-apple -p noko-apple-reader --locked`
   - `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-plugin-apple-clock -p noko-plugin-apple-phone -p noko-plugin-apple-permissions -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-plugin-apple-notifier-helper -p noko-apple -p noko-apple-reader --locked`
   Proves clean Linux compilation without Apple frameworks and executes the real `#[cfg(not(target_os = "macos"))]` `AppleError::PlatformUnavailable` stub assertion (macOS-only workers MUST record Linux execution as an explicit verification gap if no authorized Linux runner is available).
   Note: The full workspace-wide Linux acceptance gate (`cargo build --workspace --locked && cargo nextest run --workspace --locked` per `design-plugins-social-web-apple.md` §9.2) executes in post-Wave-4 serial integration rather than inside parallel Wave 4.

- [ ] All 21 Apple library crates, `NokoAppleInfo.plist.tmpl`, and both standalone binaries implemented (`< 1000` lines/file, `unsafe_code = "forbid"`, zero `noko-plugin.toml`).
- [ ] All offline/proptest tests and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 — implementation started
- Implemented initial D16 platform and role gates, retry decision and delay properties, preliminary native and OSA adapters, and notifier protocol and plist.
- Remaining: complete 27 error codes and encoding, configuration and file storage, retry classification and integration, GraphQL and schema, all seven domain implementations, notifier application bundle, CLI wiring and all plan-required tests. Native macOS permission probing and OSA retry evidence remain incomplete.
- Linux x86_64 verification remains unexecuted: this worker is macOS arm64, no Linux target is installed, and the local Docker daemon is unavailable. Plan-wide verification is pending.
