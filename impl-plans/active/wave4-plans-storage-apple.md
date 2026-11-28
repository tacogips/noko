# Wave 4 Child Plan: Phase 3 Storage, Document Official Plugins (S3, Anydoc) & Standalone macOS Apple CLI

**Plan ID**: `wave4-plans-storage-apple`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1, §5.1-§5.2, §6.1-§6.2, §7.2 items 4-5, §8 `W4-D21-10`..`W4-D21-12`, §9.2), `design-docs/specs/decisions.md` (D1-D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `impl-plans/active/p3-plugin-s3-anydoc.md`
- `impl-plans/active/p3-apple-macos.md`
- `impl-plans/active/wave4-plans-storage-apple.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Author two complete, execution-ready Phase 3 Rust implementation plans under `impl-plans/active/` governing the two Storage/Document official plugins (`S3`, `Anydoc` per D20) and the standalone macOS Apple CLI (`Apple` per D16):

1. `impl-plans/active/p3-plugin-s3-anydoc.md` — specifies `crates/plugins/s3` (`bins/noko-s3`) and `crates/plugins/anydoc` (`bins/noko-anydoc`) as D20 official plugins + standalone CLIs on macOS + Linux, enforcing Foundation `noko-fsafe` strict root acquisition and bounded nonblocking reads and D21 remediations (`W4-D21-10`, `W4-D21-11`).
2. `impl-plans/active/p3-apple-macos.md` — specifies `crates/plugins/apple` (`bins/noko-apple`, `bins/noko-apple-reader`, `libexec/NokoAppleNotifier.app`) strictly as a **D16 standalone macOS CLI tool** (NO `noko-plugin.toml`, NOT a built-in workflow plugin, compiling non-macOS stubs on Linux) covering all 7 Apple domains and D21 remediation (`W4-D21-12`).

Both deliverables are **Rust implementation plans** (without Rust function bodies) that remain in `impl-plans/active/` for Phase 3 Rust execution after the global D17/D21 gate passes.

## Explicit Non-Goals & Forbidden Paths

- **PLANNING PHASE ONLY**: Do NOT create or edit Rust files under `src/` or `crates/`, and do NOT edit `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `impl-plans/README.md`, `formal/`, or `design-docs/specs/*`.
- Do NOT write to read-only reference repos `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT create or reference external Q&A files (`design-docs/user-qa/*`, `design-docs/qa/*`, `qa-index`).
- Do NOT specify a `noko-plugin.toml` for `crates/plugins/apple` or register any `noko/apple-*` / `riela/apple-gateway-*` workflow action (`D16`).
- Do NOT write full Rust function bodies; pin only crate/module layouts, trait/type/error signatures, invariants, task dependencies, and test/verification matrices.
- **D12**: Zero `"gateway"` in user-facing CLI names, help text, error prose, or `noko-plugin.toml` descriptions (allow only retained internal on-disk/health/env compatibility constants such as `.s3-gateway-*`, `/.well-known/s3-gateway/`, `APPLE_GATEWAY_*`, `~/.config/apple-gateway/config.toml`, and upstream path references).
- Write strictly in English without emojis or private email addresses (`@tacogips.me`).

## Reference Patterns to Imitate

- Accepted Wave 4 design (authoritative source): `design-docs/specs/design-plugins-social-web-apple.md` §1.1-§1.3, §5.1-§5.2, §6.1-§6.2, §7.2(4)-(5), §8 (`W4-D21-10`..`W4-D21-12`), §9.2.
- Accepted Foundation `noko-fsafe` contract: `impl-plans/active/p0-foundation-fs-flock.md` (`Root::open(..., strict_no_symlink = true, hooks)`, `Root::read_file(&rel, max_input_bytes)`, `FaultHooks`).
- Existing repository Rust plan style: `impl-plans/templates/plan-template.md`, `impl-plans/active/p1-gatewaykit-graphql.md`.
- Read-only upstream references:
  - S3 & Anydoc: `/Users/taco/gits/tacogips/vemna/impl-plans/completed/p3-s3-core.md`, `active/p3-s3-{backends,server}.md`, `active/w0-s3-closure.md`, `active/p3-anydoc.md`, `/Users/taco/gits/tacogips/riela/Sources/RielaCLI/ProductionNodeAdapter+FileMarkdownAddon.swift`.
  - Apple: `/Users/taco/gits/tacogips/vemna/impl-plans/active/p3-apple-{core,graphql,native-calendar,notes-mail,notifications-clock,phone,cli,amendments}.md`.

## Exact File-Level Deliverables & Required Content

### 1. `impl-plans/active/p3-plugin-s3-anydoc.md` (Target: 400-600 lines, MAX 1,000 lines, <= 8 module groups, <= 10 tasks)

Must cover **100% of S3 and Anydoc** from design §1, §5.1, §5.2, §7.2(4), and `W4-D21-10`..`W4-D21-11`:
- **D20 Crate Topology & Manifests**:
  - S3: `crates/plugins/s3/{core,config,credfile,sigv4,authz,pagetoken,protocol,backend-posix,backend-upstream,backend-smb,app,server,cli}` + `bins/noko-s3` + `crates/plugins/s3/noko-plugin.toml` (`[[startup]]` serve + `noko/s3-check`, `host_scopes = []`).
  - Anydoc: `crates/plugins/anydoc/{core,native,external,cli}` + `bins/noko-anydoc` + `crates/plugins/anydoc/noko-plugin.toml` (`workflow-convert` -> `["noko/file-markdown-convert", "riela/file-markdown-convert"]`, `host_scopes = []`).
  - External workspace deps Layer 0/1 only; `EnvMap` isolation; `unsafe_code = "forbid"`.
- **S3 Contracts & D21 Remediations (`W4-D21-10`)**:
  - Domain enums, validated newtypes (`BucketName`, `ObjectKey`, `PrincipalId`, `VersionToken`, `EntityTag`), `Backend` async trait + 14-variant `BackendError`, `0600` owner-only `credfile` (zero credential env vars), single shared raw-path/raw-query SigV4 verifier+signer (900s skew, 604_800s presigned, rejecting `STREAMING-*` with `InvalidPayloadPolicy`), default-deny authz (10k principals / 100k grants), AES-256-GCM 7-field scoped 900s unpadded base64url page tokens (16 KiB cap).
  - POSIX backend over `noko-fsafe` (`.s3-gateway-*` compat dirs, `RecoverPendingCommits` 10k cap, 3 crash points, observable file/dir fsync trace hooks closing `w0-s3-closure.md`), upstream backend (TLS 1.2+ `rustls`, `RefuseRedirects`, `0600` staging file, DTD-free `quick-xml`), cross-platform SMB2/3 backend behind testable `Share` trait.
  - Transport-neutral `Application::handle` pipeline (`health -> route -> sigv4 -> authorize -> headers -> service -> encode`), single in-flight readiness probe gate, redacted JSONL telemetry, bounded HTTP/1.1 `hyper`/`axum` server with `CancellationToken` + `JoinSet` drain before closing backend handles.
- **Anydoc Contracts & D21 Remediations (`W4-D21-11`)**:
  - Direct native Rust `anydoc` crate on **macOS + Linux** (unblocking `Q-RUN13-03` wazero/WASM); exact 12 `Format` variants + case-insensitive alias table + `explicit > detect_format > extension` precedence; `Engine` trait operating strictly on validated `&[u8]` bytes (never raw paths); panic-catching native worker; optional operator-only `NOKO_ANYDOC_BIN` exec backend (`--version` check, `0600` temp file in `0700` `noko-fsafe::Container`, `noko-procrun` process-group kill).
  - Dedicated `workflow-convert` contract: accepts `version == None | Some("1")`, `addon.inputs.path` / `addon.inputs.paths` as passive document path data (deduplicated, `<= maxDocuments`), `config.{format, maxInputBytes, maxMarkdownBytes, maxDocuments, allowedRoots, continueOnError}`; rejects `addon.env`, `config.binaryPath`, and workflow `--anydoc-bin` fail-closed before file open or spawn; emits exact nested `fileMarkdown` workflow payload + `when: { always, has_markdown, has_failures }` (distinct from standalone CLI stdout).
  - Foundation `noko-fsafe` strict root acquisition & bounded read: `Root::open(root_path, /* strict_no_symlink = */ true, hooks)` (empty workflow `allowedRoots` confined to `workingDirectory`; empty standalone `allowedRoots` pins parent dir) + `split_rel` + `Root::read_file(&rel, max_input_bytes)` (`O_NOFOLLOW | O_NONBLOCK`, rejecting symlinks/FIFOs/special files and concurrent growth past cap); ceilings (`25_000_000`/`256_000_000`, `1_000_000`/`8_000_000`, `10`/`50`); explicit 4-scenario OS-level `FaultHooks` race test (normal, strict root-acquisition ancestor symlink swap, mid-walk symlink/FIFO swap, concurrent file growth).
- **Lean 4 Traceability & Test Matrix**: Map to `formal/NokoSpec/Plugins/SocialWebApple/S3AnydocPolicy.lean`; include `input -> expected outcome` cases for S3 key traversal, `STREAMING-*`, page-token scope mismatch, POSIX `strict` fsync trace order, `JoinSet` shutdown ordering, Anydoc 4-scenario `FaultHooks` race suite, workflow converter override rejection, nested `fileMarkdown` partial success, and `CARGO_TERM_QUIET=true` nextest/clippy/archtest commands.

### 2. `impl-plans/active/p3-apple-macos.md` (Target: 400-550 lines, MAX 1,000 lines, <= 8 module groups, <= 10 tasks)

Must cover **100% of standalone macOS Apple CLI** from design §1, §6.1, §6.2, §7.2(5), and `W4-D21-12`:
- **D16 Standalone-Only Boundary, Platform Gate & Compile-Time Tier Isolation**:
  - `crates/plugins/apple/{core,config,filestore,osa,writeretry,gql,schema,native,calendar,notes,mail,notifications,clock,phone,permissions,read,write,cli,cli-reader,cli-full,notifier-helper}` + `bins/noko-apple` (role `Full`) + `bins/noko-apple-reader` (role `Reader`, forbids `apple-write`, `phone::audiocmd`, `cli-full`, fails mutations with `WRITE_DISABLED_IN_READER`) + `libexec/NokoAppleNotifier.app`.
  - **MUST NOT ship `noko-plugin.toml`** (`standalone_only = true` in `packaging/homebrew/units.toml`, `darwin-arm64`); `noko-plugin` fails closed on `noko/apple-*` and `riela/apple-gateway-*`; hidden `__phone-audio-{player,listener}` strictly in `bins/noko-apple` (never `noko-apple-reader`, never `noko`).
  - Cross-platform compilation: all pure-Rust crates compile and pass tests on macOS + Linux; `#[cfg(not(target_os = "macos"))]` native stubs return `AppleError::PlatformUnavailable`; `unsafe_code = "deny"` only on `crates/plugins/apple` for narrow `#[cfg(target_os = "macos")]` item-scoped FFI/ObjC bridges (or zero-`unsafe` Swift helpers via `noko-procrun` per D16).
