# IMPL-03B-CONT Wave 2: Apple Permissions, Calendar/Reminders & Phone Domains

**Plan ID**: `p3b-13c-apple-permissions-calendar-phone`
**Status**: In Progress
**Parent Plan**: `impl-plans/active/p3b-13-apple-macos.md`
**Depends On**: `["p3b-13a-apple-foundation"]`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§6.1–§6.2)

---

## 1. Intent, Context, and Non-Goals

Implement the three `NativeCapabilities`-backed Apple domain crates: `crates/plugins/apple/permissions`, `crates/plugins/apple/calendar`, and `crates/plugins/apple/phone`.

**Non-Goals**:
- Do NOT put hidden `__phone-audio-player` or `__phone-audio-listener` CLI command dispatch inside `crates/plugins/apple/phone`! Per `design-plugins-social-web-apple.md` §6.1(3) and `IMPL-03B-CONT-DREV-02`, `bins/noko-apple-reader` links `noko-plugin-apple-phone` for read-only phone/Contacts models, so hidden audio command dispatch lives STRICTLY in `crates/plugins/apple/cli-full` (`p3b-13f-apple-tiers-bins`).
- Do NOT touch live macOS EventKit, Contacts, Accessibility, CoreAudio, or TCC prompts in automated tests (use injected fake `NativeCapabilities`).
- Do NOT edit `Cargo.toml` or `Cargo.lock`.
- Keep every Rust source file strictly under 1,000 lines and inherit workspace `unsafe_code = "forbid"`.

### Write Ownership

- **writePaths**: `crates/plugins/apple/permissions/src`, `crates/plugins/apple/permissions/tests`, `crates/plugins/apple/calendar/src`, `crates/plugins/apple/calendar/tests`, `crates/plugins/apple/phone/src`, `crates/plugins/apple/phone/tests`, `impl-plans/active/p3b-13c-apple-permissions-calendar-phone.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/apple/native/src/lib.rs` (trait injection with non-macOS `PlatformUnavailable` propagation).

1. **`crates/plugins/apple/permissions/src/` (`noko-plugin-apple-permissions`)**:
   - Status and request services across all 8 TCC permission surfaces: Calendars, Reminders, Contacts, Automation (Notes, Mail, Clock, System Events), Accessibility, Full Disk Access, Notifications, Microphone.
   - `request_permissions` emits structured streaming progress callbacks BEFORE invoking `native.request_permission(...)` so users see which TCC prompt is about to appear.
2. **`crates/plugins/apple/calendar/src/` (`noko-plugin-apple-calendar`)**:
   - EventKit domain service over `&dyn NativeCapabilities` (`sources`, `calendars`, `events`, `reminders`, `save_event`, `remove_event`, `save_reminder`, `remove_reminder`).
   - `EventKitDateTime` parsing/formatting (all-day vs floating vs zoned RFC 3339).
   - `select_occurrence` recurring series target selector (this-event / future-events / series disambiguation).
   - `plan_search_windows(start, end, max_window_days)` gap-free contiguous search window planner + deterministic cursor/paging.
   - EventKit `save`/`remove` execute strictly ONCE (never retried; on ambiguous native failure annotate `writeOutcome: "unknown"`, `retrySafe: "false"`, `writeAttempts: "1"` directly via `noko_plugin_apple_core::AppleError::with_detail`, since locked `calendar/Cargo.toml` does not depend on `writeretry`).
3. **`crates/plugins/apple/phone/src/` (`noko-plugin-apple-phone`)**:
   - All phone operations gated by `config.domains.phone_calls` (returning `ErrorCode::DomainDisabled` when `false`).
   - Read/domain models and services over `&dyn NativeCapabilities` + `CacheStore`:
     - Contacts search (`contacts_search`), CoreAudio virtual device resolver (`resolve_audio_device`), Continuity `tel:` URI builder/validator, Accessibility tree snapshot + English/Japanese label matcher (`match_ax_button` supporting EN/JA call UI labels and role/title re-check before action), and all 8 phone actions (each attempted strictly ONCE, annotating `writeOutcome: "unknown"`, `retrySafe: "false"`, `writeAttempts: "1"` directly via `noko_plugin_apple_core::AppleError::with_detail` on unproven failure, since locked `phone/Cargo.toml` does not depend on `writeretry`).
     - Pure data/state machine types for `<cache_dir>/phone-audio/session.json` and `<cache_dir>/phone-listener/{session.json,audio-input-events.jsonl,chunks/}` including RMS speech-detection state machine (`RmsDetector`) and strictly monotonic event sequence numbers (consumed by `cli-full`'s hidden audio commands in Wave 3 without embedding CLI dispatch here).

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Keep hidden `__phone-audio-player` and `__phone-audio-listener` command dispatch OUT of `crates/plugins/apple/phone` (belongs strictly in `cli-full`). Never retry EventKit `save`/`remove` or any of the 8 phone actions. Enforce `config.domains.phone_calls == true` before any phone capability executes.
- **Required Tests**:
  - `permissions`: status probe returns all 8 domains from fake `NativeCapabilities`; `request_permissions` emits progress event strictly before calling native request.
  - `calendar`: `plan_search_windows` covers `[start, end]` with zero gaps or overlaps; `select_occurrence` resolves recurring targets deterministically; `save`/`remove` executes strictly once and annotates `writeOutcome: "unknown"` on native failure.
  - `phone`: `domains.phone_calls = false` -> `ErrorCode::DomainDisabled` without calling native; EN & JA Accessibility label matcher matches expected controls and rejects role/title mismatch; `RmsDetector` transitions silence/speech cleanly with strictly increasing event sequences; all 8 phone actions execute once and annotate `writeOutcome: "unknown"` on failure.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-apple-permissions -p noko-plugin-apple-calendar -p noko-plugin-apple-phone -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-apple-permissions -p noko-plugin-apple-calendar -p noko-plugin-apple-phone --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-apple-permissions -p noko-plugin-apple-calendar -p noko-plugin-apple-phone --locked` -> exit 0.

- [x] `permissions`, `calendar`, and `phone` domain crates implemented (`< 1000` lines/file, `unsafe_code = "forbid"`, zero hidden audio CLI dispatch in `phone`).
- [x] All fake-injected domain, windowing, EN/JA AX, RMS, and single-attempt write tests pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B-CONT` Wave 2.

### Session: 2026-12-03
- **Status**: Slice implementation and listed completion criteria verified; overall closeout remains in progress because the fresh release build is blocked by missing modules in the concurrently edited notifications crate.
- **Tests**: Locked offline strict clippy, domain nextest, architecture nextest, formatting, hygiene and freshness passed; evidence is under `target/IMPL-07/evidence/P11-PLUG-APPLE-PCP/`. Release build failed; the smoke test used existing binaries and must be repeated after a successful release build.
- **Notes**: Calendar cursor checksums detect accidental changes but are not authenticated; bounded search windows require offset-bearing dates, and paging depends on native ordering and half-open filter behavior. Occurrence identity uses the native DTO's start field; a multi-occurrence Series selection without a date is ambiguous. Reminders share the calendar configuration gate.
