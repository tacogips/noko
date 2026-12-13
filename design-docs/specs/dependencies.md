# Dependencies and Supply-Chain Governance

This document defines the Rust crate selection for the **noko** workspace (`D15`, `D17`, `D19`, `D20`, `D21`) and the mandatory supply-chain security and vulnerability triage policy.

> **Implementation Status (`IMPL-00A`, `IMPL-00B`, `IMPL-03A`, `IMPL-03B`, `IMPL-04A`)**: All 8 planning and Lean 4 specification waves, Phase 0 (`IMPL-00A` and `IMPL-00B`), Phase 3A (`IMPL-03A`), and Phase 4A (`IMPL-04A`) are merged on `main`. For Phase 4A Core (`IMPL-04A`), Rust production implementation is explicitly owner-authorized under approved rulings `IMPL-04A-DR-01` (5-crate split under `crates/core/`: `crates/core/noko-workflow`, `crates/core/noko-memory`, pure SQLite-free `crates/core/noko-session`, concrete SQLite `crates/core/noko-store-sqlite`, and `crates/core/noko-loop` per `D19`/`U-P4-08` and `p4-session-store.md`) and `IMPL-04A-DR-07` (EUID-owned `0700`/`0600` private store root + held advisory coordination lock for ordinary CLI writable opens, cache reopens, and runtime migrations, plus an optional minimal targeted probe-skip fix in `crates/foundation/noko-sqlitex/src/probe.rs` when `require_jsonb: false && require_fts5: false`; see [architecture.md](architecture.md#71-binding-global-d17--d21-production-start-gate)). Root `Cargo.toml` wires `crates/core/*`, updates `default-members`, and pins all third-party crates centrally into `[workspace.dependencies]` with committed `Cargo.lock` while preserving fast dev/release build profiles (`[profile.dev]` and `[profile.dev.package."*"]`); `mise.toml` remains unmodified. For offline `--locked` sandbox reproducibility in `IMPL-04A`, root `[workspace.dependencies]` promotes only crates already present in `Cargo.lock` / pre-populated `CARGO_HOME` (`ring = "=0.17.14"` for SHA-256 digests and `regex-syntax = "=0.8.12"` for regex fast-path classification), while extended grapheme-cluster counting (UAX #29), bounded RFC 1950/1951 zlib history splice codecs, strict `{{ placeholder }}` handover template validation/rendering, fail-closed bounded YAML 1.2 subset workflow decoding (with duplicate-key rejection before JSON-map construction), and `Pin<Box<dyn Future>>` object-safe async traits are implemented in safe Rust (`unsafe_code = "forbid"`) without introducing uncached external crates (`unicode-segmentation`, `flate2`, `jsonschema`, `minijinja`, `async-trait` remain deferred to later waves when the dependency cache is refreshed).
>
> **Phase 3B (`IMPL-03B`) Offline Dependency Ruling (`IMPL-03B-DR-01`)**: For `IMPL-03B` (all 10 Social/Web/Webhooky/S3/Anydoc official plugins + D16 standalone Apple CLI), root `[workspace.dependencies]` continues promoting ONLY crates already present in `Cargo.lock` / pre-populated `CARGO_HOME` (such as `ring = "=0.17.14"`, `subtle = "=2.6.1"` if promoted, `zeroize = "=1.9.2"`, `hyper`/`hyper-util`/`http`/`http-body-util`/`tokio-rustls`/`rustls`, `rusqlite` via `noko-sqlitex`, `serde`/`serde_json`/`toml`, `regex`/`fancy-regex`, `chrono`/`chrono-tz`, `base64`, `url`, `uuid`, `tokio`/`tokio-util`, `rustix`/`libc`, `form_urlencoded`/`httpdate` if needed, and `noko-cliargs`/`noko-tool-kit`). Uncached third-party crates (`anydoc`, `tokio-tungstenite`, `quick-xml`, `feed-rs`, `scraper`, `axum`, `secrecy`, `hmac`, `sha2`, `aes-gcm`, `crc32c`, `clap`, `zip`, `flate2`, `hex`, `objc2`) remain deferred until the dependency cache is refreshed; instead, `IMPL-03B` implements HMAC-SHA1/SHA256/AES-256-GCM/SHA-256 via `ring` + `zeroize` redacted secret wrappers, RFC 6455 WebSocket framing over `tokio` + `tokio-rustls` + `ring` (`webhooky`), DTD/entity-rejecting XML/RSS/Atom and HTML/CSS extraction (`web`, `s3`), bounded `hyper` HTTP/1.1 server and Castagnoli CRC32C (`s3`), in-repository safe pure-Rust 12-format native converters (including compressed OOXML/ODF/EPUB containers) in `noko-plugin-anydoc-native` behind `Engine` alongside optional operator `NOKO_ANYDOC_BIN` exec (`anydoc`), `tokio::net::UnixStream::peer_cred` (`meta-marketing` broker), `noko-cliargs` CLI parsing, safe `rustix::fs` fd-relative durability/race seams (`s3`, `anydoc`), and D16 `noko-procrun`/stub macOS adapters (`apple`) in safe Rust (`unsafe_code = "forbid"`). **Plan precedence**: `IMPL-03B-DR-01` through `IMPL-03B-DR-05` in [design-plugins-social-web-apple.md](design-plugins-social-web-apple.md#14-impl-03b-workspace-offline-dependency-and-tooling-rulings) supersede conflicting external-crate, manifest-platform, `noko-fsafe` hook, and `noko-formal-harness` entries in `impl-plans/active/p3-*.md`, which the planning step MUST reconcile before dispatch.
>
> **Phase 5 (`IMPL-05`) Offline Dependency Ruling (`IMPL-05-DR-03`)**: For `IMPL-05` (`crates/core/{noko-work,noko-dirtxn,noko-retention,noko-pkg,noko-registry}`), root `[workspace.dependencies]` continues promoting ONLY crates verified present in `Cargo.lock` / pre-populated `CARGO_HOME`: existing pinned workspace crates (`ring = "=0.17.14"` and `subtle = "=2.6.1"` for SHA-256 and constant-time HMAC-SHA256, `toml = "=0.8.2"` for `noko-plugin.toml`, `serde`/`serde_json`, `rusqlite` via `noko-sqlitex`, `chrono`, `uuid`, `regex`/`fancy-regex`, `thiserror`, `tokio`/`tokio-util`, `url`, `base64`, `rustix = "=1.1.6"` including safe `rustix::fs::fsync` and `rustix::fs::fcntl_fullfsync`, `libc`) plus `icu_normalizer = "=2.3.0"` (already in `Cargo.lock` with `compiled_data` for standards-compliant Unicode NFC normalization in `noko-pkg-sha256-v1`) and optionally `miniz_oxide = "=0.8.9"` (cached with `adler2 = "=2.0.1"`, zero uncached transitive deps; or in-crate safe RFC 1951 deflate/inflate) for pure-Rust bounded `.nokopkg`/`.rielapkg`/`.zip` archives. Uncached crates referenced in Wave 6 plans (`zip`, `tar`, `flate2`, `unicode-normalization`, `unicode-segmentation`, `jsonschema`, `sha2`, `hmac`, `md-5`) remain deferred: (1) `noko-work` reuses ONLY compatible primitives from `noko-session::outputschema::{grapheme, regex_engine}` (NOT `validate_output`, which ignores `$defs`/`$ref`) and implements an offline Draft 2020-12 handover JSON Schema validator enforcing object-only answers, local `$ref`/`$defs`, core Draft 2020-12 assertions, and fail-closed rejection of malformed schemas, non-local/cyclic/unresolved `$ref`, and unsupported assertion keywords before any state mutation; (2) `noko-pkg` implements a safe pure-Rust bounded streaming ZIP reader/writer (`unsafe_code = "forbid"`, Store + Deflate, performing checked ZIP64 directory/extra-field resolution before enforcing `MAX_ENTRIES = 100_000` and seeking, distinguishing ordinary bit-3-clear entries with strict resolved local/central CRC and size equality from valid streamed bit-3 entries with resolved zeroed local placeholders and central-verified trailing data descriptors at `data_start + resolved_central.compressed_size` supporting 12/16-byte 32-bit and 20/24-byte ZIP64 forms, capping actual decoded output per entry and cumulatively before buffering/writing each chunk for all forms, verifying exact decoded length and CRC-32 before publishing the staged tree, and cleaning up on any decode/ZIP64/descriptor failure) plus isolated read-only RFC 1321 MD5 (`legacy_md5.rs`); and (3) `noko-fsafe` adds zero new `unsafe` allowances. See [design-work-pkg-registry.md](design-work-pkg-registry.md#10-inline-clarifications-baseline-reconciliations-and-residual-open-items) (`IMPL-05-DR-01`..`IMPL-05-DR-06`).

---

## 1. Dependency Selection Principles

1. **Workspace-centralized versions**: Every third-party crate is declared once in root `[workspace.dependencies]` and inherited via `workspace = true` in member manifests. Parallel feature tasks do not edit root `Cargo.toml` ad hoc.
2. **Pure-Rust preference for portability**: Prefer pure-Rust implementations (`rustls`, `boa_engine`, `fancy-regex`, `quick-xml`, `ring`/RustCrypto, and `turso` per `D41`) over system or bundled C libraries so macOS and Linux builds stay reproducible without system package drift.
3. **Compile-time tier and D20 plugin isolation**: Never rely on Cargo feature flags alone to separate read vs write/admin tiers in a shared binary crate (Cargo unifies features across workspace targets). Tier separation is enforced via distinct plugin library crates under `crates/plugins/*` and thin `bins/noko-*` binary crates verified via `cargo metadata`, while `noko-archtest` also verifies D20 loose coupling (official plugins depend only on Layer 0/1 crates, never on `crates/core/*`, `crates/services/*`, `crates/app/*`, or `crates/desktop/*`).
4. **Minimal `unsafe` surface (compilable crate-boundary lint)**: Workspace `[workspace.lints.rust]` sets `unsafe_code = "forbid"`, inherited via `[lints] workspace = true` by all regular crates (Rust rejects local `#[allow(unsafe_code)]` under `forbid` with `E0453`). Exactly five audited OS/FFI bridge crates—`noko-fsafe`, `noko-flock`, `noko-procrun`, `noko-plugin-apple` (`#[cfg(target_os = "macos")]` only), and `noko-desktop` (`#[cfg(target_os = "macos")]` only)—may override `[lints.rust]` to `unsafe_code = "deny"` at the crate manifest boundary so narrow, item-scoped `#[allow(unsafe_code)]` blocks with `// SAFETY:` comments can compile (or retain inherited `"forbid"` when safe wrappers suffice). Voice capture (`noko voice`) uses safe `cpal` + `hound` or a macOS Swift subprocess helper (`D16`) and requires no `unsafe` exception. Crate-level `#![allow(unsafe_code)]` is forbidden everywhere and audited by `noko-archtest`.
5. **Toolchain alignment**: Rust edition `2024` (with `[workspace.package] rust-version = "1.100"` tracking the `mise.toml` pinned toolchain, currently `1.100.0`), `cargo-nextest`, `cargo-audit`, `cargo-deny`, `gitleaks`, and Lean `4.36.0`.

---

## 2. Workspace Crate Selection by Layer

### 2.1 Core Runtime, Async, and Serialization

| Capability | Selected Crate(s) | Key Features / Usage | Rationale & Rejected Alternatives |
|------------|-------------------|----------------------|-----------------------------------|
| Async runtime | `tokio`, `tokio-util`, `futures` | `rt-multi-thread`, `macros`, `sync`, `time`, `process`, `signal`, `net`, `io-util`; `CancellationToken`, `TaskTracker` | Industry-standard structured concurrency (`D19`); integrates natively with `axum`, `reqwest`, and GPUI background bridges. |
| Serialization | `serde`, `serde_json`, `toml` | `derive`; `toml` for `units.toml`, config parsing, and `noko-plugin.toml` manifests (`D20`) | Idiomatic strongly-typed Rust serde replaces Go `jsonvalue`/`swiftjson`/`codable` emulation (`D15`). |
| CLI parsing | `clap` + `noko-cliargs` | `derive`, `env`, `wrap_help` | Compile-time typed subcommand tree and consistent `--help` exit `0`; `noko-cliargs` handles specialized scanner rules (`--` terminator, leading-dash value guard). |
| Error handling | `thiserror` (libs), `anyhow` (bins/tooling) | Typed error enums in all library crates | Eliminates sentinel error strings and enables exhaustive matching (`D19`). |
| Observability & OTel | `tracing`, `tracing-subscriber`, `opentelemetry`, `opentelemetry-otlp`, `tracing-opentelemetry` | Structured spans, JSON/text formatting, OTLP export | Unified structured logging and OpenTelemetry export (`NOKO_OTEL_*`). |
| Identifiers & text | `uuid` (`v4`, `v7`), `chrono`, `chrono-tz`, `unicode-segmentation`, `hex`, `base64` | Grapheme-cluster length counting (`unicode-segmentation`), IANA TZ cron evaluation (`chrono-tz`) | Matches grapheme-cluster output-schema caps without porting Swift's `String` internals. |

### 2.2 Filesystem, Locking, Process, and Storage (Phase 0 Foundation)

| Capability | Selected Crate(s) | Key Features / Usage | Rationale & Rejected Alternatives |
|------------|-------------------|----------------------|-----------------------------------|
| POSIX syscalls (`noko-fsafe`, `noko-flock`, `noko-procrun`) | `rustix` (+ `libc` only for darwin-only `F_GETPATH` / `RENAME_EXCL` / `F_FULLFSYNC` and audited `noko_fsafe::shared_wal` byte-range `fcntl` / `mmap`) | `fs`, `process`, `param`, `io` | Safe, typed wrappers around `openat(O_NOFOLLOW)`, `fstat`, `fchmod`, `flock`, `renameat_with`, process groups, and `noko_fsafe::shared_wal` (`O_NOFOLLOW` open, `F_FULLFSYNC`, shared-WAL byte locks, and `SharedMapping` under `noko-fsafe`'s existing audited `unsafe_code = "deny"` boundary so `noko-sqlitex` remains `unsafe_code = "forbid"`). |
| Embedded SQL storage (`noko-sqlitex`, `D41`) | `turso` (`=0.8.4`) | `default-features = false`, `features = ["pure-rust-crypto"]` (disables global `mimalloc` allocator and duplicate `fts`; uses pure-Rust `aegis` crypto; `[profile.dev.package.turso_core] opt-level = 3`) | Pure-Rust SQLite-compatible embedded engine (`github.com/tursodatabase/turso`) replacing `rusqlite`, `libsqlite3-sys`, `sqlite-plugin`, and `noko-memory`'s direct `bindgen = "=0.72.1"` build script (`D41`, [design-turso-storage.md](design-turso-storage.md)). Accessed synchronously via `turso::core` behind `noko-sqlitex` (`NoFollowIo` + pure-RAM `MemoryReadSnapshot`/`ReadOnlyMemorySnapshotIo` + `noko_fsafe::shared_wal`, backed by committed 28-test compatibility suite `crates/foundation/noko-sqlitex/tests/turso_compat/`), with pure safe-Rust `turso::core::IO` replacing `sqlite-plugin` C VFS in `noko-memory`. Supply-chain audit against committed `Cargo.lock`: `cargo audit` exits `0` (`0` vulnerabilities across 1,368 locked dependencies); `cargo deny check advisories bans licenses sources` exits `0` (`advisories ok, bans ok, licenses ok, sources ok`; `cfg_block 0.1.1` emits only a non-fatal `no-license-field` warning for its Apache-2.0 `LICENSE` SHA-256 `408bbc4d10bdf74d8c9b74b64ea4910603257e24133da18edc4d16198e3b4010`); `turso_core`/`turso_sdk_kit`/`turso_ext` `build.rs` scripts audited clean. Upstream `turso_sdk_kit 0.8.4` / `turso_sync_sdk_kit 0.8.4` retain a transitive `bindgen` build-dependency entry in `Cargo.lock` (BSD-3-Clause, 0 advisories) distinct from `noko`'s removed direct `bindgen` integration. `rusqlite` and `libsqlite3-sys` coexist temporarily during Waves 0–4 behind `noko_sqlitex::turso::*` and are removed from `Cargo.toml` and `Cargo.lock` in Wave 5. |
| Archives (`noko-pkg`) | `miniz_oxide` (offline `IMPL-05-DR-03` bounded pure-Rust ZIP) / deferred `tar`, `flate2`, `zip` | `.nokopkg` / `.rielapkg` / `.zip` packing and bounded streaming extraction | Pure Rust; no external `ditto`/`tar`/`unzip` subprocess dependencies. |
| Embedded JS (`noko-jsengine`) | `boa_engine` | Sandboxed pure-Rust ECMAScript boolean filter engine | Pure Rust (no C/bindgen cross-compilation issues on macOS/Linux), supports runtime loop/instruction limits and clean isolation behind the `JsFilterEngine` trait. |
| Regex (`noko-regexpx`, internal) | `regex` (internal), `fancy-regex` (user patterns) | Linear-time default; lookaround/backreferences with backtracking caps for user patterns | Prevents ReDoS on fixed internal patterns while supporting user lookaround patterns with bounded backtracking. |

### 2.3 HTTP, GraphQL, WebAuthn, Crypto, and Web Parsing

| Capability | Selected Crate(s) | Key Features / Usage | Rationale & Rejected Alternatives |
|------------|-------------------|----------------------|-----------------------------------|
| HTTP client (`noko-httpx`, tools) | `hyper`, `hyper-util`, `http`, `http-body-util`, `tower`, `rustls`, `tokio-rustls`, `rustls-pki-types`, `webpki-roots`, `url` (plus `reqwest` if needed by later higher-layer tools) | `rustls` and `tokio-rustls` pinned with `default-features = false` + `ring` + `tls12` (never `aws-lc-rs`); `hyper` `client`/`http1`/`http2` | Pure-Rust TLS (`rustls` on `ring` to avoid `aws-lc-rs` CMake/NASM build drift), ephemeral no-cookie clients, fail-closed redirect policies (refusing body-preserving `307`/`308` under `AllowHosts` and `AllowHosts([])`), custom DNS/connect-time SSRF IP guard, and a custom `hyper`/`tower` transport observer seam that positively records pre-handoff DNS/connect/TLS failures while defaulting to `Outcome::Unknown` whenever connection hand-over occurred or dispatch evidence is missing/ambiguous across pooled or reused connections. |
| HTTP server (`noko-server`) | `axum`, `tower`, `tower-http` | Routing, middleware, CSRF, request limits, static asset serving | Idiomatic Tokio/Hyper server stack (`D19`). |
| GraphQL (`noko-graphql`, `noko-tool-kit`) | `async-graphql`, `async-graphql-axum` | Strongly-typed SDL generation, query execution, Axum integration | Eliminates hand-written GraphQL executor boilerplate while guaranteeing every exposed schema field is backed by a real resolver. |
| Passkeys (`noko-server`, `auth`) | `webauthn-rs` | FIDO2 / WebAuthn registration and authentication | Audited Rust WebAuthn implementation replacing `swift-webauthn` / `go-webauthn`. |
| Cryptography & signing | `ring` (or `sha2`, `hmac`, `rsa`, `pkcs8`), `rand`, `zeroize` | SHA-256 digests, AWS SigV4 HMAC, in-process RS256 JWT signing for Google OCR, cryptographic pairing codes, zeroizing secret buffers | Pure-Rust / audited crypto; eliminates external `openssl` subprocess calls. |
| XML, Feeds, HTML (`noko-publicweb`, `noko-web`) | `quick-xml`, `feed-rs`, `scraper` | RSS/Atom feed parsing and HTML text extraction | Pure Rust; replaces `CRielaXML2` (`libxml2`). |
| JSON Schema (`noko-session`) | `jsonschema` | Workflow output schema validation | Standards-compliant Draft 2020-12 validation integrated with grapheme-cluster length checks. |

### 2.4 Native Desktop GUI and macOS Integration (D16, D17)

| Capability | Selected Crate(s) | Platform | Rationale |
|------------|-------------------|----------|-----------|
| Native GPU Desktop UI (`noko-desktop`, `noko-app`) | `gpui` | macOS (Metal), Linux (Vulkan/Blade) | Native Rust GPU-accelerated UI framework (`Entity`, `Context`, `EventEmitter`, `Render`, `Task`) replacing Wails/Tauri/WebView (`D17`, `D19`). Pinned to a verified release/revision in workspace `Cargo.toml`. |
| macOS desktop shell & tray | `objc2`, `objc2-foundation`, `objc2-app-kit` (or `tray-icon` where appropriate) | `#[cfg(target_os = "macos")]` | Native macOS menu bar item, login item, and notification hooks; cleanly compiled out on Linux. |
| Standalone macOS Apple CLI tools (`noko-plugin-apple`: `noko-apple`, `noko-apple-reader`) | Minimal Swift helpers (`EventKit`, `UserNotifications`, `Contacts`, `CoreAudio`) or `objc2` bridges | `#[cfg(target_os = "macos")]` only (`D16`) | Explicitly permitted by `D16`; non-macOS stubs ensure `cargo build --workspace` succeeds on Linux with zero Apple framework dependencies. Not a workflow plugin. |
| Voice capture (`noko voice`) | `cpal` (or macOS CoreAudio/Swift helper) + `hound` (WAV PCM writer) | `#[cfg(target_os = "macos")]` | Clean 16-bit 16 kHz mono WAV recording with clean non-macOS `unavailable` stub. |

### 2.5 Testing and Verification Dev-Dependencies

| Capability | Selected Crate / Tool | Usage |
|------------|-----------------------|-------|
| Test runner | `cargo-nextest` | Fast parallel test execution (`mise run test`). |
| Property-based testing | `proptest` | Seeded input generation for Lean 4 differential oracle tests (`noko-formal-harness`). |
| HTTP & filesystem test doubles | `wiremock`, `rcgen` (`default-features = false` with `ring`, never `aws-lc-rs`), `tempfile`, `cargo_metadata` | Deterministic HTTP and loopback HTTPS TLS stub servers (for `noko-httpx` 307/308 conformance), temp workspaces, and workspace dependency-graph tier checks (`noko-archtest`). |

---

## 3. Supply-Chain Security and Vulnerability Triage Policy

### 3.1 Automated Gates

1. **`mise run audit`**: Runs `cargo audit` against the RustSec Advisory Database and `cargo deny check` (`deny.toml`) covering advisories, approved OSI licenses (`MIT`, `Apache-2.0`, `BSD-2-Clause`, `BSD-3-Clause`, `ISC`, `MPL-2.0`, `Unicode-3.0`, `Zlib`), banned crates, and duplicate/git source restrictions.
2. **Override / fixture isolation**: Production `mise run audit` rejects any test/fixture override environment variables (`NOKO_AUDIT_INPUT`, `NOKO_AUDIT_NOW`, `NOKO_AUDIT_TRIAGE_FILE`) with an explicit stderr diagnostic. Self-tests of the triage evaluator run only under a separate `mise run audit:selftest` task.
3. **Lockfile integrity**: CI and release builds run with `--locked` (`cargo build --locked`, `cargo nextest run --locked`) and fail on unpinned or drifted dependencies.
4. **Secret scanning**: `gitleaks` runs via pre-commit and CI; secret-dependent local commands run via `kinko exec`.

### 3.2 Vulnerability Triage Rules

- Any new **reachable** RustSec vulnerability (`RUSTSEC-YYYY-NNNN`) fails `mise run audit` and CI.
- Every triaged finding is recorded in the **Active Triage Table** below with:
  - Crate name and version
  - Exact advisory ID matching `^RUSTSEC-[0-9]{4}-[0-9]{4,}$` (no wildcards)
  - Reachability in `noko`'s dependency/call graph (`yes` / `no`)
  - Action (`upgrade`, `replace`, or `accept`)
  - Concrete, non-empty justification
  - Explicit finite ISO-8601 review/expiry date (`YYYY-MM-DD`)
- Only an `accept` row suppresses an active advisory, and ONLY while `Review Date >= current UTC date` with a non-empty reason and exact advisory ID. Expired or malformed rows, active `upgrade`/`replace` rows, or scanner errors fail the gate.
- The accepted rows must equal the `deny.toml` ignore set, and each must match an advisory in a scan that does not apply `.cargo/audit.toml`, so no tool-level ignore can hide an untriaged finding ([design-verification-cutover.md](design-verification-cutover.md) §5.2.3).
- `D-OWNER-1.0-RESOLUTIONS` item 6 approves two rows until `2027-03-07`, to replace the placeholder row below together with that gate change: `RUSTSEC-2026-0543` (`chrono` 0.4.45) and `RUSTSEC-2026-0555` (`chrono-tz` 0.10.4). Both: reachable `yes`, action `accept`, reason "unmaintained notice with no upgrade; `jiff` migration in 1.1".

### 3.3 Active Vulnerability Triage Table

| Crate | Advisory | Reachable | Action | Reason | Review Date |
|-------|----------|-----------|--------|--------|-------------|
| chrono 0.4.45 | RUSTSEC-2026-0543 | yes | accept | unmaintained notice with no upgrade; `jiff` migration in 1.1 | 2027-03-07 |
| chrono-tz 0.10.4 | RUSTSEC-2026-0555 | yes | accept | unmaintained notice with no upgrade; `jiff` migration in 1.1 | 2027-03-07 |

---

## 4. References

- [architecture.md](architecture.md) — Layered Cargo workspace crate graph
- [decisions.md](decisions.md) — Binding decisions `D15`, `D16`, `D17`, `D19`, `D20`, `D21`
- [design-lean-verification.md](design-lean-verification.md) — Lean 4.36.0 toolchain and zero-Mathlib policy
