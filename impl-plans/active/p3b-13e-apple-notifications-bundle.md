# IMPL-03B-CONT Wave 2: Apple Notifier Helper Bundle & Notifications Domain

**Plan ID**: `p3b-13e-apple-notifications-bundle`
**Status**: Ready
**Parent Plan**: `impl-plans/active/p3b-13-apple-macos.md`
**Depends On**: `["p3b-13a-apple-foundation"]`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.4 `IMPL-03B-DR-02`, §6.2, §8 `W4-D21-12`, §9.2)

---

## 1. Intent, Context, and Non-Goals

Implement the `NokoAppleNotifier.app` macOS bundle producer/assets (`crates/plugins/apple/notifier-helper`) and the Notifications domain (`crates/plugins/apple/notifications`), fulfilling `IMPL-03B-CONT-DREV-03`: staging a runnable `target/apple-bundle/NokoAppleNotifier.app` and rendered `target/apple-bundle/NokoAppleInfo.plist` on macOS, linting both plists with `/usr/bin/plutil -lint`, verifying a non-TCC protocol v1 launch contract against the compiled helper binary, and providing clean `AppleError::PlatformUnavailable` stubs on non-macOS.

**Non-Goals**:
- Do NOT create any non-Cargo direct subdirectory under `crates/plugins/apple/` (keep ALL helper assets inside `crates/plugins/apple/notifier-helper/assets/`).
- Do NOT create `crates/plugins/apple/noko-plugin.toml`.
- Do NOT trigger live macOS UserNotifications TCC prompts during automated tests.
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `packaging/homebrew/units.toml`, or `scripts/*.sh`.
- Keep every Rust source file strictly under 1,000 lines and inherit workspace `unsafe_code = "forbid"`.

### Write Ownership

- **writePaths**: `crates/plugins/apple/notifier-helper/src`, `crates/plugins/apple/notifier-helper/tests`, `crates/plugins/apple/notifier-helper/assets`, `crates/plugins/apple/notifications/src`, `crates/plugins/apple/notifications/tests`, `impl-plans/active/p3b-13e-apple-notifications-bundle.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Build directly on existing `crates/plugins/apple/notifier-helper/src/lib.rs` (143 lines) and `crates/plugins/apple/notifier-helper/assets/NokoAppleInfo.plist.tmpl` (14 lines).

1. **`crates/plugins/apple/notifier-helper/assets/`**:
   - Preserve `NokoAppleInfo.plist.tmpl` (`CFBundleIdentifier = com.tacogips.noko-apple`, all 6 upstream TCC keys + `NSMicrophoneUsageDescription`, D12-clean zero `"gateway"`).
   - Add `NokoAppleNotifierInfo.plist.tmpl`: valid Apple XML plist for `NokoAppleNotifier.app/Contents/Info.plist` (`CFBundleIdentifier = com.tacogips.noko-apple.notifier`, `CFBundleName = NokoAppleNotifier`, `CFBundleExecutable = NokoAppleNotifier`, `CFBundlePackageType = APPL`, `LSUIElement = true`, `CFBundleShortVersionString = 0.1.0`, zero `"gateway"`).
   - Add `NokoAppleNotifier.swift`: minimal macOS Swift helper (`D16` exception) reading a JSON protocol v1 `Request` from stdin and writing a JSON protocol v1 `Response` to stdout (`protocolVersion = 1`). Must handle unsupported protocol versions AND an explicit non-TCC `--protocol-check` / dry-run flag (or `dryRun: true` argument) purely in-process without calling live `UNUserNotificationCenter` or triggering macOS TCC prompts; live operations use `UserNotifications` / `osascript` only when invoked normally.
2. **`crates/plugins/apple/notifier-helper/src/` (`noko-plugin-apple-notifier-helper`)**:
   - Preserve `APPLE_INFO_PLIST`, `PROTOCOL_VERSION`, `Request`, `Operation`, `Response`, `DecodeError`, `decode_response`, `helper_candidates`.
   - Embed `NOTIFIER_INFO_PLIST = include_str!("../assets/NokoAppleNotifierInfo.plist.tmpl")` and `NOTIFIER_SWIFT_SOURCE = include_str!("../assets/NokoAppleNotifier.swift")`.
   - Add `bundle` module (`StagedBundlePaths { app_dir, info_plist, executable, cli_info_plist }` and `stage_notifier_bundle(output_root: &Path) -> Result<StagedBundlePaths, AppleError>`):
     - On `#[cfg(target_os = "macos")]`: creates `<output_root>/NokoAppleNotifier.app/Contents/MacOS`, renders `Contents/Info.plist` and `<output_root>/NokoAppleInfo.plist`, compiles `NokoAppleNotifier.swift` into `<output_root>/NokoAppleNotifier.app/Contents/MacOS/NokoAppleNotifier` via `/usr/bin/swiftc` over `noko-procrun` (fixed path, zero `std::env`, zero `unsafe`), sets mode `0755`.
     - On `#[cfg(not(target_os = "macos"))]`: returns `Err(AppleError::PlatformUnavailable)`.
