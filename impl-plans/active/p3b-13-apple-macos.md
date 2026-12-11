# IMPL-03B Wave 4 / IMPL-03B-CONT: Standalone macOS Apple CLI (`crates/plugins/apple/*`, `bins/noko-apple`, `bins/noko-apple-reader`) — D16

**Plan ID**: `p3b-13-apple-macos`
**Status**: In Progress (Reconciled & Decomposed for `IMPL-03B-CONT` into 6 Disjoint Executable Plans `p3b-13a`..`p3b-13f`)
**Parent Umbrella**: `impl-plans/active/p3-apple-macos.md` (note: per `design-plugins-social-web-apple.md` §§1.4 & 6.1(3) and `IMPL-03B-CONT-DREV-02`, this plan and `p3b-13f-apple-tiers-bins` supersede the umbrella plan's stale `phone::audiocmd` placement by placing hidden `__phone-audio-*` dispatch strictly inside `noko-plugin-apple-cli-full`)
**Depends On**: `p3b-02b-scaffold-web-storage-apple` (committed at HEAD `d0ae18503f07c5cd5e2c5ea47e1c149cff8ac89d`)
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.1–§1.4, §6.1–§6.2, §7.2(5), §8 `W4-D21-12`, §9.2); `design-docs/specs/decisions.md` (`D16`); `formal/NokoSpec/Plugins/SocialWebApple/ApplePlatformGate.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the D16 standalone-only Apple CLI across all 21 subcrates (`crates/plugins/apple/{core,config,filestore,osa,writeretry,gql,schema,native,calendar,notes,mail,notifications,clock,phone,permissions,read,write,cli,cli-reader,cli-full,notifier-helper}`) and both compile-time tier-isolated standalone binaries (`bins/noko-apple`, `bins/noko-apple-reader`), delivering all 7 Apple domains (Permissions, Calendar/Reminders, Notes, Mail, Notifications, Clock Alarms, Phone Calls), hand-written synchronous GraphQL engine, exact `AppleWriteRetry` transport-proof state machine, `NokoAppleInfo.plist.tmpl` with `NSMicrophoneUsageDescription` (`W4-D21-12`), macOS `NokoAppleNotifier.app` bundle assembly + linked `noko-apple` Mach-O `__TEXT,__info_plist` verification (`IMPL-03B-CONT-DREV-03`), `#[cfg(target_os = "macos")]` `noko-procrun` adapters, and clean `#[cfg(not(target_os = "macos"))]` `AppleError::PlatformUnavailable` stubs under `unsafe_code = "forbid"`.

**Non-Goals**:
- Do NOT create `crates/plugins/apple/noko-plugin.toml` (strictly forbidden by D16 and `noko-release-units`).
- Do NOT create any non-Cargo direct subdirectory under `crates/plugins/apple/` (keep all plist/Swift helper assets inside `crates/plugins/apple/notifier-helper/assets/`).
- Do NOT touch live macOS frameworks, user Mail/Notes/Calendar DBs, or trigger TCC prompts during automated tests (fail-closed fake deps by default; live tests gated behind `NOKO_TEST_LIVE_APPLE=1`).
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `packaging/homebrew/units.toml`, `scripts/*.sh`, or pull `objc2`.

### Executable Sub-Plan Decomposition (`IMPL-03B-CONT`)

To prevent single-worker scope overload (observed in the prior session) and maximize safe parallelism across 100% write-disjoint slices, execution is partitioned into 3 shallow waves (6 child plans):

| Wave | Plan ID | Plan Path | Depends On | Owned Crates / Paths |
|---|---|---|---|---|
| Wave 1 | `p3b-13a-apple-foundation` | `impl-plans/active/p3b-13a-apple-foundation.md` | `[]` | `crates/plugins/apple/{core,config,filestore,osa,writeretry,native}` |
| Wave 2 | `p3b-13b-apple-gql-schema-cli-core` | `impl-plans/active/p3b-13b-apple-gql-schema-cli-core.md` | `p3b-13a-apple-foundation` | `crates/plugins/apple/{gql,schema,cli}` |
| Wave 2 | `p3b-13c-apple-permissions-calendar-phone` | `impl-plans/active/p3b-13c-apple-permissions-calendar-phone.md` | `p3b-13a-apple-foundation` | `crates/plugins/apple/{permissions,calendar,phone}` |
| Wave 2 | `p3b-13d-apple-notes-mail-clock` | `impl-plans/active/p3b-13d-apple-notes-mail-clock.md` | `p3b-13a-apple-foundation` | `crates/plugins/apple/{notes,mail,clock}` |
| Wave 2 | `p3b-13e-apple-notifications-bundle` | `impl-plans/active/p3b-13e-apple-notifications-bundle.md` | `p3b-13a-apple-foundation` | `crates/plugins/apple/{notifier-helper,notifications}` + `notifier-helper/assets` |
| Wave 3 | `p3b-13f-apple-tiers-bins` | `impl-plans/active/p3b-13f-apple-tiers-bins.md` | `p3b-13a`, `p3b-13b`, `p3b-13c`, `p3b-13d`, `p3b-13e` | `crates/plugins/apple/{read,write,cli-reader,cli-full}`, `bins/noko-apple`, `bins/noko-apple-reader`, `impl-plans/active/p3b-13-apple-macos.md` |