- **Core Subsystems & All 7 Domains**:
  - 27 error codes + exit codes `0..=6` + JSON `Encoder`, strict TOML config + `host_owned_equal` guard, `filestore` (HMAC download-key `KeyCodec::verify`, `noko-fsafe` cache containment, read-only SQLite snapshot copy), `osa` (`/usr/bin/osascript` over `noko-procrun` + `appleGatewayWillWrite()`), `AppleWriteRetry` transport-proof state machine (replays ONLY when `definitely_not_dispatched && transient && retries < max_retries && !deadline_exceeded`, delay `min(initial * 2^min(attempt, 5), 60)`s; unproven failures stop with `writeOutcome: "unknown"`, `retrySafe: "false"`).
  - Synchronous GraphQL subset engine (`gql`) + `schema` catalog export + all CLI commands (`version`, `config validate`, `graphql`, `graphql operation`, `permissions status|request`, `file download`, `cache prune`, `schema print|search`).
  - All 7 domains: Permissions, Calendar & Reminders (`EventKit`, `EventKitDateTime`, `SelectOccurrence`, `PlanSearchWindows`), Notes (16 JXA templates), Mail (`Envelope Index` snapshot via `noko-sqlitex`, `.emlx`, tolerant MIME + IANA charsets, JXA writes), Notifications (`NokoAppleNotifier.app` protocol v1 + `osascript` fallback + `usernoted` snapshot), Clock Alarms (JXA UI scripting), Phone Calls (gated by `domains.phone_calls`, Continuity `tel:`, Accessibility EN/JA press, Contacts, CoreAudio, hidden audio commands).
  - Packaging & D21 (`W4-D21-12`): embedded `NokoAppleInfo.plist.tmpl` with all 6 upstream TCC keys PLUS `NSMicrophoneUsageDescription` (`com.tacogips.noko-apple`), fail-closed `NOKO_TEST_LIVE_APPLE=1` guard so automated tests never touch live macOS frameworks/TCC.