3. **`crates/plugins/apple/notifications/src/` (`noko-plugin-apple-notifications`)**:
   - `NotifierTransport` trait (injectable fake for offline tests; macOS production impl discovers helper via `helper_candidates` and executes over `noko-procrun`, falling back to `OsaRunner` `display notification` when helper is absent).
   - `usernoted` SQLite snapshot reader (resolving `DARWIN_USER_DIR` via `native.darwin_user_dir()`, snapshotting via `filestore::snapshot_sqlite_db`, parsing notification records and binary plist payloads safely in pure Rust).

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never read `std::env` to locate `swiftc` or `plutil` — use fixed `/usr/bin/swiftc` and `/usr/bin/plutil` via `noko-procrun` (`noko-archtest` EnvIsolation). Never invoke `UNUserNotificationCenter` during the automated bundle test (use the non-TCC `--protocol-check` / `dryRun` or version-rejection protocol check). Stage bundle into `target/apple-bundle` (authorized `artifactRoots`) so `p3b-13f` can link and inspect it in Wave 3.
- **Required Tests (`IMPL-03B-CONT-DREV-03`)**:
  - `#[cfg(target_os = "macos")]` integration test in `crates/plugins/apple/notifier-helper`:
    1. Calls `stage_notifier_bundle(Path::new("<workspace_root>/target/apple-bundle"))` -> `Ok(paths)`.
    2. Runs `/usr/bin/plutil -lint` on BOTH `target/apple-bundle/NokoAppleNotifier.app/Contents/Info.plist` and `target/apple-bundle/NokoAppleInfo.plist` -> exit 0.
    3. Asserts `NokoAppleInfo.plist` contains `com.tacogips.noko-apple`, all 6 upstream TCC keys, `NSMicrophoneUsageDescription`, and zero `"gateway"`; asserts `NokoAppleNotifier.app/Contents/Info.plist` contains `com.tacogips.noko-apple.notifier`, `LSUIElement`, `NokoAppleNotifier`, and zero `"gateway"`.
    4. Asserts `target/apple-bundle/NokoAppleNotifier.app/Contents/MacOS/NokoAppleNotifier` exists and is executable (`mode & 0o111 != 0`), then launches it via `noko-procrun` with a fake/non-TCC JSON protocol v1 request and verifies a valid `Response` with `protocolVersion == 1` and zero TCC prompts.
  - `#[cfg(not(target_os = "macos"))]` test verifies `stage_notifier_bundle` returns `Err(AppleError::PlatformUnavailable)` while plist/codec/discovery tests pass.
  - `notifications` domain tests: helper protocol post/list/dismiss/dismissAll/settings over fake transport, `osascript` fallback when helper absent, and `usernoted` temp SQLite snapshot + binary plist decode.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-apple-notifier-helper -p noko-plugin-apple-notifications -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-apple-notifier-helper -p noko-plugin-apple-notifications --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-apple-notifier-helper -p noko-plugin-apple-notifications -p noko-release-units --locked` -> exit 0.

- [ ] `NokoAppleNotifierInfo.plist.tmpl`, `NokoAppleNotifier.swift`, `bundle::stage_notifier_bundle`, and `notifications` domain implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [ ] On macOS, `target/apple-bundle/NokoAppleNotifier.app` and `target/apple-bundle/NokoAppleInfo.plist` build, lint clean via `/usr/bin/plutil -lint`, and pass non-TCC protocol v1 launch verification under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B-CONT` Wave 2.

### Session: 2026-12-03 — P11 Apple notifications
- **Status**: In progress; notifications implementation and verification are recorded under `target/IMPL-07/evidence/P11-PLUG-APPLE-NOTIF/`.
- **Notifier helper evidence**: `target/IMPL-07/evidence/P11-PLUG-APPLE-NOTIFIER/` records successful format, clippy, architecture, release, smoke, plist lint, and staging checks. Its nextest run failed in the release-units catalog test, and its hygiene check failed on legacy helper discovery spelling and test literals; see the respective logs for details.
- **Notifications slice**: Implemented injectable helper and automation transports, domain operations and gate, bounded binary plist decoding, and a read-only usernoted snapshot reader. The final format, strict clippy, notifications/helper nextest, architecture nextest, release build, smoke, and hygiene checks all passed; complete logs are in `target/IMPL-07/evidence/P11-PLUG-APPLE-NOTIF/`.
- **Remaining**: The earlier notifier-helper nextest and hygiene failures remain recorded above; this slice did not change notifier-helper files.
- **Review repair**: Corrected the fallback to enable standard additions and post using the same JXA application object; the fallback test now asserts the complete generated script. Verification was rerun in the notifications evidence directory.
