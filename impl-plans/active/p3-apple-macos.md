# Standalone Apple macOS Implementation Plan

**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` §§1, 1.4 (`IMPL-03B-DR-01..DR-05`), 6.1–6.2, 7.2(5), 8, 9.2; W4-D21-12; `design-docs/specs/architecture.md` §3.8, §7.1; `design-docs/specs/dependencies.md`.
**Status**: Ready (Owner-Authorized `IMPL-03B` — Delegated to Executable Child Plans `p3b-01`, `p3b-02b`, `p3b-13`)
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

**`IMPL-03B` Owner Authorization & Reconciliation (`IMPL-03B-DR-01..DR-05`)**: Scoped owner authorization in `architecture.md` §7.1 supersedes the prior global D17/D21 pre-implementation gate. Per `IMPL-03B-DR-01` and `D16`, all `crates/plugins/apple/*` subcrates inherit workspace `unsafe_code = "forbid"` (macOS capabilities run via `noko-procrun` / `/usr/bin/osascript` / `/usr/bin/getconf` / `NokoAppleNotifier.app` helpers; `objc2` FFI bridges deferred; non-macOS builds compile clean `AppleError::PlatformUnavailable` stubs). Per `IMPL-03B-DR-02`, `crates/plugins/apple/` MUST NOT ship `noko-plugin.toml`, every direct subdirectory is a Cargo package (with `NokoAppleNotifier.app` plist/helper assets inside `crates/plugins/apple/notifier-helper/`), and `noko-release-units::validate_present_workspace_catalog` recognizes `apple` as the sole D16 standalone-only directory. Per `IMPL-03B-DR-05` and §9.2, `noko-formal-harness` remains deferred while locked Linux build + `AppleError::PlatformUnavailable` execution on an authorized Linux runner remains an explicit acceptance gate. Execution is partitioned into `impl-plans/active/p3b-01-release-units-validation.md`, `impl-plans/active/p3b-02b-scaffold-web-storage-apple.md`, and `impl-plans/active/p3b-13-apple-macos.md`.

## Design Document Reference

**Source**: `design-docs/specs/design-plugins-social-web-apple.md`; `design-docs/specs/decisions.md` D1-D21. Implement the contracts below with Rust files under 1000 lines. Live tests require explicit area opt-in. Inject immutable EnvMap at binary composition roots; libraries do not read ambient environment. Production dependencies are injected only by binaries; tests default to fakes. Redact secrets before truncation and zeroize secret material.

**Scope**: `crates/plugins/apple/{core,config,filestore,osa,writeretry,gql,schema,native,calendar,notes,mail,notifications,clock,phone,permissions,read,write,cli,cli-reader,cli-full,notifier-helper}`, `bins/noko-apple`, `bins/noko-apple-reader`, and `libexec/NokoAppleNotifier.app`. D16 standalone only; workflow registration is excluded. External workspace dependencies are limited to Layer 0/1; internal same-plugin edges form an acyclic DAG and host crates do not link Apple. `noko-archtest` checks transitive tier isolation.

## Modules

### 6.1 D16 Standalone-Only Boundary & Platform Gate

1. **Standalone CLI only — NOT a workflow plugin**:
   - `crates/plugins/apple` MUST NOT contain a `noko-plugin.toml` manifest (`noko-release-units` rejects `noko-apple` if it ships one; `standalone_only = true` in `packaging/homebrew/units.toml`, target `darwin-arm64`).
   - `noko-plugin` unconditionally fails closed on any workflow node referencing `noko/apple-*` or `riela/apple-gateway-*` (`ApplePlatformGate.lean`).
   - Hidden audio child commands (`__phone-audio-player`, `__phone-audio-listener`) are dispatched ONLY inside `bins/noko-apple` (full role) — NEVER in `bins/noko-apple-reader` and NEVER in `bins/noko`.
2. **Cross-platform compilation (`#[cfg(target_os = "macos")]` + Linux stubs)**:
   - All pure-Rust crates (`core`, `config`, `filestore`, `osa`, `writeretry`, `gql`, `schema`, domain models/parsers/mappers, `read`, `write`, `cli`) compile and run unit tests on BOTH macOS and Linux.
   - macOS framework capabilities (EventKit, UserNotifications, Contacts, Accessibility, AppKit, CoreAudio/AVFAudio) live behind consumer-side traits in `crates/plugins/apple/native`. On `#[cfg(target_os = "macos")]`, per **D16** and `IMPL-03B-DR-01`, implementations invoke macOS helper executables / `/usr/bin/osascript` / `/usr/bin/getconf` / `NokoAppleNotifier.app` via `noko-procrun` with zero `unsafe` in Rust (all `crates/plugins/apple/*` subcrates inherit workspace `unsafe_code = "forbid"`; `objc2` FFI bridges remain deferred). On `#[cfg(not(target_os = "macos"))]`, stub implementations return typed `AppleError::PlatformUnavailable` so `cargo build --workspace --locked` and `cargo nextest run --workspace --locked` pass cleanly on Linux.
3. **Compile-time tier isolation**:
   - `bins/noko-apple-reader` (role `Reader`) links `core + config + filestore + osa + gql + schema + domain-reads + read + cli + cli-reader` and FORBIDS `noko-plugin-apple-write`, `phone::audiocmd`, and `cli-full`. Mutations are absent from the reader registry and fail validation with `WRITE_DISABLED_IN_READER`.
   - `bins/noko-apple` (role `Full`) links `read + write + phone::audiocmd + cli-full`.

### 6.2 Core Subsystems and All 7 Apple Domains

- **Core, Config, FileStore, OSA, WriteRetry**:
  - 27 upstream `ErrorCode` variants with exact exit codes (`0, 1, 2, 3, 4, 5, 6`) and JSON envelope (`Encoder`).
  - Strict TOML subset config (`~/.config/apple-gateway/config.toml`, `APPLE_GATEWAY_*` legacy env fallbacks in `env.rs`; `WriteRetry`, `Storage`, `Limits`, 7 `Domains` toggles, `Mail`, `Notifications`, `PhoneCalls`); `host_owned_equal` config guard.
  - `filestore`: HMAC download-key codec (`KeyCodec::verify`), `noko-fsafe` cache-dir containment (`~/.cache/apple-gateway`), safe SQLite snapshot copying (never opening live Apple DBs directly).
  - `osa`: `/usr/bin/osascript` runner over `noko-procrun` with JXA write-wrapper framing (`appleGatewayWillWrite()`).
  - `writeretry`: exact `AppleWriteRetry` transport-proof state machine — replays ONLY when `definitely_not_dispatched && transient && retries < max_retries && !deadline_exceeded` (delay `min(initial * 2^min(attempt, 5), 60)`s). Only JXA pre-write errors (`-1712`, `-600`, `-609`) and `osascript`/notifier-helper launch `EAGAIN`/`ENOMEM` set `definitely_not_dispatched && transient`; `osascript` timeouts, EventKit `save`/`remove`, and all 8 phone actions are attempted ONCE and annotated `writeOutcome: "unknown"`, `retrySafe: "false"`, `writeAttempts`. Readback retries only `timeout`, `appUnavailable`, and `APPLE_EVENT_TIMEOUT`.
- **GraphQL Engine & CLI**:
  - Hand-written synchronous GraphQL subset engine (`gql`: lexer, parser rejecting fragments/spreads/subscriptions/multi-op, variable coercion preserving int vs float vs bool, validator, serial root executor, projection, SDL printer) + `schema` catalog export (`noko-tool-kit` `schema search`, `graphql operation <name>`).
  - CLI commands: `version`, `config validate`, `graphql`, `graphql operation`, `permissions status|request` (streaming prompt progress before request), `file download`, `cache prune`, `schema print`, `schema search`. Global flags `--config`, `--pretty`, `--version`, `--help`/`-h` (detected at any position).
- **7 Domains (100% Capability Parity)**:
  1. **Permissions**: status and request probes for Calendars, Reminders, Contacts, Automation (Notes, Mail, Clock, System Events), Accessibility, Full Disk Access, Notifications, Microphone.
  2. **Calendar & Reminders**: EventKit bridge (`sources`, `calendars`, `events`, `reminders`, `save`/`remove`), `EventKitDateTime` rules, `SelectOccurrence` recurring series target selector, `PlanSearchWindows` gap-free windowing, cursor/paging.
  3. **Notes**: 16 embedded JXA templates (`accounts`, `folders`, batched metadata hydration, body search/snippets, attachment export/materialization, create/replace/move/delete folders, attachments, and notes).
  4. **Mail**: Read-only `noko-sqlitex` queries over snapshotted `~/Library/Mail/V{11,10,9}/MailData/Envelope Index` (`FULL_DISK_ACCESS_REQUIRED` / `MAIL_STORE_NOT_FOUND`), `MailboxURLParser`, `.emlx` length-prefix parser, tolerant MIME parser with IANA charset decoding, SHA-256 stable IDs, attachment materializer; JXA writes (`setRead`, `setFlagged`, `move`, `delete`).
  5. **Notifications**: `libexec/NokoAppleNotifier.app` helper bundle (`com.tacogips.noko-apple.notifier`, `LSUIElement = true`, JSON protocol v1; search order: config `helper_app_path` -> `<prefix>/libexec/NokoAppleNotifier.app` -> `/Applications` -> `~/Applications`, with `AppleGatewayNotifier.app` fallback), `osascript` fallback poster, and `usernoted` SQLite snapshot + binary plist reader (`DARWIN_USER_DIR` via `/usr/bin/getconf`).
  6. **Clock Alarms**: Embedded JXA UI-scripting template (`alarms`, `create`, `toggle`, `update`, `delete`) with ambiguous-label rejection.
  7. **Phone Calls** (gated by `domains.phone_calls`): iPhone Continuity `tel:` placement, Accessibility tree snapshot + English/Japanese label matching + role/title re-checked press (`AXUIElementPerformAction`), Contacts search, CoreAudio virtual device resolution, and hidden `__phone-audio-player` / `__phone-audio-listener` child commands in `noko-apple` managing `<cache_dir>/phone-audio/session.json` and `<cache_dir>/phone-listener/{session.json,audio-input-events.jsonl,chunks/}` with RMS speech-detection state machine and strictly increasing event sequences.
- **Packaging & D21 Remediations**:
  1. **Embedded `NokoAppleInfo.plist.tmpl`**: Includes all 6 upstream TCC usage keys PLUS the previously missing `NSMicrophoneUsageDescription`, bundle ID `com.tacogips.noko-apple`, and D12-clean `noko-apple` prose.
  2. **Eliminates broken host audio routing**: Under D16 standalone-only architecture, `noko` never links Apple or dispatches `__phone-audio-*`, eliminating upstream `riela`'s broken host-routing bug (`p3-apple-amendments.md` TASK-003).
  3. **Fail-closed test guards (`NOKO_TEST_LIVE_APPLE=1`)**: Automated tests on macOS and Linux run exclusively against injected fakes and never touch the user's Mac or TCC prompts.

---

### Public contract signatures

```rust
pub trait NativeCapabilities: Send + Sync {
    fn permissions_status(&self) -> Result<PermissionStatus, AppleError>;
}
pub trait KeyCodec: Send + Sync {
    fn verify(&self, token: &str) -> Result<DownloadKey, AppleError>;
}
```

Map all 27 error variants and exit codes to the cited upstream Apple contracts. Retain compatibility names only in internal lookup tables; do not print them in user-facing output. Secrets must be redacted before truncation. Document the release formula signing caveat: ad-hoc signing can reset TCC grants.

## Lean Traceability

#### 5. `formal/NokoSpec/Plugins/SocialWebApple/ApplePlatformGate.lean`
- **Imports**: `NokoSpec.Common.WriteRetry`
- **Models**:
  - `TargetOS` (`macos | linux | other`), `AppleRole` (`full | reader`), `AppleCapabilityKind` (`eventKit | notifications | accessibility | phoneAudio | liveNotesMail | pureSchemaValidation`), `evaluatePlatformGate : TargetOS → AppleCapabilityKind → GateResult`.
  - `PluginRegistrationCheck`: `isAppleWorkflowId`, `validateWorkflowPluginManifest`, `resolveWorkflowPluginId` (enforcing D16 exclusion of `apple` manifests and `noko/apple-*` / `riela/apple-gateway-*` identifiers).
  - `AppleOpKind` (`query | mutation | hiddenPhoneAudio`), `authorizeAppleOp : AppleRole → AppleOpKind → Bool`.
  - `AppleWriteFailure { definitelyNotDispatched : Bool, transient : Bool }`, `AppleWriteState { retries, maxRetries : Nat, deadlineExceeded : Bool }`, `decideAppleWriteRetry`, `appleRetryDelay (initial attempt : Nat) : Nat := min (initial * 2 ^ min attempt 5) 60`.
- **Required Substantive Theorems**:
  1. `apple_plugin_manifest_always_rejected_d16`: Any manifest with `pluginId = "apple"` fails `validateWorkflowPluginManifest` with `.excludedByD16`.
  2. `apple_workflow_ids_always_rejected_d16`: Every `noko/apple-*` and `riela/apple-gateway-*` identifier fails workflow resolution before subprocess spawn.
  3. `non_macos_native_capabilities_unavailable`: For any `os ≠ .macos` and any native `AppleCapabilityKind` (`≠ .pureSchemaValidation`), `evaluatePlatformGate os cap = .platformUnavailable`, while `pureSchemaValidation` returns `.allowed` on every OS.
  4. `apple_reader_forbids_mutations_and_phone_audio`: `authorizeAppleOp .reader .mutation = false` and `authorizeAppleOp .reader .hiddenPhoneAudio = false`.
  5. `apple_write_retry_requires_transport_proof`: `decideAppleWriteRetry f st = .retry` implies `f.definitelyNotDispatched = true ∧ f.transient = true ∧ st.retries < st.maxRetries ∧ st.deadlineExceeded = false`.
  6. `apple_unproven_failure_never_retries_and_marks_unknown`: Whenever `f.definitelyNotDispatched = false`, `decideAppleWriteRetry f st = .stopUnknown` (never `.retry`).
  7. `apple_retry_delay_bounded`: For all `initial` and `attempt`, `appleRetryDelay initial attempt <= 60`.

---

## Tasks and Module Status

| Task | Deliverables | Depends on | Status |
|---|---|---|---|
| TASK-001 | `crates/plugins/apple/{core,config,filestore,osa,writeretry}` and retry tests | Foundation, D17 gate | NOT_STARTED |
| TASK-002 | `crates/plugins/apple/{gql,schema,read,write}` parser, schema and role gates | TASK-001 | NOT_STARTED |
| TASK-003 | `crates/plugins/apple/{native,permissions,calendar,notes,mail}` with Linux stubs and fake tests | TASK-001 | NOT_STARTED |
| TASK-004 | `crates/plugins/apple/{notifications,clock,phone,notifier-helper}` and helper bundle | TASK-001, TASK-003 | NOT_STARTED |
| TASK-005 | `crates/plugins/apple/{cli,cli-reader,cli-full}`, both bins, packaging, plist and tier isolation | TASK-002, TASK-003, TASK-004 | NOT_STARTED |
| TASK-006 | Offline domain, formal differential and architecture tests on macOS and Linux | TASK-005 | NOT_STARTED |

## Dependencies

Foundation fsafe, sqlitex and procrun, SDK, packaging and Lean oracle must be available before implementation. The formal module is owned by the separate Wave 4 Lean plan.

## Verification Matrix

| Input | Expected outcome |
|---|---|
| Apple manifest or Apple workflow ID | D16 rejection before spawn |
| Linux native operation | `AppleError::PlatformUnavailable`; pure schema validation works |
| Reader mutation or `__phone-audio-player` | `WRITE_DISABLED_IN_READER` for mutation; hidden audio unavailable |
| Unproven dispatch failure | `AppleWriteRetry` stopUnknown; no replay; unknown outcome |
| Packaged plist | All six upstream usage keys and `NSMicrophoneUsageDescription` present |
| Automated test without `NOKO_TEST_LIVE_APPLE=1` | Injected fakes only; no framework or TCC access |

## Completion Criteria

- [ ] All tasks and seven domains implemented with standalone-only packaging and platform stubs.
- [ ] Reader closure and runtime registry forbid writes and hidden audio.
- [ ] Offline tests cover matrix, retry, redaction, formal differential and packaging.
- [ ] macOS and Linux builds, tests, lint and architecture gates pass.

## Verification Commands

Run on macOS and on an authorized Linux (`x86_64-unknown-linux-gnu`) runner per `design-plugins-social-web-apple.md` §9.2 (`noko-formal-harness` remains deferred outside `IMPL-03B` per `IMPL-03B-DR-05`; Lean theorems are verified directly via crate-local offline unit and `proptest` suites, and macOS-only sandboxes record Linux execution as an explicit verification gap):

```sh
CARGO_TERM_QUIET=true cargo fmt -- --check
CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace --locked
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest -p noko-release-units --locked
```

## Progress Log

### Session: 2026-11-28
Plan authored; implementation awaits the global gate.

## Related Plans

- Foundation: `impl-plans/active/p0-foundation-fs-flock.md`
- Formal model: `impl-plans/active/wave4-lean-s3-anydoc-apple.md`