---

## 2. Key Contracts & DREV-02 / DREV-03 Reconciliation

- **Tier & Hidden Audio Isolation (`IMPL-03B-CONT-DREV-02`, `p3b-13c` & `p3b-13f`)**: `bins/noko-apple-reader` links `noko-plugin-apple-phone` for read-only domain models and forbids `noko-plugin-apple-write` and `noko-plugin-apple-cli-full` (`packaging/homebrew/units.toml` `tier_forbids`); hidden `__phone-audio-player` and `__phone-audio-listener` command dispatch resides strictly inside `noko-plugin-apple-cli-full` (never in `noko-plugin-apple-phone`).
- **macOS Bundle Assembly & Linked-CLI Plist Gate (`IMPL-03B-CONT-DREV-03` / `PREV-01`, `p3b-13e` & `p3b-13f`)**:
  - `crates/plugins/apple/notifier-helper` stages `target/apple-bundle/NokoAppleNotifier.app` (compiled from `assets/NokoAppleNotifier.swift` via `/usr/bin/swiftc` over `noko-procrun` with `assets/NokoAppleNotifierInfo.plist.tmpl`) and `target/apple-bundle/NokoAppleInfo.plist` (from `assets/NokoAppleInfo.plist.tmpl`), lints both rendered plists via `/usr/bin/plutil -lint`, and verifies a non-TCC JSON protocol v1 launch contract against the compiled helper binary.
  - `p3b-13f-apple-tiers-bins` links `target/apple-bundle/NokoAppleInfo.plist` into `target/apple-bundle/cargo/debug/noko-apple` via `cargo rustc` (`-C link-arg=-Wl,-sectcreate,__TEXT,__info_plist,...`) and inspects the embedded Mach-O `(__TEXT,__info_plist)` section directly via `set -o pipefail && /usr/bin/otool -P target/apple-bundle/cargo/debug/noko-apple | tail -n +3 | /usr/bin/plutil -lint -` asserting valid XML (`<stdin>: OK`), `com.tacogips.noko-apple`, all 6 upstream TCC keys + non-empty `NSMicrophoneUsageDescription`, and zero `"gateway"` wording without contacting launchd or requesting microphone access. Final Homebrew tarball assembly and Developer ID signing remain in deferred `scripts/*.sh`.

---

## 3. Aggregate Verification & Completion Criteria