- **Lean 4 Traceability & Test Matrix**: Map to `formal/NokoSpec/Plugins/SocialWebApple/ApplePlatformGate.lean`; include `input -> expected outcome` cases for D16 manifest/workflow rejection, Linux `PlatformUnavailable` stub, `noko-apple-reader` mutation + `__phone-audio-*` denial, `AppleWriteRetry` unproven failure `stopUnknown`, `NSMicrophoneUsageDescription` plist presence, and `CARGO_TERM_QUIET=true` nextest/clippy/archtest commands (macOS + Linux).

## Key Pitfalls & Edge Cases

- Never reference `Root::open_file_nofollow` (removed in `W4-DR-02`); use Foundation's `Root::open(..., true, hooks)` and `Root::read_file(&rel, max_input_bytes)`.
- Never put a `noko-plugin.toml` in `p3-apple-macos.md` or imply Apple is a workflow plugin (`D16`).
- Keep both plans strictly <= 1,000 lines, <= 8 module groups, <= 10 tasks, with zero Rust function bodies and D17 prerequisite header.

## Edit Safety & Drift Protocol

- Read `design-docs/specs/design-plugins-social-web-apple.md` (§1, §5, §6, §7.2(4)-(5), §8) and `impl-plans/active/p0-foundation-fs-flock.md` fresh before writing.
- Modify ONLY the three declared `writePaths`; update only this plan's Progress Log after verification succeeds.