Run in foreground after `p3b-13f-apple-tiers-bins`:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-plugin-apple-clock -p noko-plugin-apple-phone -p noko-plugin-apple-permissions -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-plugin-apple-notifier-helper -p noko-apple -p noko-apple-reader -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-plugin-apple-clock -p noko-plugin-apple-phone -p noko-plugin-apple-permissions -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-plugin-apple-notifier-helper -p noko-apple -p noko-apple-reader --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-plugin-apple-clock -p noko-plugin-apple-phone -p noko-plugin-apple-permissions -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-plugin-apple-notifier-helper -p noko-apple -p noko-apple-reader -p noko-archtest -p noko-release-units --locked` -> exit 0.
4. macOS linked full CLI & notifier bundle gate (`IMPL-03B-CONT-DREV-03` / `PREV-01`):
   - `CARGO_TERM_QUIET=true cargo rustc --offline --locked -p noko-apple --bin noko-apple --target-dir target/apple-bundle/cargo -- -C "link-arg=-Wl,-sectcreate,__TEXT,__info_plist,$PWD/target/apple-bundle/NokoAppleInfo.plist"` -> exit 0.
   - `set -o pipefail && /usr/bin/otool -P target/apple-bundle/cargo/debug/noko-apple | tail -n +3 | /usr/bin/plutil -lint -` -> exit 0 (`<stdin>: OK`), and verify `/usr/bin/otool -P target/apple-bundle/cargo/debug/noko-apple` output contains `com.tacogips.noko-apple`, all 6 upstream TCC keys + non-empty `NSMicrophoneUsageDescription`, and zero `"gateway"` wording.
5. Per-plan Linux cross-platform verification (authorized Linux `x86_64-unknown-linux-gnu` runner, scoped strictly to Apple's 23 packages):
   - `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo build -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-plugin-apple-clock -p noko-plugin-apple-phone -p noko-plugin-apple-permissions -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-plugin-apple-notifier-helper -p noko-apple -p noko-apple-reader --locked`
   - `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-apple-core -p noko-plugin-apple-config -p noko-plugin-apple-filestore -p noko-plugin-apple-osa -p noko-plugin-apple-writeretry -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-notes -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-plugin-apple-clock -p noko-plugin-apple-phone -p noko-plugin-apple-permissions -p noko-plugin-apple-read -p noko-plugin-apple-write -p noko-plugin-apple-cli -p noko-plugin-apple-cli-reader -p noko-plugin-apple-cli-full -p noko-plugin-apple-notifier-helper -p noko-apple -p noko-apple-reader --locked`
   (macOS-only workers MUST record Linux execution as an explicit verification gap if no authorized Linux runner is available).

- [ ] All 21 Apple library crates, `NokoAppleInfo.plist.tmpl`, `NokoAppleNotifier.app` bundle assembly, linked `noko-apple` `__TEXT,__info_plist` verification, and both standalone binaries implemented (`< 1000` lines/file, `unsafe_code = "forbid"`, zero `noko-plugin.toml`).
- [ ] All offline/proptest tests, DREV-02/DREV-03 gates, and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 — implementation started
- Implemented initial D16 platform and role gates, retry decision and delay properties, preliminary native and OSA adapters, and notifier protocol and plist.
- Remaining: complete 27 error codes and encoding, configuration and file storage, retry classification and integration, GraphQL and schema, all seven domain implementations, notifier application bundle, CLI wiring and all plan-required tests. Native macOS permission probing and OSA retry evidence remain incomplete.
- Linux x86_64 verification remains unexecuted: this worker is macOS arm64, no Linux target is installed, and the local Docker daemon is unavailable. Plan-wide verification is pending.

### Session: 2026-11-29 — `IMPL-03B-CONT` reconciliation & decomposition
- **Status**: Reconciled with `IMPL-03B-CONT-DREV-02` (`cli-full`-only hidden audio dispatch superseding umbrella `phone::audiocmd`) and `IMPL-03B-CONT-DREV-03` / `PREV-01` (`NokoAppleNotifier.app` staging + `cargo rustc` Mach-O `__TEXT,__info_plist` link + `/usr/bin/otool -P` / `/usr/bin/plutil -lint -` inspection) and partitioned into 6 write-disjoint executable plans (`p3b-13a`..`p3b-13f`).

### Session: 2026-12-03 (P11-FIX-BIN-APPLE review)
- Linux verification remains a gap: the `noko-verify` Lima guest is aarch64, has no Cargo or mise available, and does not mount this checkout. See `target/IMPL-07/evidence/P11-FIX-BIN-APPLE/linux-guest.log` (exit 1). The required Linux x86_64 tests were not run.

### Session: 2026-12-03 (P11-PLUG-APPLE-CLI-BINS)
- Implemented tier-aware GraphQL and schema dispatch, production binary composition, and mailbox-safe identifiers and scoped cursors. Reader mutation and hidden-command gates and full fake mutation coverage were exercised.
- Evidence: `target/IMPL-07/evidence/P11-PLUG-APPLE-CLI-BINS/summary.md`. Formatting, strict clippy, 116 Apple-only tests, architecture, release build, smoke, plist link and inspection passed. The combined suite and plist staging command remain blocked by the `noko-release-units::release::incremental_catalog_and_tier_bindings` workspace catalog assertion; the helper staging test passed and the plist freshness check passed separately.
- Linux x86_64 verification remains unexecuted; the available Lima guest is aarch64 and lacks the required toolchain and checkout. Completion criteria remain open.

### Session: 2026-12-03 (P11 CLI review repair)
- Added positional global flag and terminator coverage, GraphQL input cases, reader composition mutation gates, and a full-tier fake data mutation.
- The Apple-only suite passed 120 tests; formatting, strict clippy, architecture, release, smoke, plist linking and inspection, hygiene and freshness passed. The combined suite and plist-stage still fail the release-unit workspace catalog assertion; helper staging and plist freshness passed separately. See `target/IMPL-07/evidence/P11-PLUG-APPLE-CLI-BINS/summary.md`.
- Linux x86_64 verification remains unexecuted; the available guest is aarch64 and lacks the toolchain and checkout. Completion criteria remain open.