## Tasks

### TASK-001: Author `impl-plans/active/p3-plugin-s3-anydoc.md`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p3-plugin-s3-anydoc.md`

### TASK-002: Author `impl-plans/active/p3-apple-macos.md`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p3-apple-macos.md`

## Completion Criteria

- [x] `impl-plans/active/p3-plugin-s3-anydoc.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 module groups, <= 10 tasks), covers 100% of design §5.1-§5.2 + `W4-D21-10`..`11` + `S3AnydocPolicy.lean` traceability, and contains zero Rust function bodies.
- [x] `impl-plans/active/p3-apple-macos.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 module groups, <= 10 tasks), covers 100% of design §6.1-§6.2 + `W4-D21-12` + `ApplePlatformGate.lean` traceability, and contains zero Rust function bodies.
- [x] Both plans pass D12/D16/D20 hygiene, zero external Q&A references, zero emojis, zero private emails.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave4`:
```bash
wc -l impl-plans/active/p3-plugin-s3-anydoc.md impl-plans/active/p3-apple-macos.md
! rg -n -i 'user-qa|qa-index|design-docs/qa|@tacogips\.me|open_file_nofollow' impl-plans/active/p3-plugin-s3-anydoc.md impl-plans/active/p3-apple-macos.md
rg -n 'S3AnydocPolicy|InvalidPayloadPolicy|RecoverPendingCommits|Root::open|Root::read_file|O_NONBLOCK|FaultHooks|fileMarkdown|NOKO_ANYDOC_BIN' impl-plans/active/p3-plugin-s3-anydoc.md
rg -n 'ApplePlatformGate|PlatformUnavailable|WRITE_DISABLED_IN_READER|__phone-audio-player|AppleWriteRetry|NSMicrophoneUsageDescription|NOKO_TEST_LIVE_APPLE' impl-plans/active/p3-apple-macos.md
```
Expected evidence: both line counts <= 1,000; negative grep exits 0 (zero matches); anchor greps exit 0 confirming every required invariant and Lean traceability symbol is present.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Child plan specification authored.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 and TASK-002 plan authoring.
**Notes**: Authored both Phase 3 plans against the accepted design and mapped their Lean contracts. The four assigned content gates passed; formal review and integration remain downstream.

### Session: 2026-11-28 (Step 7 Revision)
**Tasks Completed**: Corrected the Phase 3 architecture test command in both plans to invoke nextest for W4-SA-01 and W4-SA-02.
