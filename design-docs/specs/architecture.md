# Architecture Design

This document defines the master system architecture for **noko**, a Rust + GPUI platform implementing the full capabilities of `riela` (Swift baseline `53f3a229`) and `vemna` (Go port design) as an idiomatic, Rust-native workspace governed by formal Lean 4 specifications.

Binding architectural rulings live in [decisions.md](decisions.md) (`D1`-`D39`). This document translates those rulings into the Cargo workspace layout, crate dependency graph, `herdr`-style plugin system, GPUI desktop architecture, security boundaries, distribution model, and phased execution plan. For config-only runtime path resolution (`~/.config/noko/config.toml`) and the DB-only compact-JSON workflow registry (`D39`), see [design-config-db-workflows.md](design-config-db-workflows.md).

---

## 1. Goals, Principles, and Non-Goals

### 1.1 Goals

- **Full capability parity and architectural advancement (D15, D19, D21)**: Deliver every workflow, runtime, storage, agent, service, bot, Ask, pairing/remote, and integration plugin capability from `riela` and `vemna` using idiomatic Rust and native GPUI rather than emulating Swift/Go quirks or porting upstream defects.
- **Simple manifest-and-subprocess plugin architecture & standalone tier-isolated CLIs (D12, D14, D20)**: Adopt `herdr`-style declarative `noko-plugin.toml` plugins executed as bounded subprocesses with injected `NOKO_*` environment variables (no custom plugin worker RPC or ABI), build all 20 official external integrations as loosely-coupled workspace crates under `crates/plugins/<name>` executable both as `noko` plugins and as independently installable `noko-<tool>[-<tier>]` CLIs, and eliminate the word "gateway" from all user-facing CLI names, help text, error prose, documentation, and Homebrew descriptions.
- **Native GPUI desktop host (D17)**: Replace the legacy Swift AppKit menu-bar host, Tauri shell, and Wails/WebView desktop design with a single native GPU-accelerated Rust desktop binary (`noko-app`) built on `gpui`.
- **Formal-first cross-domain gate and zero-omission traceability (D17, D21)**: Author and adversarially review all migration plans, implementation plans, zero-`sorry` Lean 4 specifications (`formal/NokoSpec/`), and the 100% traceability/defect-remediation audit (`design-docs/specs/design-verification-cutover.md`) across **every** domain from `vemna` and `riela` before **any** Rust production implementation begins (subject to the scoped owner-authorized `IMPL-00A`, `IMPL-00B`, and `IMPL-03A` exceptions in Section 7.1 while `GATE-0` and `W8-REC-06` are tracked separately). Passing Wave 1 alone completes Phase 0 planning and Foundation specs; it does not authorize starting Rust production code while later-domain plans or Lean specifications remain pending.
- **Built-in node stall recovery (D18)**: Ship a periodic node stall watchdog with configurable `nudge` / `rerun` recovery and escalating fresh-session handover restarts as a first-class runner capability.

### 1.2 Rust-Native Design Rules (D19, D20)

1. **Cargo workspace boundaries**: One Cargo workspace (`resolver = "2"`) with centralized `[workspace.dependencies]` and `[workspace.lints]`. Libraries live under `crates/`; official plugin packages live under `crates/plugins/`; thin executable entrypoints live under `bins/`.
2. **Compile-time tier isolation**: Lower-tier binaries (for example `bins/noko-gmail-reader`) are separate Cargo packages that depend ONLY on their plugin `core` and permitted tier library crate(s). They cannot link higher-tier write/send/admin crates even under `--workspace` builds (avoiding Cargo feature unification hazards).
3. **Strict D20 plugin loose coupling**: Official plugin workspace crates under `crates/plugins/*` may depend ONLY on Layer 0 Foundation crates (`crates/foundation/*`) and minimal Layer 1 shared SDK crates (`noko-tool-kit`, `noko-google-auth`, `noko-oauth`, `noko-acp`). They MUST NEVER depend on `noko` core runtime internals (`crates/core/*`, `crates/services/*`, `crates/app/*`, `crates/desktop/*`), and `noko` core/services NEVER link official external plugin libraries directly (`noko-plugin` executes plugins as subprocesses via `noko-plugin.toml`).
4. **Illegal states unrepresentable**: Model lifecycles, capabilities, error classes, and protocol transitions with algebraic `enum` state machines, typed ID newtypes, and `thiserror` error hierarchies. Avoid stringly-typed maps across domain boundaries where typed structs apply.
5. **Structured async concurrency**: Use `tokio` with explicit `CancellationToken`, `JoinSet`, and typed `watch`/`mpsc`/`broadcast` channels. Never spawn detached orphan tasks or use thread-local re-entrancy hacks.
6. **No ambient global state**: Inject clocks (`Clock`), environment readers, filesystem roots (`fsafe::Root`), HTTP clients (`httpx::Client`), and process runners (`procrun::Runner`) from composition roots (`bins/*`). `noko-archtest` forbids ambient `std::env` reads outside composition roots.
7. **File size and safety discipline**: Keep every Rust source file below 1000 lines (split by responsibility). Workspace `[workspace.lints.rust]` sets `unsafe_code = "forbid"`, inherited via `[lints] workspace = true` by all regular crates (Rust rejects local `#[allow(unsafe_code)]` under `forbid` with `E0453`). Only the five audited OS/FFI bridge crates—`noko-fsafe`, `noko-flock`, `noko-procrun`, `noko-plugin-apple` (`#[cfg(target_os = "macos")]` only), and `noko-desktop` (`#[cfg(target_os = "macos")]` only)—override `[lints.rust]` to `unsafe_code = "deny"` at the crate manifest boundary so narrow, item-scoped `#[allow(unsafe_code)]` blocks with `// SAFETY:` comments can compile. Crate-level `#![allow(unsafe_code)]` is forbidden everywhere and enforced by `noko-archtest`.
8. **Thin binaries**: Every `bins/<name>/src/main.rs` performs only process entry, runtime bootstrapping, and delegation to its library crate.

### 1.3 Non-Goals (Explicitly Excluded)

| Item | Reason |
|------|--------|
| `kaiba` and `monja` integrations (`kaiba/*` plugins, `kaiba instance`, `graphql note-document`, `/note` SPA namespace) | Excluded by owner ruling (`D1`-`D13`). Generic run-preparation and instance env/cwd logic is retained. |
| Legacy C shims (`CRielaPrivateWorker`, `CRielaPublicWeb`, `CRielaSQLite3`, `CRielaXML2`, `GatewayProcessNative`) | Replaced by safe Rust / `rustix` POSIX wrappers, bundled `rusqlite`, Rust SSRF-guarded HTTP transport, and `quick-xml`/`feed-rs`. |
| Tauri shell, Wails shell, SolidJS WebView desktop embedding | Replaced by native `gpui` desktop app (`noko-app`, `D17`). Headless `noko serve` still provides HTTP/GraphQL + passkey web access. |
| Swift/Go byte-for-byte quirk emulation (`swiftjson`, `codable` debugDescription, `swiftstring` Indic quirks, Go `internal/` layout, hand-rolled CLI quirk mimicry) | Superseded by Rust-idiomatic parity (`D15`, `D19`). Standard `serde_json`, `clap`, and `unicode-segmentation` govern. |
| Legacy standalone worker binary and custom RPC/ABI protocols (`dlopen` bundles) | Replaced by `herdr`-style `noko-plugin.toml` manifests and direct subprocess execution (`D14`, `D20`). |
| Apple tools as built-in `noko` workflow plugins | Excluded by `D16`: `noko-apple` and `noko-apple-reader` are standalone macOS CLI tools only. |
| Unexecutable stub GraphQL root fields (17 dead upstream fields) | Omitted from `async-graphql` schema; every exposed GraphQL field has a real resolver (`D15`). |
| Deprecated tool alias binaries (`google-documents`, `google-marketing` reader alias) and `noko gateway` subcommand | Not carried over (`D12`, `D14`, `D15`). |

---

## 2. Repository and Cargo Workspace Layout

```text
.
├── Cargo.toml                      # Workspace manifest, shared deps & lints
├── Cargo.lock                      # Committed lockfile (verified --locked)
├── VERSION                         # Single semantic version for all units
├── mise.toml                       # Toolchain pins (Rust, Lean 4.36.0, nextest, audit)
├── crates/
│   ├── foundation/                 # Layer 0: zero upward workspace dependencies
│   ├── sdk/                        # Layer 1: ACP, shared plugin/CLI kit, Google auth, OAuth
│   ├── ai-agents/                  # Layer 2: Multi-vendor AI agent drivers & ACP server
│   ├── plugins/                    # Layer 3: Loosely-coupled official plugin crates (each with noko-plugin.toml)
│   ├── core/                       # Layer 4: Workflow, session, runner, stores, registry, work
│   ├── services/                   # Layer 5: GraphQL, HTTP server, events, sandbox, noko-plugin, bots, ask
│   ├── app/                        # Layer 6a: Shared host/app support (profiles, control socket, daemon)
│   ├── desktop/                    # Layer 6b: Native GPUI desktop application library
│   └── tooling/                    # Layer 7: Release units, archtest, formal harness, testgate
├── bins/                           # Thin binary entrypoints (one package per installed binary)
│   ├── noko/                       # Main CLI binary
│   ├── noko-app/                   # Native GPUI desktop executable
│   └── noko-<tool>[-<tier>]/       # Independently installable, tier-isolated plugin/standalone CLIs
├── formal/                         # Lean 4.36.0 formal specs & proofs (NokoSpec)
│   ├── lakefile.toml               # -DwarningAsError=true
│   ├── NokoSpec.lean               # Root import manifest
│   ├── NokoSpec/Common/            # Shared formal primitives (AssocMap, Rel, WriteRetry, ...)
│   ├── NokoSpec/Foundation/        # Wave 1 Foundation specs (Fsafe..CliArgs)
│   ├── NokoSpec/Core/              # Workflow, Session, Loop, NodeStallWatchdog, ...
│   ├── NokoSpec/Registry/          # Directory transactions, activation, lockfiles
│   ├── NokoSpec/Services/          # SSRF, Pairing, Bot board/permissions, Ask actions
│   ├── NokoSpec/Plugins/           # Plugin manifest/lifecycle, tier isolation, SigV4, spend safety
│   └── Oracle/                     # JSONL differential oracle executable
├── packaging/
│   ├── homebrew/                   # units.toml manifest + formula/cask templates
│   └── desktop/                    # macOS Info.plist, icons, entitlements, notarization config
├── containers/                     # Container images for sandboxed workflow & plugin execution
├── examples/                       # Conformance workflow bundles (minus kaiba/monja)
├── testdata/                       # Formal differential vectors, fixtures, golden contracts
├── scripts/                        # Release archive builders & formula renderers
├── design-docs/                    # Design specifications (specs/, references/, user-qa/)
└── impl-plans/                     # Phase-ordered implementation plans (active/, completed/)
```

**Phase 0–6 Transitional Root Package & Profile Preservation (`IMPL-00A`)**:

- Root `Cargo.toml` converts to a Cargo workspace (`resolver = "2"`, `[workspace.package]` with `edition = "2024"`, `rust-version = "1.100"`, `license = "MIT"`, `[workspace.lints]`, and centralized `[workspace.dependencies]`) while preserving the fast dev/release build profiles (`[profile.dev]` with `debug = "line-tables-only"` and `split-debuginfo = "unpacked"`, `[profile.dev.package."*"]` with `debug = 0`, and `[profile.release]`).
- Until Phase 7 introduces `bins/noko`, root `Cargo.toml` retains the minimal root placeholder `[package]` (`name = "noko"`, `src/lib.rs`, `src/main.rs`, inheriting `[workspace.package]` and `[lints] workspace = true`) alongside `[workspace]` and includes `"."` plus all active workspace crates in `workspace.default-members`. This preserves compatibility with unmodified `mise.toml` tasks (`cargo build`, `cargo check`, `cargo run`, `cargo clippy --all-targets -- -D warnings`, `cargo nextest run`) as well as `--workspace` invocations. When `bins/noko` lands in Phase 7, the root placeholder `[package]` is retired to a pure virtual workspace.

---

## 3. Layered Crate Graph

```mermaid
flowchart TD
    L0["Layer 0: Foundation (crates/foundation/*)"]
    L1["Layer 1: SDK & Auth (noko-acp, noko-tool-kit, noko-google-auth, noko-oauth)"]
    L2["Layer 2: AI Agents (noko-ai-agents)"]
    L3["Layer 3: Official Plugins (crates/plugins/*, dual plugin + CLI)"]
    L4["Layer 4: Workflow Core & Stores (crates/core/*)"]
    L5["Layer 5: Services, noko-plugin, Bots, Ask, Remotes (crates/services/*)"]
    L6A["Layer 6a: App Host Support (noko-app-core)"]
    L6B["Layer 6b: Native GPUI Desktop (noko-desktop)"]
    BINS["Thin Binaries (bins/noko, bins/noko-app, bins/noko-*)"]
    TOOLING["Layer 7: Tooling (noko-release-units, noko-archtest, noko-formal-harness)"]

    L1 --> L0
    L2 --> L1
    L3 --> L1
    L4 --> L0
    L5 --> L4
    L5 --> L2
    L6A --> L5
    L6B --> L6A
    BINS --> L6B
    BINS --> L6A
    BINS --> L3
    TOOLING -. "verifies" .-> BINS
    TOOLING -. "verifies" .-> L3
    TOOLING -. "verifies" .-> L0
```

Notice the D20 loose-coupling invariant in the graph above: `L3` (`crates/plugins/*`) depends ONLY on `L1`/`L0` (never `L4`/`L5`/`L6`), and `L5` (`noko-plugin` and services) has ZERO compile-time dependency on `L3`—`noko-plugin` invokes plugins as isolated subprocesses through `noko-plugin.toml`.

### 3.1 Layer 0: Foundation Crates (`crates/foundation/*`)

Foundation crates have **zero dependencies** on any Layer 1-6 crate. Inter-foundation dependencies are strictly acyclic and restricted to seven explicit edges enforced by `noko-archtest` (`FoundationDeps`): `noko-kinko -> noko-procrun`, `noko-kinko -> noko-redact`, `noko-sqlitex -> noko-fsafe` (`D41` kernel `O_NOFOLLOW` and `shared_wal` primitives), and `noko-httpx` / `noko-retry` / `noko-procrun` / `noko-routine` -> `noko-clock` (`Clock` trait and `InstantUtc`).

| Crate | Responsibilities | Lean 4 Model |
|-------|------------------|--------------|
| `noko-buildinfo` | Build version from `VERSION`, git commit, target triple, runtime identity (`"rust"`). | N/A (constants) |
| `noko-clock` | Injectable `Clock` trait (`now`, `sleep`, `sleep_until`), `SystemClock`, deterministic `FakeClock`. | N/A (I/O seam) |
| `noko-redact` | Secret registry, byte/string/JSON secret redaction for logs, diagnostics, and handover prompts. | Planned (Core wave) |
| `noko-fsafe` | Symlink/TOCTOU-safe filesystem primitives: fd-pinned `Root`, per-component `openat(O_NOFOLLOW)` walks, exclusive rename (`renameatx_np` / `renameat2`), owner/mode/single-link verification (`OwnerCheck`), private dirs (`0700`) and atomic fsync writes (`0600`), owner-only temp `Container`, lexical path validation, injectable `FaultHooks`, and narrow audited Unix `shared_wal` primitives (`O_NOFOLLOW \| O_CLOEXEC` file open, `F_FULLFSYNC`, byte-range `fcntl` locks, and `SharedMapping` `mmap`/`munmap` for `noko-sqlitex::NoFollowIo` per `D41`). | `Foundation.Fsafe` |
| `noko-flock` | POSIX advisory `flock(2)` locks (`Exclusive`, `Shared`, blocking, `try_lock`, cancellation-aware polling) with RAII `LockGuard` and an injected process-scoped re-entrant `LockRegistry` using explicit `HeldToken` ownership proofs (no thread-local globals). | `Foundation.Flock` |
| `noko-httpx` | Ephemeral HTTP client seam (built directly on a `hyper`/`hyper-util`/`tower` transport observer + `tokio-rustls`/`rustls` using the `ring` crypto backend, not `aws-lc-rs`): no cookie jar, no ambient `std::env` proxy resolution, fail-closed `RefuseRedirects` default, HTTPS-only redirect policies with canonical effective HTTPS authority comparison (`<lowercase-host>:<effective-port>`, bracketed IPv6 literals, omitted HTTPS port normalized to `443`; port-qualified allowlist entries `host:port` match only that exact port and portless entries `host` normalize to `host:443` so no entry authorizes another port) distinguishing `AllowHosts` (requires an explicit normalized authority match—an empty allowlist `AllowHosts([])` refuses all redirects with zero forwarded requests—with fixed `max_redirects = 10` refusing at `hop_count >= 10`, `same_host_only = false`, `keep_credentials_on_same_host = false`, `resend_body = false`) from explicitly configured `FollowRedirects` (an empty host filter imposes no host-list restriction while all other redirect guards still apply: HTTPS-only, no URL userinfo, configurable `max_redirects` defaulting to `10` and refusing whenever `hop_count >= max_redirects`, `same_host_only` when enabled, refusing body-preserving `307`/`308` redirects with `ErrRedirectRefused` and zero forwarded requests when `resend_body == false`, and stripping `Authorization`, `Proxy-Authorization`, `Cookie` plus caller-specified sensitive headers unless `keep_credentials_on_same_host` holds on the exact same effective HTTPS origin `<lowercase-host>:<effective-port>`, so any port change strips sensitive headers), connect-time SSRF IP validator seam, exact bounded body readers, `Retry-After` parser (`RejectAbove` / `ClampAbove`), and a positive-evidence transport dispatch `Tracker` classifying failures into `NotDispatched` (only when cancellation is positively established before transport admission with zero attempts, OR an attached observer positively records a pre-handoff DNS/connect/TLS failure with zero connection hand-over), `Rejected` (response received), or `Unknown` (fail-closed default whenever hand-over occurred or an admitted request lacks positive non-dispatch evidence—including unobserved late cancellation or pooled keep-alive reuse). | `Foundation.Httpx` |
| `noko-retry` | Idempotent-only retry loop with integer millisecond exponential backoff saturating at `2^62` ms (`maxDurationMs`) and optional `max_delay` cap, basis-point deterministic (`d + d * fraction_bps * ((attempt + 1) % 3) / 20000`) and uniform (`d * factor_bps / 10000`) jitter, `Retry-After` capped by `max_delay` (returning `RetryExhausted` rather than clamping whenever positive `max_elapsed` is exceeded by `elapsed + retry_after_delay`), exact `NonRetryable`-before-`MethodNotRetryable` stop-reason precedence, cancellation-aware sleeps, and structured `RetryStats` / `StopReason`. | `Foundation.Retry` |
| `noko-sqlitex` | Embedded SQL storage facade over Turso (`turso = "=0.8.4"` via synchronous `turso::core`, `unsafe_code = "forbid"`, per `D41` and [design-turso-storage.md](design-turso-storage.md), introduced additively under `noko_sqlitex::turso::*` in Wave 0 and promoted to top-level in Wave 5): `OpenMode` (`ReadOnly`, `StrictReadOnly`, `StrictReadOnlyImmutableFallback`, `ImmutableReadOnly`, `ReadWriteCreate`, `ReadWriteExisting`), kernel-level `O_NOFOLLOW \| O_CLOEXEC` enforcement on main DB and `-wal`/`-tshm` sidecars via `NoFollowIo` backed by `noko_fsafe::shared_wal` (`nofollow`, default `true`), `fstat` regular-file checks, atomic `!O_CREAT` for `ReadWriteExisting`, fail-closed read-only modes that never retry writable, deterministic pragma order (`foreign_keys`, WAL verification with `synchronous = NORMAL` for WAL or `FULL` otherwise, cancellation-aware `set_busy_handler` with 25 ms cap), `CancellationToken` wired to `conn.interrupt()` + `conn.set_progress_handler` gated by `HoldGuard` (`P11`), zero-length `SqlValue::Blob(vec![])` binding strictly as `BLOB` (never `NULL`), JSONB feature probe (`D40` removed FTS5; `D41` removes unused generated-column probe), synchronous `Txn` with drop-time rollback, `open_with_io` for safe-Rust `turso::core::IO` adapters (`noko-memory` `BoundIo`), governed experimental feature opt-ins (`multiprocess_wal`, exclusive `enable_vacuum`, scoped `enable_attach`), `LimboError::SchemaUpdated` retry via `maybe_reparse_schema()`, and `PRAGMA user_version` schema-generation admission/migration. **Generation-admission ordering & inode binding**: any generation-aware migration open MUST inspect an existing database's `PRAGMA user_version` via a non-mutating `NoFollowIo` `ReadOnly` preflight, capture its open-fd `(st_dev, st_ino)` identity, refuse `found > target` with `FutureSchemaVersion`, and bind the subsequent writable open to that exact `(st_dev, st_ino)` (failing closed with `FileReplaced` on mismatch) **before** applying WAL creation or persistent PRAGMAs. **`P15` ownership split**: Phase 0B (`noko-sqlitex`) verifies deterministic WAL/pragma behavior and the JSON subtype subquery-boundary regression (`SELECT json_array(d), json_array(json(d)) FROM (SELECT json('{"k":1}') AS d)` confirming unwrapped `["{\"k\":1}"]` vs explicit `json(d)` retagged `[{"k":1}]`), while downstream Phase 4 (`noko-store-sqlite`) owns explicit `json(...)` wrapping at affected domain SQL query sites and full `storediff` integration. | `Common.Rel` (store semantics) |
| `noko-procrun` | Argv-only (never shell) bounded subprocess runner (`[lints.rust] unsafe_code = "deny"`, narrow item-scoped `#[allow(unsafe_code)]` with `// SAFETY:` ONLY for Unix `pre_exec` calling async-signal-safe `setpgid(0, 0)` and `ExtraFiles` descriptor mapping to `fd 3+`): new process group, explicit child env configuration via `tokio::process::Command::{env_clear, env_remove, envs}` with zero ambient `std::env` calls (pure `CommandSpec::resolve_env(&self, parent)`), stdin 16 KiB chunked streaming, per-stream and total output byte caps, line/chunk callbacks, `InstantUtc` deadline (via `noko-clock`) + `CancellationToken`, three termination profiles (`TerminateGroup`, `AwaitOwner`, `KillGroupAlways`), process-tree sweep with kill barrier (`survivors == 0`) and bounded kill-deadline pipe drain (`P5`), inherited `ExtraFiles` (`fd 3+`), and `InteractiveChild` session handle. | N/A (OS seam) |
| `noko-kinko` | Subprocess client for `kinko` secret store (`get`, `set-key`, `set`, `delete`) built on `noko-procrun` (`unsafe_code = "forbid"`): pre-spawn `P7` input guards rejecting invalid keys (empty, leading `-`, NUL, or newline) AND rejecting newline-containing secret values (`\n`/`\r`) on both `KinkoClient::set_key` and `KinkoClient::set` with zero `ProcessRunner` invocations; valid secret values streamed exclusively via `stdin` (never argv); stderr diagnostics scrubbed via `noko-redact`; and version-pinned `kinko 0.1.11` exit-code classification whose exact numeric exit codes in Task 3 planning/tests MUST be traced directly to `kinko 0.1.11` source or existing verified repository/reference fixtures (never fabricated). | N/A (subprocess adapter) |
| `noko-cron` | Six-field cron schedule parser (`second minute hour dom month dow`, `7 -> 0` normalization), shorthand `every` converter (`Ns`/`Nm`/`Nh` divisors), DOM-OR-DOW matching against local wall-clock calendar fields in a selected IANA timezone (`chrono-tz`), and timezone-aware `previous_occurrence(before, zone)` returning the greatest whole-second instant strictly before the cutoff (`t < before`, so integral `T.0` yields at most `T - 1` while fractional `T.5` may yield `T`) whose local wall-clock time in `zone` matches within the calendar-relative 9-year lower bound in `zone` clamping Feb 29 -> Feb 28 (`None` iff no admissible candidate exists; distinct from operational `MAXIMUM_CATCH_UP_SECONDS = 3600`; verified against `America/New_York` DST spring-forward/fall-back and `America/St_Johns` 2010 fall-back `F9`). | `Foundation.Cron` |
| `noko-routine` | Event overlap policy types (`OverlapPolicy`: `Skip`, `CancelRunning`, `Queue`, `Concurrent`), `binding > workflow > default` precedence resolution (validating caps on selected settings, rejecting invalid policy strings and caps `< 1`, ignoring mismatched caps, defaulting `Queue` to `max_queued_runs = Some(1)`), bounded admission/queue/cancel state machine (`complete_one` returning `bool` when promoting a queued run), and `RoutineRecord` domain model (fields matching `command.md` Section 4.10 including optional `bot_id`, using `noko_clock::InstantUtc`; SQLite persistence resides in `noko-store` so model crates remain SQLite-free). | `Foundation.Routine` |
| `noko-cliargs` | Shared flag-grammar scanner primitives matching `Foundation/CliArgs.lean` (`Token::{LongFlag(String), ShortFlag(String), AttachedValue { flag, value }, Terminator, Positional(String)}` preserving 1-token-per-arg length invariant, `--` terminator barrier where trailing tokens are strictly `Positional` and never help/flags, leading-dash `consume_value` guard, `--opt=val` first-`=` splitting), shared `OutputFormat` / `Scope` enums (rejecting `"direct"`), and `--remote` / `--all-remotes` mutual-exclusion validator (rejecting conflicts, empty names, and `"*"`). | `Foundation.CliArgs` |
| `noko-jsengine` | Sandboxed embedded JavaScript boolean filter evaluator behind a `JsFilterEngine` trait (default pure-Rust `boa_engine`, no `boa_engine` types in public API): expression-only wrapper `(function() { return (<expr>); })()` in a fresh isolated `Context` per call with no I/O, timers, or shared globals, strict JS boolean return check (rejecting non-booleans with `JsError::NonBoolean`), expression/variable byte limits, execution instruction/time budgets, and `CancellationToken` interruption (`P4`, `P10`). **Authoritative `P10` regression vectors** (superseding the bare-statement `while(true){}` fixture in `p0-foundation-cron-cliargs.md` §3): runaway interruption MUST be tested with a syntactically valid nonterminating expression such as `(() => { while (true) {} })()` under a small configured execution budget returning `JsError::Interrupted`, while malformed syntax (such as bare `while(true){}` in expression position) is separately asserted to return `JsError::Syntax`. | N/A (runtime engine) |
| `noko-regexpx` | Lookaround and backreference regex wrapper (`fancy-regex`, no `fancy_regex` types in public API) for user-supplied patterns (output schema `pattern`, memory search, schema search) with configurable backtracking limit (default `1_000_000`) and explicit pre-scan rejection of divergent ICU-only constructs (`UnsupportedIcuConstruct`, `P1`). Fixed internal patterns use linear-time `regex`. | N/A (regex engine) |

### 3.2 Layer 1: Protocol and Shared Plugin/CLI SDK Kits (`crates/sdk/*`)

| Crate | Responsibilities |
|-------|------------------|
| `noko-acp` | Agent Client Protocol: JSON-RPC framing, stdio and in-memory channel transports, v1 and v2 schema types, session updates, tool calls, permission requests, agent server and client. |
| `noko-tool-kit` | Minimal shared kit for official plugin and standalone CLI crates: schema catalog, SDL rendering, bounded schema search, document/argv builders, typed response envelopes, catalog-driven GraphQL runtime, and standard CLI invocation helpers. Never depends on `crates/core/*` or `crates/services/*`. |
| `noko-google-auth` | Shared Google credential selection (`explicit > stored > non-revoked legacy`), descriptor-pinned private storage (`FsafePrivateStorage`, `StoredTokenProvider`, `noko-fsafe`), expiry margin refresh logic (`NokoSpec.Common.GoogleTokenSource`), product/role scope matrices (`product::scopes_for`), `invalid_grant` + `invalid_rapt` -> `AUTH_REQUIRED` mapping (`D21-08`), ADC/service-account flows, and in-process RS256 JWT signing (`Rs256Signer` built on workspace-pinned `ring` + `base64` + `zeroize`, zero `openssl` subprocess, `D21-08`/`D21-09`). |
| `noko-oauth` | OAuth2 PKCE generation, ephemeral loopback callback listener, token exchange, and system browser launch helper. |

### 3.3 Layer 2: AI Agents (`crates/ai-agents/*`)

| Crate | Responsibilities |
|-------|------------------|
| `noko-ai-agents` | Multi-vendor AI agent orchestration: vendor enum, typed execution parameters/results, provider routing, in-process ACP server (sessions, streaming bridge, activity events, MCP pass-through), subscription usage, model/pricing catalogs, decision models, transcription, and CLI library for `bins/noko-ai-agents`. |
| Drivers inside `noko-ai-agents` | Behind an async `Executor`/`Session` contract (9 formally specified vendors): `claudecode`, `codex` (runs `codex app-server` over stdio JSON-RPC with isolated private `CODEX_HOME`, file-backed auth staging, destination-bound `.noko-auth.lock`, and fail-closed flag translation), `cursor`, `antigravity` (`agy`), `openai`, `anthropic`, `gemini`, `openrouter`, and `cursorapi`. (`OpenCode` is explicitly out of scope per owner ruling `IMPL02-DESIGN-OPENCODE-SCOPE`; see `design-docs/specs/design-aiagents-acp.md` §8.2 item 8.) |

The workflow runtime embeds `noko-ai-agents` in-process over `noko-acp`'s in-memory transport (no child `noko-ai-agents` binary spawned for agent nodes).

### 3.4 Layer 3: Loosely-Coupled Official Plugins and Standalone CLIs (`crates/plugins/*`)

Per **D20**, all 20 former integration domains (including **Webhooky** and **Anydoc**) are implemented as **official plugins** in loosely-coupled workspace packages under `crates/plugins/<name>/`:

- **Manifest + Dual Execution**: Each official plugin directory contains a declarative `noko-plugin.toml` manifest exposing its `[[actions]]` (and optional `[[events]]`, `[[startup]]`, `[[build]]`) wired to its own compiled `noko-<tool>[-<tier>]` binary. Each `[[actions]]` entry pins a single tier `executable`, declares its explicit `workflow_ids` (canonical `noko/<name>` and supported legacy `riela/<name>` single-token workflow identifiers), and declares minimal `host_scopes` (defaulting to empty `[]`). Thus every official plugin executes **both** as a `noko` plugin (via `noko plugin action`, workflow plugin nodes, or event hooks) **and** as an independently installable standalone CLI binary via Homebrew.
- **Compile-Time Tier Isolation**: Tiered official plugins split into `noko-plugin-<domain>-core`, `...-read`, `...-write` / `-draft` / `-send` / `-deleter` / `-admin` / `-auth` / `-broker`, and a tier-free `-cli` library crate. Each binary crate under `bins/noko-<domain>-<tier>` depends ONLY on `core` + its permitted tier crate(s); `noko-archtest` verifies via `cargo metadata` both strict tier isolation AND D20 loose coupling (zero dependency on `crates/core/*`, `crates/services/*`, `crates/app/*`, `crates/desktop/*`). Workflow arguments, `--variables`, and `-- [args...]` are passed only as inputs to the action's pinned executable and can never select a higher-tier binary.

**Covered Official Plugins (20 dual-mode plugins) + Standalone macOS Apple CLI (`D16`)**:

| Plugin Package (`crates/plugins/<name>`) | Standalone Binaries (`bins/`) | Mode & Special Invariants |
|------------------------------------------|-------------------------------|---------------------------|
| `x` | `noko-x-reader`, `noko-x-writer` | Official plugin + standalone CLI (macOS + Linux); textual GraphQL scanner |
| `gmail` | `noko-gmail-reader`, `-sender`, `-draft`, `-threads`, `-message-box` | Official plugin + standalone CLI (macOS + Linux); `PinStrict` 0700 tokenfile, conservative mutation retry (`outcome_unknown`) |
| `google-service` | `noko-google-service-reader`, `-writer`, `-admin`, `-deleter`, `-auth` | Official plugin + standalone CLI (macOS + Linux) |
| `google-analytics` | `noko-google-analytics-reader`, `-writer`, `-admin` | Official plugin + standalone CLI (macOS + Linux); empty non-GET retry-safe set, single uncounted 401 refresh |
| `google-documents` | `noko-google-docs-reader`, `-writer`, `noko-google-sheet-reader`, `-writer`, `noko-google-drive-reader`, `-writer` | Official plugin + standalone CLI (macOS + Linux); `OUTCOME_UNKNOWN` semantics |
| `google-calendar` | `noko-google-calendar-reader`, `-writer` | Official plugin + standalone CLI (macOS + Linux) |
| `google-marketing` | `noko-google-marketing-reader`, `-writer`, `-deleter`, `-admin` | Official plugin + standalone CLI (macOS + Linux) |
| `google-document-ocr` | `noko-google-document-ocr-reader`, `-writer`, `-deleter`, `noko-google-document-ocr` | Official plugin + standalone CLI (macOS + Linux; `W3-AMEND-01` compile-time tier-isolated plugin binaries + full standalone CLI); in-process RS256 JWT signing (no `openssl` subprocess) |
| `notion` | `noko-notion-reader`, `-writer` | Official plugin + standalone CLI (macOS + Linux; expanded beyond upstream macOS-only) |
| `youtube` | `noko-youtube-reader`, `noko-youtube` | Official plugin + standalone CLI (macOS + Linux; `W3-AMEND-01` compile-time tier-isolated read/collect binary + full standalone CLI; expanded beyond upstream macOS-only) |
| `wrike` | `noko-wrike-reader`, `-writer`, `-admin` | Official plugin + standalone CLI (macOS + Linux) |
| `s3` | `noko-s3` | Official plugin + standalone CLI (macOS + Linux); SigV4 canonicalization formally specified |
| `web` | `noko-web` (`noko-plugin-web-core`, `noko-plugin-web-cli`, `bins/noko-web`) | Official plugin + standalone CLI (macOS + Linux); owns web extraction strategy lifecycle (`config init`, `fetch` with `--learn-if-missing` / `--relearn-on-failure`, `strategy list|show|delete|learn|update`), persistent strategy store (versioned rules and success/failure counters), LLM-assisted strategy learning, and scraping/REST fetch built atop the shared SSRF-guarded `noko-httpx` transport boundary (distinct from Layer 5 `noko-publicweb`) |
| `webhooky` | `noko-webhooky` | Official plugin + standalone CLI (macOS + Linux, `D20`); standalone webhook relay client and `noko-events` inbound JSONL stream producer (owned and supervised by `noko-events` during `noko events serve`) |
| `anydoc` | `noko-anydoc` | Official plugin + standalone CLI (macOS + Linux, `D20`); native Rust document conversion (with `NOKO_ANYDOC_BIN` fallback when configured) |
| `pdf` | `noko-pdf`, `noko-pdf-reader` | Tier-isolated PDF tools; see [PDF plugin design](design-plugin-pdf.md). |
| `resend` | `noko-resend-reader`, `-writer` | Official plugin + standalone CLI (macOS + Linux) |
| `thread` | `noko-thread-reader`, `-writer` | Official plugin + standalone CLI (macOS + Linux) |
| `instagram` | `noko-instagram-reader`, `-writer` | Official plugin + standalone CLI (macOS + Linux) |
| `meta-marketing` | `noko-meta-marketing-reader`, `-writer`, `-deleter`, `-trusted-head-broker` | Official plugin + standalone CLI (macOS + Linux); fail-closed spend safety, terminal 3xx no-redirect mutation transport, broker/writer distinct-UID socket separation |
| `tiktok-business` | `noko-tiktok-business-reader`, `-writer` | Official plugin + standalone CLI (macOS + Linux) |
| `apple` (`noko-plugin-apple`) | `noko-apple`, `noko-apple-reader`; `libexec/NokoAppleNotifier.app` | **Standalone macOS CLI tools ONLY (`D16`)**; `#[cfg(target_os = "macos")]` Swift helper / ObjC bridge; non-macOS stub returns unavailable; **NOT** a built-in `noko` workflow plugin |

### 3.5 Layer 4: Workflow Runtime Core (`crates/core/*`)

| Crate | Responsibilities |
|-------|------------------|
| `noko-workflow` | `workflow.json` typed AST & serde models, raw & semantic validators, `extends` inheritance, requirements, retry policies, branch expression parser/evaluator, input filters (via `noko-jsengine`), fanout dependency-wave planner, workflow instances, dynamic workflow policy, and `StallRecoveryPolicy` resolution (`request > step > node > defaults > built-in`). |
| `noko-history` | Versioned workflow definition history, canonical JSON serialization & SHA-256 digests, diff, restore, undo/redo. |
| `noko-memory` | Structured versioned memory store (schema v9 with transactional `memory_change_log` feed, `memory_store_meta` replacement identity, mixed-root SQLite admission skipping colocated KV/cache DBs, and dependency-inverted `MemoryTextSearcher` port with hydration-time literal re-verification backed by `noko-search` per `D40`), KV store, and TTL/byte-budgeted retrieval cache with protection & reconciliation. |
| `noko-session` | Session & step execution state machines, nested invocation records, input resolver, staged publication & output-schema validation (grapheme-cluster lengths via `unicode-segmentation`), prompt templating, node payload/tool policy, handover synthesis, and the runner-facing adapter contract traits (`NodeAdapter`, optional `FollowUpSender`, `AdapterExecutionInput`, `BackendEvent`, `AdapterResult`, `AdapterEffectOutcome`) so `noko-runner` consumes them in Phase 4 with zero Layer 5 dependency. |
| `noko-store` | Unified SQLite persistence layer over `noko-sqlitex`: `session`, `definition`, `message`, `routine`, `bot`, `ask`, `work`, and `specialist` stores sharing one database and transaction boundary with proved `user_version` migrations. |
| `noko-runner` | Async workflow runner: DAG/loop execution, agent/plugin/command/container/nested/fanout/supervisor orchestration, crash recovery, rerun, git finalization policy, operator cancellation, and **Built-in Node Stall Watchdog & Escalating Recovery (`D18`)**. Depends only on Layer 4 core crates (`noko-workflow`, `noko-session`, `noko-store`, `noko-history`, `noko-memory`) and Layer 0 Foundation; receives concrete `NodeAdapter` / `FollowUpSender` implementations via dependency injection from composition roots (`noko-app-core`, `noko-events`, `bins/noko`, `bins/noko-app`). |
| `noko-loop` | Loop engineering: evidence ledger, gate decisions, recovery lineage, baselines, SARIF findings export, regression checks. |
| `noko-distributed` | Distributed execution: worker registration, outbound worker protocol, controller placement, remote client. |
| `noko-retention` | Retention configuration (`~/.noko/config.json`, `<project>/.noko/config.json`), log & terminal retention planning, and garbage collection. |
| `noko-specialist` | Specialist supervisor store, router, runner, and serve transport. |
| `noko-observe` | Session progress streaming, health verdicts (`active`, `quiet`, `stalled-suspect`, `unknown`), and monitor evaluation. |
| `noko-surface` | Control-surface parity catalog and route classification verifier (zero upward deps). |
| `noko-work` | Work Runtime lifecycle (intents, tasks, attempts, decisions, leases, handovers/takeovers, questions/answers, evidence). Depends on `noko-workflow` / `noko-session` / `noko-store-sqlite`, never the reverse. |
| `noko-dirtxn` | Descriptor-pinned registry/package filesystem adapter (`pinfs`), detached owner-only containers, immutable change-set store, 8-phase crash-safe directory transaction engine (`dirtxn`, 21 fault-injection boundaries, generation journal, audits, preflight, target lock, authenticated `PinnedRecordCleanup`, and staged verification seam). Zero SQL and zero dependency on `noko-retention`, `noko-work`, `noko-registry`, or `noko-pkg`. |
| `noko-registry` | Mutable workflow registry (`PinnedExecutionRoot`), bundles, workflow history, activation, multi-scope workflow/plugin catalog, coordinator/consolidation, revision-guarded service, compact catalog, zero-SQL definitions, routines, and GraphQL provider seams (consuming `noko-dirtxn`). |
| `noko-pkg` | Workflow and plugin package manager (named `noko-pkgmanager` in earlier Wave 6 drafts): manifests (`noko-package.json` / `riela-package.json` + D20 `noko-plugin.toml`), `noko-pkg-sha256-v1` integrity, lockfiles (`noko-lock.json` / `riela-lock.json`), pure-Rust bounded `.nokopkg` / `.rielapkg` archives, registry index/search/refresh, `run`/`temp-run`, GitHub checkout/publish, static pre-install scanner, plugin verification, skill projection, and single-file recoverable `pkgtxn` (strictly one-way `noko-pkg -> noko-registry -> noko-dirtxn`). |

### 3.6 Layer 5: Services, Plugin Runtime, Bots, Ask, and Remotes (`crates/services/*`)

| Crate | Responsibilities |
|-------|------------------|
| `noko-graphql` | `async-graphql` strongly-typed schema and domain executors (`workflow`, `session`, `loop`, `task`, `bot`, `ask`, `model`, `remote`, `events`, `routine`, `plugin`). |
| `noko-server` | `axum` + `tower` HTTP server: `/graphql`, `/api/v1/*`, health/status/overview probes, scoped API keys (`read`, `operate`, `admin`), WebAuthn passkeys (`webauthn-rs`), CSRF enforcement, and optional static web UI assets. |
| `noko-events` | Event contracts, live serve loop with `noko-routine` overlap enforcement, receipts/replays/replies, native event sources (`cron`, `filechange`, `telegram`, `discord`, `slack`, `matrix`), outbound `noko-plugin` `[[events]]` hook dispatch (`NOKO_PLUGIN_EVENT_JSON`), and **inbound plugin source supervision (including `webhooky`)**: for configured `webhooky` sources during `noko events serve`, `noko-events` owns the relay subscription lifecycle, spawns the enabled `webhooky` plugin's declared stream command (`noko-webhooky`) via `noko-plugin`'s bounded `noko-procrun` subprocess runner (restarting cleanly on runtime-environment generation changes and terminating on shutdown), ingests structured JSONL relay records (`{ t, fetched, payload }`) from the subprocess stdout stream (as well as one-shot `noko events emit <source-id>` or authorized plugin event-ingress calls), and owns fetched-record filtering (`record.fetched && !source.include_fetched` dropped), envelope construction with source-scoped deduplication key (`<source_id>:<sha256(canonical_payload, t)>`), `--read-only` / `NOKO_EVENTS_READ_ONLY` suppression (recording dry-run receipts without workflow dispatch), and workflow dispatch via `noko-runner`—preserving full D15 parity with zero Layer 5 compile-time dependency on `crates/plugins/webhooky`. |
| `noko-adapter` | Concrete implementations of `noko-session::{NodeAdapter, FollowUpSender}` injected into `noko-runner` by composition roots: stdio/command/container executors, `noko-plugin` subprocess action executor, in-process `noko-ai-agents` ACP adapter (supporting `FollowUpSender` once a `backend_session_id` is bound), and deterministic mock scenario adapter. |
| `noko-sandbox` | Sandboxed command execution: Seatbelt (macOS), Bubblewrap (Linux), and OCI container runtime (`container` / `docker` / `podman`) with path/env/network policies. |
| `noko-plugin` | **`herdr`-style manifest-and-subprocess plugin runtime (`D20`)**: parses and validates declarative `noko-plugin.toml` manifests (`id`, `name`, `version`, `min_noko_version`, `description`, `platforms`, `[[build]]`, `[[actions]]` with pinned `executable`, `workflow_ids`, and `host_scopes`, `[[events]]`, `[[startup]]`); manages plugin lifecycle (`install`, `uninstall`, `update`, `link`, `unlink`, `enable`, `disable`, `list`, `config-dir`, `action`, `log`) with owner-only `noko-fsafe` storage; performs deterministic single-token workflow resolution mapping `noko/<name>` and supported legacy `riela/<name>` identifiers to a unique `(plugin_id, manifest_action, pinned_tier_executable)` triple (for example, both `noko/gmail-read` and legacy `riela/gmail-gateway-read` resolve to `(plugin_id = "gmail", action = "read", executable = "noko-gmail-reader")`; excluded Apple identifiers per `D16`, missing/disabled plugins, or ambiguous bindings fail closed before spawning, and workflow arguments can never select a higher tier); invokes plugin commands as bounded `noko-procrun` / `noko-sandbox` subprocesses with plugin root cwd and injected `NOKO_BIN_PATH`, plugin-scoped `NOKO_SOCKET_PATH`/`NOKO_API_URL`, per-invocation `NOKO_PLUGIN_AUTH_TOKEN`, `NOKO_PLUGIN_ID`, `NOKO_PLUGIN_ROOT`, `NOKO_PLUGIN_CONFIG_DIR`, `NOKO_PLUGIN_STATE_DIR`, and `NOKO_PLUGIN_EVENT_JSON` environment variables; hosts lightweight built-in core/data and workflow-ops actions. Zero custom plugin RPC/ABI and zero compile-time dependency on Layer 3 `crates/plugins/*`. |
| `noko-publicweb` | Low-level public web transport & RSS/Atom feed parsing built on `noko-httpx`'s connect-time SSRF IP guard (rejecting loopback, RFC1918, link-local, ULA, CGNAT, multicast, unspecified addresses across redirects). Does not own `noko-web`'s strategy learning or persistent strategy store (which reside in Layer 3 `crates/plugins/web`). |
| `noko-hook` | Vendor CLI hook ingestion (`codex`, `claude`, `cursor`) and recording. |
| `noko-telemetry` | OpenTelemetry OTLP traces, metrics, and logs exporter (`NOKO_OTEL_*`). |
| `noko-bot` | Bot records, run links, activity journal & reducer, board projector (`Needs you`, `In progress`, `Waiting`, `Planned`, `Closed`), permission request waiting/timeout (5 min default), Markdown memory codec (`bot-<id>`), scheduled jobs (`memory-upkeep`, read-only `look-around`), and suggestions. |
| `noko-modelcatalog` | Merged catalog of bundled models, provider-reported models, and user custom models; passive provider credential/health refresh. |
| `noko-pairing` | Pairing code minting (10-minute TTL, single-use bearer secret, never logged), HTTPS / private-IP address validation, server identity verification, and grant revocation. |
| `noko-remote` | Remote server registry, owner-only credential storage (`noko-fsafe`), client transport, and `--remote` / `--all-remotes` fanout provider. |
| `noko-ask` | Conversational **Ask Noko** engine: read-only tool suite, proposed actions (`stopSession`, `rerunSession`, `answerBotRequest`, `setBotPaused`, `applyWorkflow`) with 24h expiry and confirm-time re-validation, stdio MCP tool server (`noko ask tool-server`), host-run rounds transport fallback, and per-conversation/per-turn budgets (50 turns, 400 tool calls, 200 messages; 24 tool calls / 10 min per turn; 16 KiB tool output cap). |
| `noko-search` | Sole embedded pure-Rust full-text search engine (`tantivy =0.27.0`, `D40`): authorization-aware topic/class facet retrieval with CJK bigram analysis and personalized PageRank over tasks and knowledge (`SearchScope::All` restricted to `item | note`), source-qualified exact-substring `raw_trigrams` retrieval serving `noko-memory` via `MemoryTextSearcher`, generation-directory (`gen-<N>-<nonce>/`) crash-safe and concurrency-safe incremental `index` and full `reindex` serialized under `sync.lock -> lifecycle.lock -> reader.lock` with child-tree and parent-directory fsync before atomic `sync.sqlite` cutover (`watermark_never_exceeds_durable_index_commit`), and read-only `status` inspection ([design-search-tantivy.md](design-search-tantivy.md)). |

### 3.7 Layer 6: App Host and Native GPUI Desktop (`crates/app/*`, `crates/desktop/*`)

#### `noko-app-core` (`crates/app/noko-app-core`)

Shared host-layer services used by both `bins/noko` (when communicating with a resident host) and `bins/noko-app`:

- Profile and settings management (`~/.noko/nokoapp`, optional read fallback to `~/.riela/rielaapp`).
- **Separated Operator Control Socket vs. Plugin-Scoped Host Authorization (`D1`-`D13`, `D20`)**:
  - **Owner operator socket (`~/.noko/nokoapp/control.sock`, `0700` dir, `0600` socket)**: Serves full operator CLI commands (`instance reload|cancel|run`, `environment status|reload`, plugin lifecycle management) authenticated by an operator-only session secret stored in a `0600` host credential file that is **never** injected into plugin environments and is excluded from `noko-sandbox` plugin read paths. `control.sock` is **never** exported as `NOKO_SOCKET_PATH` to plugin subprocesses.
  - **Plugin-scoped local socket (`plugin-api.sock`, exported as `NOKO_SOCKET_PATH`) and HTTP endpoint (`NOKO_API_URL`)**: Every plugin subprocess (`[[actions]]`, `[[events]]`, `[[startup]]`) receives a short-lived, cryptographically random, per-invocation bearer token via `NOKO_PLUGIN_AUTH_TOKEN` (scrubbed by `noko-redact`, revoked immediately upon subprocess exit/timeout). The host binds each token in memory to a trusted invocation context `(invocation_id, plugin_id, action_or_hook, workflow_session_id?, granted_host_scopes)`, where `granted_host_scopes = manifest.host_scopes ∩ caller_policy_ceiling` (defaulting to empty `[]`). Every request over **both** `NOKO_SOCKET_PATH` (HTTP-over-Unix-socket) and `NOKO_API_URL` MUST authenticate with `Authorization: Bearer <NOKO_PLUGIN_AUTH_TOKEN>` and is authorized strictly against the bound `(plugin_id, granted_host_scopes)`. Unrelated owner management operations (`instance cancel`, `instance reload`, `environment reload`, managing other plugins, `auth`, `remote`, `serve pairing`) are never exposed on the plugin-scoped socket and are unconditionally denied (`403 Forbidden`) for all plugin tokens on both transports.
- Daemon lifecycle supervision (including plugin `[[startup]]` commands), workflow/package importer, instance reload/cancel orchestration, and host state machine.

#### `noko-desktop` (`crates/desktop/noko-desktop`, executable `bins/noko-app`)

`noko-app` is a single native GPU-accelerated Rust application built on **GPUI** (`D17`, `D19`), replacing both the legacy Swift menu-bar host and Wails/Tauri WebView shells:

```mermaid
flowchart LR
    subgraph GPUI["GPUI Main Thread (60/120fps Render Loop)"]
        SHELL["WorkspaceShell (Sidebar, Command Palette, Status Bar)"]
        VIEWS["Domain Views: Workflows | Sessions+Watchdog | Bot Board | Ask Noko | Tasks/Routines | Plugins | Remotes/Settings"]
        ENTITIES["Reactive GPUI Entities (EventEmitter + cx.observe)"]
    end

    subgraph TOKIO["Dedicated Tokio Runtime (Background I/O & Execution)"]
        HOST["noko-app-core (Control Socket, Daemons, Profiles)"]
        RUNNER["noko-runner + Node Stall Watchdog"]
        PLUGINS["noko-plugin (noko-plugin.toml Subprocess Actions & Events)"]
        SRV["Optional Embedded noko-server (axum HTTP/GraphQL + Passkeys)"]
        REM["noko-remote (Paired Server Clients)"]
    end

    SHELL --> VIEWS
    VIEWS --> ENTITIES
    ENTITIES <-- "Typed async_channel / watch streams" --> HOST
    ENTITIES <-- "Live Event Streams" --> RUNNER
    ENTITIES <-- "Plugin Status & Logs" --> PLUGINS
    ENTITIES <-- "Remote Queries & Mutations" --> REM
    HOST --> SRV
```

- **UI/Runtime Isolation**: All SQLite queries, workflow executions, plugin subprocesses, ACP agent streams, event loops, and remote HTTP calls execute on a dedicated `tokio` runtime owned by `noko-app`. GPUI `Entity` stores subscribe to typed `watch` / `mpsc` event streams via `cx.spawn` and update views reactively with `cx.notify()`. No blocking I/O occurs on the GPUI render thread.
- **In-Process Service Hosting**: `noko-app` embeds `noko-app-core` and (when `--start-web-server` or server profile is enabled) `noko-server` in the same process—eliminating child WebView IPC completely.
- **Core GPUI Views**:
  1. **Workflows & Registry**: searchable workflow catalog, DAG/step inspector, typed variable & instance launcher, version history/diff/restore.
  2. **Sessions & Watchdog Monitor**: live streaming step output, nested child-session tree, stall-watchdog state indicators (`active`, `quiet`, `nudge_sent`, `handover_restart`, `stalled`), cancel/rerun/handover controls.
  3. **Bots Board & Activity**: 5-lane board (`Needs you`, `In progress`, `Waiting`, `Planned`, `Closed`), interactive permission approval/decline cards, live activity feed, Markdown bot memory editor with diff & undo, job runs & suggestions.
  4. **Ask Noko**: streaming Q&A drawer/panel with inline tool-call traces, linked entity chips, and confirm/dismiss action cards.
  5. **Tasks, Events & Routines**: Work Runtime tasks/decisions/handovers, cron routines & overlap status, event receipts/replays.
  6. **Plugins Manager (`D20`)**: installed/linked plugins list, enable/disable toggles, action runner, config-dir shortcut, and live plugin logs.
  7. **Models, Providers, Remotes & Storage**: provider health/credentials, model catalog, pairing code minting & remote switching, retention & storage compaction status.
- **macOS Native Shell (`#[cfg(target_os = "macos")]`)**: Menu bar / tray status item, login-item toggle, native desktop notifications, system browser launch for WebAuthn passkey login against paired servers, and signed/notarized `.app` bundle (`com.tacogips.noko.app`). Linux builds compile natively with GPUI's Linux backend (Wayland/X11 + Vulkan/Blade) with clean platform adapters.

### 3.8 Layer 7: Release, Verification, and Conformance Tooling (`crates/tooling/*`)

Tooling crates are workspace dev/build utilities never linked into any installed end-user binary:

| Crate | Responsibilities |
|-------|------------------|
| `noko-release-units` | Parses and validates `packaging/homebrew/units.toml` and official `noko-plugin.toml` manifests, renders Homebrew formulas and the `noko-app` cask, and enforces four explicit relational catalog checks (consistent with **24 units, 59 binaries, 58 formulas, 1 macOS cask** after owner-authorized `W3-AMEND-01` reconciliation): (1) **1-to-many archive-to-binary partition**—every binary crate in `bins/*` belongs to exactly one archive unit in `units.toml` and every declared binary exists in `bins/*` (accepting multi-binary tiered units such as `noko-gmail` with 5 binaries, `noko-google-documents` with 6 binaries, `noko-google-document-ocr` with 4 binaries, and `noko-youtube` with 2 binaries); (2) **1:1 formula/cask correspondence**—every non-cask binary maps 1:1 to a Homebrew formula (58 formulas) and `noko-app` maps 1:1 to the single macOS cask; (3) **official plugin manifest action resolution**—every one of the 20 official workflow plugin packages under `crates/plugins/*` carries a valid `noko-plugin.toml` whose every `[[actions]]`, `[[events]]`, and `[[startup]]` executable resolves to a shipped binary declared in `units.toml` and `bins/*` (rejecting dangling executable references); and (4) **explicit standalone-only unit allowance**—documented standalone-only units (`noko`, `noko-app`, `noko-ai-agents`, and macOS-only `noko-apple` per `D16`) are flagged `standalone_only = true` in `units.toml`, require no workflow `noko-plugin.toml` (and `noko-apple` is rejected if it declares one), and match `design-docs/specs/command.md` Section 5. |
| `noko-archtest` | Automated workspace boundary verifier (runs in `cargo nextest`): enforces zero upward imports from `crates/foundation/*`, strict compile-time tier isolation via `cargo metadata` for every tiered binary in `bins/` (enforcing both exact `tier_forbids` rules from `packaging/homebrew/units.toml` and plugin-tier suffix checks scoped strictly to `crates/plugins/*` tier-implementation crates, never misclassifying shared SDK crates such as `noko-google-auth` or shared non-execution plugin auth helper crates such as `noko-plugin-gocr-auth` as higher tiers), **D20 plugin loose coupling** (asserting `crates/plugins/*` never depend on `crates/core/*`, `crates/services/*`, `crates/app/*`, `crates/desktop/*`, or sibling `crates/plugins/<other>/*` packages, and `crates/services/*` never depend on `crates/plugins/*`), zero ambient `std::env` calls outside composition roots, exact `unsafe_code` lint enforcement (`forbid` on all regular crates; `deny` with item-scoped `allow` only on the five audited bridge crates `noko-fsafe`, `noko-flock`, `noko-procrun`, `noko-plugin-apple` macOS-gated, and `noko-desktop` macOS-gated; zero crate-level `#![allow(unsafe_code)]`), and zero `"gateway"` strings in user-facing CLI help and Homebrew formula metadata (`D12`). |
| `noko-formal-harness` | Spawns the Lean 4 JSONL oracle (`formal/Oracle`), runs seeded/property-based differential tests against Rust crates, verifies vector staleness manifests, and executes relational `storediff` assertions against live Turso databases (`D41`). |
| `noko-testgate` | Live-test gate registry (`NOKO_TEST_LIVE_*`), upstream fixture checksum checks, and deterministic fault-injection helpers. |

**`noko-archtest` and `noko-release-units` Incremental-Phase Boundary Rules**:

- **Absent later-phase trees (Phase 0 `IMPL-00A` / `IMPL-00B` baseline)**: During early phases (such as Phase 0 `IMPL-00A` and `IMPL-00B`), rules targeting paths not yet created (`bins/*`, `crates/plugins/*`) pass cleanly on the live workspace while remaining unconditionally enforced against synthetic fixture violations in `noko-archtest` and `noko-release-units` tests. Specifically, in Phase 0B (`IMPL-00B`), `packaging/homebrew/units.toml` was validated live by both `noko-archtest` (`GatewayBan`) and `noko-release-units::validate_manifest` against the `command.md` Section 5 Wave 1 baseline (24 units, 55 binaries, 54 formulas, 1 macOS cask `noko-app`; with Wave 3 `W3-AMEND-01` / `W8-REC-01` +4 tier-binary reconciliation to 59 binaries / 58 formulas activated in Phase 3A `IMPL-03A` below), while `noko-release-units::validate_workspace_catalog` enforces all four strict `W1-DESIGN-11` relational checks over synthetic `bins/` and `crates/plugins/` fixtures until those trees are fully populated.
- **Phase 0B `p0-release-supply-chain` boundary**: `IMPL-00B` delivers **Task 1** (`packaging/homebrew/units.toml` and `crates/tooling/noko-release-units`: manifest loader/validator and formula/cask renderer) **plus Task 2's pure vulnerability triage evaluator contract and unit/selftest tests** inside `crates/tooling/noko-release-units/src/triage.rs` (accepting injected environment slices so `crates/tooling/noko-release-units/src/` makes zero ambient `std::env` calls under `EnvIsolation`). Deferred release/audit infrastructure outside `noko-release-units` (`deny.toml`, `scripts/build-homebrew-release.sh`, `scripts/render-homebrew-formula.sh`, `scripts/audit-gate.sh`, `crates/tooling/noko-formal-harness`, `crates/tooling/noko-testgate`) retains its existing ownership outside `IMPL-00B`, and the Phase 3/9 `W3-AMEND-01`/`W8-REC-01` catalog expansion remained outside `IMPL-00B`. Planning handoff items for `IMPL-00B` MUST carry this exact Task 1 + Task 2 pure-triage scope explicitly before dispatch.
- **Phase 3A `IMPL-03A` incremental validation and `W3-AMEND-01` manifest-binding gate**: Starting in Phase 3A (`IMPL-03A`, owner-authorized `W3-AMEND-01` reconciliation):
  - `packaging/homebrew/units.toml` and `noko-release-units::validate_manifest` enforce the reconciled catalog (**24 units, 59 binaries, 58 formulas, 1 macOS cask `noko-app`**), including `noko-google-document-ocr-{reader,writer,deleter}` + `noko-google-document-ocr`, `noko-youtube-reader` + `noko-youtube`, aligned crate names (`noko-plugin-gcal-write`), and disjoint writer forbids (`noko-google-{docs,sheet,drive}-writer` forbidding `noko-plugin-gdocs-read`).
  - `noko-release-units::validate_workspace_catalog` continues enforcing all four strict `W1-DESIGN-11` relational checks over complete 24-unit synthetic fixtures until all 24 units exist in-tree, while an incremental live check (`validate_present_workspace_catalog`) verifies every **present** `bins/*` package and every **present** `crates/plugins/*/noko-plugin.toml` manifest against `units.toml` (no unmapped `bins/*`, no dangling action/event/startup executables, unique `workflow_ids` across present manifests, and Apple workflow exclusion).
  - **Focused `W3-AMEND-01` manifest-binding assertion**: Because executable-existence checks (`validate_present_workspace_catalog`) and binary dependency-graph checks (`noko-archtest`) independently pass if a restricted workflow action points to an existing full-access binary, `noko-release-units` MUST additionally verify the exact `design-plugins-google-productivity.md` §1.4 workflow-ID-to-executable bindings against the real `crates/plugins/google-document-ocr/noko-plugin.toml` and `crates/plugins/youtube/noko-plugin.toml` manifests: OCR `read` (`noko/google-document-ocr-read`) -> `noko-google-document-ocr-reader`, `write` (`noko/google-document-ocr-write`) -> `noko-google-document-ocr-writer`, `delete` (`noko/google-document-ocr-delete`) -> `noko-google-document-ocr-deleter` (preserving standalone full `noko-google-document-ocr`, never bound by any restricted OCR action); YouTube `read` (`noko/youtube-read`, `riela/youtube-gateway-read`) -> `noko-youtube-reader`, `collect` (`noko/youtube-collect`, `riela/youtube-collect`) -> `noko-youtube-reader`, and explicit `write` (`noko/youtube-write`) -> `noko-youtube`. Automated fixture tests MUST assert that substituting an existing shipped full binary (`noko-google-document-ocr` for OCR `read`/`write`/`delete`, or `noko-youtube` for YouTube `read`/`collect`) fails the check even when all binaries exist with valid dependency graphs.
  - `noko-archtest` enforces `TierIsolation` against `bins/*` using both exact manifest `tier_forbids` from `packaging/homebrew/units.toml` and plugin-tier suffix checks scoped strictly to `crates/plugins/*` tier-implementation crates (`-read`, `-write`, `-draft`, `-send`, `-remove`, `-delete`, `-deleter`, `-admin`, `-broker`, `-outbound`, `-mailbox`, `-ingest`), keeping `crates/sdk/*` (`noko-google-auth`, `noko-oauth`), `crates/foundation/*`, and shared non-execution credential helpers (`noko-plugin-gocr-auth`) tier-neutral. `PluginCoupling` additionally rejects any dependency from `crates/plugins/<plugin_a>/*` to a sibling `crates/plugins/<plugin_b>/*` (`<plugin_a> != <plugin_b>`).
  - Root `Cargo.toml` registers nested plugin subcrates (`crates/plugins/<plugin>/<subcrate>`) and thin binaries (`bins/noko-*`) in `workspace.members` and `workspace.default-members` (via `"crates/plugins/*/*"` and `"bins/*"` with the invariant that every direct subdirectory under `crates/plugins/<plugin>/` is a Cargo package, or explicit member paths) while preserving `[profile.dev]` and `[profile.dev.package."*"]`. Deferred release/audit infrastructure outside `noko-release-units` (`deny.toml`, `scripts/*.sh`, `crates/tooling/noko-formal-harness`, `crates/tooling/noko-testgate`) remains outside `IMPL-03A`.
- **Phase 4B `IMPL-04B` core crate isolation (`CoreIsolation`)**: `noko-archtest` distinguishes `DependencyKind::Normal` edges (tracking direct and transitive dependencies across both workspace and external crates) from `[dev-dependencies]` and enforces `RuleId::CoreIsolation` on both the live workspace and synthetic fixtures, loading the banned storage-crate list (including `noko-store-sqlite`, `noko-sqlitex`, `noko-memory`, `turso`, `turso_core`, and legacy SQLite crates) from `testdata/archtest/storage-isolation-bans.toml` per `D41` so both legacy and Turso isolation bans remain enforced with zero legacy driver literals in `crates/` or `src/`: (1) `noko-runner` normal dependency closure contains zero banned storage crates or `noko-bot` (allowing `noko-store-sqlite` and `noko-memory` exclusively in `[dev-dependencies]` for external `crates/core/noko-runner/tests/` E1 harnesses); (2) `noko-observe` normal dependency closure contains zero banned storage crates other than `noko-memory`; and (3) `noko-surface` has an empty production (`DependencyKind::Normal`) dependency graph (zero workspace `noko-*` and zero external crates). `noko-archtest` fixtures MUST assert that `noko-surface` -> external crate (e.g., `serde_json`) and direct or transitive `noko-runner`/`noko-observe` -> banned storage crates each fail `RuleId::CoreIsolation`, while a `noko-runner` `[dev-dependencies]`-only edge to `noko-store-sqlite`/`noko-memory` passes.
- **Intra-foundation dependency allowlist (Rule 1)**: `crates/foundation/*` may never depend on any non-foundation workspace crate and may only carry the seven acyclic intra-foundation edges (`noko-kinko -> noko-procrun`, `noko-kinko -> noko-redact`, `noko-sqlitex -> noko-fsafe`, and `noko-httpx` / `noko-retry` / `noko-procrun` / `noko-routine` -> `noko-clock`).
- **`unsafe_code` allowlist (Rule 4)**: Every regular workspace crate (including the transitional root package) must inherit `unsafe_code = "forbid"`; only the five audited bridge crates (`noko-fsafe`, `noko-flock`, `noko-procrun`, `noko-plugin-apple`, `noko-desktop`) may override to `unsafe_code = "deny"` (or remain on `"forbid"` when safe wrappers suffice). Crate-level `#![allow(unsafe_code)]`, `"allow"`, and `"warn"` are forbidden everywhere.
- **Ambient `std::env` scan scope (Rule 5) & comment/literal awareness (Rules 4–5)**: Scans runtime library source trees under `crates/**/src/**/*.rs` as well as the retained transitional root runtime library (`src/lib.rs` and any root library modules under `src/`, excluding the binary entrypoint `src/main.rs`) for ambient environment reads/writes (`std::env::var`, `std::env::var_os`, `std::env::vars`, `std::env::vars_os`, `std::env::set_var`), while preserving exclusions for compile-time `build.rs` scripts (such as `noko-buildinfo/build.rs`), integration `tests/`, and explicitly designated composition-root/env-adapter modules. Source scanners for Rules 4 and 5 ignore Rust comments and string literals so they inspect actual code/attribute tokens without false positives on rule pattern strings or wholesale exemptions for `noko-archtest/src/`.
- **File length limit (Rule 7)**: Enforces strictly `< 1000` lines on every Rust source file across `crates/`, `bins/`, and the retained transitional root package sources (`src/lib.rs`, `src/main.rs`, and any modules under `src/`).

---

## 4. Built-in Node Stall Watchdog and Escalating Recovery (D18)

Carried forward as a first-class runner subsystem in `noko-runner` and formally specified in `formal/NokoSpec/Core/NodeStallWatchdog.lean`:

### 4.1 Policy Configuration and Validation

`StallRecoveryPolicy` is configurable at four levels with strict field-level precedence:
`run request override > step.stallRecovery > node.stallRecovery > workflow.defaults.stallRecovery > built-in defaults`.

| Field | Default | Bounds | Meaning |
|-------|---------|--------|---------|
| `enabled` | `false` | bool | Opt-in per workflow/node/step or CLI override. |
| `check_interval_seconds` | `30` | `>= 5` | Periodic watchdog poll interval. |
| `stall_threshold_seconds` | `180` | `>= 5` and resolved `>= check_interval_seconds` | Idle duration without progress before declaring stall. |
| `nudge_grace_seconds` | `90` | `>= 1` | Grace window after a delivered nudge before escalating. |
| `strategy` | `Nudge` | `Nudge \| Rerun` | Follow-up nudge on conversational adapters (falls back to `Rerun` if unsupported) or immediate rerun. |
| `nudge_prompt` | `"continue"` | non-empty trimmed string | Message delivered via `FollowUpSender`. |
| `max_nudges` | `2` | `>= 0` | Consecutive nudges without progress before handover restart. |
| `max_handover_restarts` | `2` | `>= 0` | Shared cap across `Rerun` and `HandoverRestart` attempts before terminal `FailureKind::Stalled`. |
| `handover_prompt_template` | built-in | valid template syntax | Optional custom handover restart template. |

Validation is split across three boundaries: field-local checks at raw/typed workflow decode, resolved cross-field `stall_threshold_seconds >= check_interval_seconds` checks per materialized step during semantic validation, and preflight validation of run-request overrides before any session store mutation.

### 4.2 Ordered Decision Rules, Send-Failure Exit, and Durable Resume Invariants

Escalation is governed by a single total, ordered pure decision function `decide_stall_action(cfg, state)` (eliminating guard overlap across zero caps and unavailable targets):

1. **Disabled**: If `!cfg.enabled` -> `ActionNone`.
2. **Post-nudge cycle (`consecutive_nudges > 0`)**:
   1. If `progress_since_last_nudge` -> `ActionResetNudges` (resets `consecutive_nudges = 0`).
   2. Else if `idle_since_last_nudge_seconds < cfg.nudge_grace_seconds` -> `ActionNone`.
   3. Else if `cfg.strategy == Nudge && supports_follow_up && consecutive_nudges < cfg.max_nudges` -> `ActionNudge`.
   4. Else if `handover_restarts < cfg.max_handover_restarts` -> `ActionHandoverRestart`.
   5. Else -> `ActionFailStalled`.
3. **First-stall cycle (`consecutive_nudges == 0`)**:
   1. If `idle_seconds < cfg.stall_threshold_seconds` -> `ActionNone`.
   2. Else if `cfg.strategy == Nudge && supports_follow_up && cfg.max_nudges > 0` -> `ActionNudge` (evaluated before `max_handover_restarts`, so an eligible nudge still runs even when `max_handover_restarts == 0`).
   3. Else if `handover_restarts < cfg.max_handover_restarts` -> `ActionRerun` (deterministic path when `strategy == Rerun`, `!supports_follow_up`, or `max_nudges == 0`).
   4. Else -> `ActionFailStalled`.

```mermaid
stateDiagram-v2
    [*] --> Running
    Running --> Running: progress observed (reset idle timer & nudge count)
    Running --> NudgeSent: first stall & eligible nudge (strategy==Nudge, bound target, max_nudges>0)
    Running --> RerunAttempt: first stall & nudge ineligible & restarts < max_handover_restarts
    Running --> FailedStalled: first stall & nudge ineligible & restarts >= max_handover_restarts

    NudgeSent --> Running: progress observed during delivery or within nudge_grace_seconds (nudges=0)
    NudgeSent --> NudgeSent: grace elapsed, no progress, bound target & nudges < max_nudges
    NudgeSent --> HandoverRestart: grace elapsed (nudges >= max_nudges) or send failed after >=1 prior nudge, & restarts < max_handover_restarts
    NudgeSent --> RerunAttempt: send failed with 0 prior nudges (exits nudge path) & restarts < max_handover_restarts
    NudgeSent --> FailedStalled: recovery needed & restarts >= max_handover_restarts

    RerunAttempt --> Running: old attempt stopped & durably settled; fresh attempt started (nudges=0, restarts++)
    HandoverRestart --> Running: old attempt stopped & durably settled; fresh session with redacted handover prompt (nudges=0, restarts++)
    FailedStalled --> [*]
```

Key invariants enforced in both `noko-runner` and `formal/NokoSpec/Core/NodeStallWatchdog.lean`:

1. **Strict arbitration precedence**: Parent run cancellation (`CancellationToken`) > supervisor step/attempt deadline > normal attempt completion > watchdog recovery claim (including send-failure fallback).
2. **Pre-send progress baseline**: Progress sequence (`last_backend_event_seq` + optional `workspace_fingerprint`) is snapshotted *before* invoking `noko_session::FollowUpSender::send_follow_up` and preserved unchanged when delivery returns `Ok(())`, so progress emitted during delivery or within `nudge_grace_seconds` resets `consecutive_nudges` to `0`.
3. **Bound target, delivery timeout, and send-failure nudge exit**: `FollowUpSender` is only eligible (`supports_follow_up = true`) once the active attempt has emitted a non-empty `backend_session_id`, and every delivery call is bounded by `min(check_interval_seconds, nudge_grace_seconds)` under the injected `Clock`. Only a delivered `Ok(())` increments `consecutive_nudges` and emits `stall_nudge_sent`. On any send error or delivery-only timeout (after verifying arbitration precedence): `consecutive_nudges` is NOT incremented, `stall_nudge_sent` is NOT emitted, `supports_follow_up` is latched to `false` for the remainder of the attempt (exiting the nudge path so a failing target is never nudged again), and recovery routes immediately to `ActionFailStalled` (if `handover_restarts >= max_handover_restarts`), else `ActionHandoverRestart` (if `consecutive_nudges > 0`), else `ActionRerun` (if `consecutive_nudges == 0`).
4. **No concurrent replacement, durable settlement, and both crash/resume boundaries**: Before launching any replacement attempt, the prior attempt task is cancelled and awaited to full exit, then durably settled as non-terminal `ExecutionFailed` (`FailureKind::Stalled`, `keeps_session_running = true`, folding `recent_backend_events` and `streamed_response_text`) with canonical recovery marker `stall_recovery:rerun:restart=<k>` or `stall_recovery:handover:restart=<k>:nudges=<n>`. Each replacement execution persists `input_snapshot.stall_recovery = { action, restart_index: k, previous_execution_id }` linking it to the settled attempt. On resume of `step.id`, `handover_restarts` initializes to `charged_count` (the count of trailing settled `ExecutionFailed` + `FailureKind::Stalled` + `stall_recovery:*` executions for `step.id`, stopping at any completed execution or other step), and resume follows strict ordered reconstruction without double-charging:
   - *(1) Staged publication replay*: replay pending staged publication on `ExecutionRunning` with accepted output.
   - *(2) Pre-record crash (pending replacement)*: trailing execution is settled `stall_recovery:(handover|rerun):restart=<k>...` with no replacement row after it -> reconstruct the redacted handover prompt (for `handover`, forcing `SessionMode::New`) or standard prompt (for `rerun`), record the replacement row carrying `input_snapshot.stall_recovery`, emit the recovery event, and dispatch under `handover_restarts = charged_count`.
   - *(3) Post-record, pre-acceptance crash (recorded handover orphan)*: trailing execution is unaccepted `ExecutionRunning` whose `input_snapshot.stall_recovery` specifies `action == "handover"` and a `previous_execution_id` resolving to the settled `stall_recovery:handover:restart=<k>:nudges=<n>` row -> reconstruct the redacted handover prompt from that settled execution via `noko-redact`, force `SessionMode::New`, carry forward the exact `input_snapshot.stall_recovery` linkage onto the resumed row (preventing fallback to `SessionMode::Reuse`), and dispatch under `handover_restarts = charged_count`.
   - *(4) Ordinary orphan or normal dispatch*: proceed under `handover_restarts = charged_count`.
5. **Observability events**: Emits five typed runner events: `stall_detected`, `stall_nudge_sent`, `stall_rerun_triggered`, `stall_handover_restart`, and `stall_exhausted`.

---

## 5. Compatibility, Naming, and Security Boundaries

### 5.1 Naming and Legacy Fallback Policy (D12, D14, D15, D20)

| Surface | `noko` Standard | Legacy Fallback / Interop |
|---------|-----------------|---------------------------|
| Binaries & Homebrew formulas | `noko`, `noko-<tool>[-<tier>]`, cask `noko-app` | None; existing tap formulas for other tools stay untouched. |
| User/project directories | `~/.noko`, `<project>/.noko`, `${XDG_STATE_HOME:-~/.local/state}/noko/credentials` | Read-only fallback to existing `~/.riela` / `.riela` where explicitly documented in `command.md`. |
| Environment variables | `NOKO_*` (including `NOKO_BIN_PATH`, `NOKO_SOCKET_PATH`/`NOKO_API_URL`, `NOKO_PLUGIN_*`) | Centralized fallback to `RIELA_*` in owning crate env adapter (`command.md` section 6). |
| Plugin IDs & manifests | `noko/<name>` (no `-gateway` segment), declarative `noko-plugin.toml` | Accepts legacy `riela/<name>` identifiers in workflow files. |
| Workflow package files | `noko-package.json`, `noko-lock.json`, `.nokopkg` | Also reads `riela-package.json`, `riela-lock.json`, and `.rielapkg` archives. |
| External tool credentials & config paths | Retain upstream external config dirs and credential env vars (e.g., `NOTION_API_KEY`, `GMAIL_GATEWAY_CONFIG`, `WRIKE_GATEWAY_*`) so existing credentials work immediately | Never surfaced as user-facing `"gateway"` prose in CLI help, error text, or Homebrew descriptions (`D12`). |
| Wire/pairing interoperability | Pairing wire format, `read`/`operate`/`admin` scopes, HTTP/GraphQL contracts | Pairing supports `noko` <-> `riela` interoperability where wire contracts match. |

### 5.2 Security Invariants (D1-D13, D19, D20)

| Boundary | Enforcement Mechanism |
|----------|----------------------|
| Secret non-leakage | `noko-redact` scrubs logs, error diagnostics, handover prompts, and hook captures; pairing codes are single-use bearer secrets with 10-min TTL and never logged. |
| Fail-closed HTTP & write retry | `noko-httpx` disables cookies and refuses redirects by default; `AllowHosts` enforces HTTPS, rejects URL userinfo, strips auth/cookie headers, and refuses body-preserving `307`/`308` redirects with zero forwarded requests (`resend_body == false`); `Outcome::NotDispatched` holds only when cancellation is positively established before transport admission (zero transport attempts, even without an observer) or an attached transport observer positively records a pre-handoff DNS/connect/TLS failure with zero connection hand-over, while any hand-over, unobserved post-admission cancellation, or ambiguous/pooled dispatch classifies as `Outcome::Unknown` and is never retried for writes (`Foundation.Httpx`, `Common.WriteRetry`). |
| Symlink & TOCTOU safety | `noko-fsafe` uses fd-pinned roots and `openat(O_NOFOLLOW)` per component, atomic `0600` temp-file writes with fsync ordering, `0700` private dirs, owner UID + single-hardlink checks, and exclusive rename. |
| Compile-time tier & plugin isolation | Separate binary crates under `bins/` and loosely-coupled plugin crates under `crates/plugins/` verified by `noko-archtest` via `cargo metadata`; lower-tier tools do not compile or link higher-tier code, and plugins never couple to core runtime internals (`D20`). |
| Public-web SSRF guard | `noko-httpx` / `noko-publicweb` validate resolved IP addresses at connect time, rejecting loopback, private, link-local, CGNAT, multicast, and unspecified ranges across redirects. |
| Subprocess & sandbox isolation | `noko-procrun` is argv-only (never invokes a shell), puts children in isolated process groups, enforces output caps and kill barriers; `noko-sandbox` adds Seatbelt / Bubblewrap / container confinement for plugin and command subprocesses. |
| Environment & host-transport authorization | Composition roots build explicit child/plugin environments from an allowlist (plus the documented `NOKO_PLUGIN_*` variables and per-invocation `NOKO_PLUGIN_AUTH_TOKEN`); ambient `std::env` access in library crates is forbidden by `noko-archtest`. Under `D39` ([design-config-db-workflows.md](design-config-db-workflows.md)), storage and runtime paths resolve strictly from the single user config file (`$XDG_CONFIG_HOME/noko/config.toml` or `$HOME/.config/noko/config.toml`, mode `0600`) at the composition root with zero per-command path override CLI flags, zero ad-hoc path env vars, and zero runtime filesystem workflow-directory discovery (`NokoSpec.Foundation.ConfigPaths`, `NokoSpec.Core.WorkflowRegistryDb`). Both `NOKO_SOCKET_PATH` (dedicated `plugin-api.sock`, never the owner `control.sock`) and `NOKO_API_URL` enforce per-invocation bearer-token authentication bound to `(plugin_id, granted_host_scopes)`, unconditionally denying unrelated owner management (`instance cancel`, `instance reload`, `environment reload`, managing other plugins) while preserving owner CLI operator control (`NokoSpec.Plugins`). |

---

## 6. Distribution and Packaging

- **Single version**: Root `VERSION` file drives workspace crate versions, release tag `vX.Y.Z`, and Homebrew artifacts.
- **Manifest-driven packaging**: `packaging/homebrew/units.toml` is the single source of truth for all **24 units**, **59 binaries**, **58 Homebrew formulas**, and **1 macOS cask (`noko-app`)** after owner-authorized `W3-AMEND-01` reconciliation (full table in [command.md](command.md#5-standalone-tool-binaries-official-plugins-and-homebrew-units)).
- **Target matrix**:
  - Pure-Rust units (including `noko`, `noko-notion`, `noko-youtube`, `noko-webhooky`, `noko-anydoc`, and all non-Apple official plugins): `darwin-arm64`, `darwin-x64`, `linux-arm64`, `linux-x64`.
  - macOS-native units (`noko-apple` with `NokoAppleNotifier.app`, and `noko-app` signed/notarized GPUI macOS cask): `darwin-arm64` (with `noko-app` Linux builds available as native GPUI tarballs/packages outside the macOS cask).
- **Supply-chain checks**: Release builds run `--locked`, verify `mise run formal:verify`, `mise run audit` (`cargo audit` + `cargo deny`), and emit `.sha256` checksums per archive.

---

## 7. Phased Implementation and Verification Plan

### 7.1 Binding Global D17 & D21 Production Start Gate

Per `D17` and `D21` ([decisions.md](decisions.md)), **no Rust production implementation (including Phase 0 Rust crates) may begin until** (except as qualified by the scoped owner-authorized phases below):

1. All migration plans, implementation plans, and formal Lean 4 specifications (`formal/NokoSpec/`) covering every domain from `vemna` and `riela` have been authored, adversarially reviewed (`gemini-4-neon` + `gpt-6.2-sol`), and verified cleanly under `cd formal && lake build` (`-DwarningAsError=true`, zero `sorry`/`admit`, substantive domain theorems);
2. A 100% traceability audit covers every capability, command, workflow feature, plugin, and desktop view from both `riela` and `vemna` with zero unintended omissions; and
3. Identified upstream defects in `riela` or `vemna` are explicitly remediated in design/Lean specs and recorded in `design-docs/specs/design-verification-cutover.md` rather than ported.

- **Wave 1 completion** (master design docs, six Phase 0 implementation plans, and seven `NokoSpec.Foundation` Lean 4 modules passing adversarial review and `lake build`) completes the Foundation planning and specification milestone only; passing Wave 1 alone **does not** authorize Phase 0 Rust production code while later-domain migration plans, implementation plans, Lean 4 specifications, or the D21 traceability/cutover audit remain pending.
- **Rust implementation authorization** (outside the scoped owner-authorized phases below) begins only after the full cross-domain planning, Lean 4 specification, and traceability corpus satisfies `D17` and `D21`, at which point Rust crates are implemented in the dependency order below.
- **Scoped owner authorization (`IMPL-00A`, `IMPL-00B`)**: All 8 planning and Lean 4 specification waves (858 theorems across `formal/NokoSpec/`) are merged on `main`, and the project owner has explicitly authorized starting Phase 0 Part A (`IMPL-00A`: `p0-foundation-workspace`, `p0-foundation-fs-flock`, `p0-foundation-http-retry`) and Phase 0 Part B (`IMPL-00B`: `p0-foundation-sqlite-process`, `p0-foundation-cron-cliargs`, Task 1 of `p0-release-supply-chain` — `packaging/homebrew/units.toml` + `crates/tooling/noko-release-units` — plus Task 2's pure triage evaluator contract and unit/selftest tests in `crates/tooling/noko-release-units/src/triage.rs`, and `noko-archtest` boundary alignment). **Gate precedence**: for the enumerated `IMPL-00B` deliverables, this §7.1 scoped owner authorization **explicitly supersedes** the Global D17 / D21 gate wording in `impl-plans/active/p0-foundation-sqlite-process.md`, `impl-plans/active/p0-foundation-cron-cliargs.md`, and `impl-plans/active/p0-release-supply-chain.md`; planning handoff items MUST carry this precedence and exact release slice explicitly before dispatch. Deferred release/verification infrastructure (`deny.toml`, `scripts/*.sh`, `crates/tooling/noko-formal-harness`, `crates/tooling/noko-testgate`) retains its existing ownership outside `IMPL-00B`, and `GATE-0` and `W8-REC-06` remain open and tracked separately (preserving the recorded formal audit baseline in `design-docs/specs/design-verification-cutover.md`) without blocking the accepted `IMPL-00A` or `IMPL-00B` deliverables.
- **Scoped owner authorization (`IMPL-03A`)**: Independently alongside the standing `IMPL-00A` / `IMPL-00B` and Phase 1 SDK authorizations, the project owner has explicitly authorized **Phase 3A (`IMPL-03A`)**: all 10 Google & Productivity official plugins under `crates/plugins/`, their declarative `noko-plugin.toml` manifests, all 36 compile-time tier-isolated standalone/plugin binaries under `bins/`, `W3-AMEND-01` catalog reconciliation to **24 units / 59 binaries / 58 formulas / 1 cask** across `architecture.md`, `command.md`, `packaging/homebrew/units.toml`, and `noko-release-units` (including the `W3-AMEND-01` manifest-binding check in §3.8), `noko-archtest` tier/sibling-plugin alignment, and Layer 1 `noko-google-auth` `Rs256Signer`/`OAuthClient` helpers. **Gate precedence**: for the enumerated `IMPL-03A` deliverables, this §7.1 scoped owner authorization **explicitly supersedes** the Global D17 / D21 pre-implementation gate and pending `W3-AMEND-01` owner-approval blocker notes in `impl-plans/active/p3-plugin-{gmail,ganalytics-gdocs-gcal,gmarketing-gservice,ocr-youtube,notion-wrike}.md`. Deferred release/verification infrastructure (`deny.toml`, `scripts/*.sh`, `crates/tooling/noko-formal-harness`, `crates/tooling/noko-testgate`) retains its existing ownership outside `IMPL-03A`, and `W8-REC-06` remains tracked separately (preserving the recorded formal audit baseline in `design-docs/specs/design-verification-cutover.md`) without blocking `IMPL-03A`.
- **Scoped owner authorization (`IMPL-04A` / `IMPL-04B`)**: The project owner has explicitly authorized Phase 4A (`IMPL-04A`, already landed: `noko-workflow`, `noko-memory`, `noko-session`, `noko-store-sqlite`, `noko-loop`) and **Phase 4B (`IMPL-04B`)**: the remaining 5 Phase 4B core crates under `crates/core/` (`noko-runner` with D18 Node Stall Watchdog and nested/fanout execution, `noko-distributed`, `noko-specialist`, `noko-observe`, `noko-surface`), their root `Cargo.toml` `default-members` and `Cargo.lock` wiring (preserving `[profile.dev]` and `[profile.dev.package."*"]`), minimal backward-compatible additive Phase 4A contract extensions in `noko-session` and `noko-store-sqlite` specified in `design-workflow-runner.md` §2 Rule 6, and `noko-archtest` `CoreIsolation` enforcement. **Gate precedence**: for the enumerated `IMPL-04B` deliverables, this §7.1 scoped owner authorization **explicitly supersedes** the planning-wave deferral wording in `impl-plans/active/{p4-runner-core,p4-node-stall-recovery,p4-runner-nested-fanout,p4-distributed-controller-worker,p4-specialist-surface-observe}.md`; `formal/NokoSpec/`, `AGENTS.md`, `CLAUDE.md`, and `mise.toml` remain unmodified, and later-phase crates remain outside `IMPL-04B`.
- **Scoped owner authorization (`IMPL-05`)**: The project owner has explicitly authorized **Phase 5 Runtime (`IMPL-05`)** implementing all **5 named Layer 4 Cargo packages** under `crates/core/` (`noko-work`, `noko-dirtxn`, Phase 4 independent `noko-retention`, `noko-pkg`, and `noko-registry`) per §3.5 and [design-work-pkg-registry.md](design-work-pkg-registry.md), their root `Cargo.toml` Option A `default-members`, offline-cached `[workspace.dependencies]`, and `Cargo.lock` wiring (preserving `[profile.dev]` and `[profile.dev.package."*"]` without re-adding plugins), one-crate-per-child implementation dispatch, backward-compatible additive safe-Rust extensions in `noko-fsafe` (`StatInfo`, `SyncMode::{StandardFsync, FullBarrier}` using safe `rustix::fs::fsync` / `rustix::fs::fcntl_fullfsync` with **zero new `unsafe` allowances**, and `W6-REC-02` `FsafeOps` methods leaving `FileInfo` untouched), `noko-session` (compatible `outputschema::{grapheme, regex_engine}` primitives only), `noko-store-sqlite` (gen-13 compatibility for `work_attempts`/`work_cancellations`), and `noko-archtest` Phase 4/5 `CoreIsolation` rules. **Gate precedence**: for the enumerated `IMPL-05` deliverables, this §7.1 scoped owner authorization and `IMPL-05-DR-01`..`IMPL-05-DR-06` in `design-work-pkg-registry.md` §10 **explicitly supersede** the Wave 6 planning-gate deferral wording and legacy 4-crate (`noko-pkgmanager` / embedded `dirtxn`) naming in `impl-plans/active/{p5-work-runtime,p5-dirtxn-retention,p5-pkg-registry}.md`; `formal/NokoSpec/`, `AGENTS.md`, `CLAUDE.md`, and `mise.toml` remain unmodified, and Layer 5+ crates remain outside `IMPL-05`.

### 7.2 Execution Phases (After Global D17 & D21 Gate Passes, Subject to Scoped Owner Authorizations in §7.1)

| Phase | Scope | Dependencies |
|-------|-------|--------------|
| **Phase 0: Foundation & Release Scaffold** | Cargo workspace scaffold (`p0-foundation-workspace`), Foundation crates (`fsafe`/`flock`, `httpx`/`retry`, `sqlitex`/`procrun`/`kinko`/`redact`, `cron`/`routine`/`cliargs`/`jsengine`/`regexpx`), and release/supply-chain tooling (`p0-release-supply-chain`), verified against the 7 `NokoSpec.Foundation` Lean 4 modules (`Fsafe`, `Httpx`, `Retry`, `Flock`, `Cron`, `Routine`, `CliArgs`). | Landed (`IMPL-00A`, `IMPL-00B`) |
| **Phase 1: SDK & Auth** | `noko-acp`, `noko-tool-kit`, `noko-google-auth`, `noko-oauth`, verified against their Lean 4 protocol/auth specs. | Landed (`IMPL-01`) |
| **Phase 2: AI Agents** | `crates/ai-agents/noko-ai-agents` (all 9 formally specified vendor drivers including `codex app-server` and `antigravity` `agy`; OpenCode explicitly out of scope per owner ruling `IMPL02-DESIGN-OPENCODE-SCOPE` in `design-aiagents-acp.md` §8.2 item 8) + standalone CLI `bins/noko-ai-agents` (`noko-ai-agents-cli`), explicitly owner-authorized under `IMPL-02` (deterministic verification governs completion; `NOKO_TEST_LIVE_CODEX=1` opt-in for live Codex sign-off). | Phase 1 (landed) |
| **Phase 3: Official Plugins & Standalone CLIs (`crates/plugins/*`)** | All 20 loosely-coupled official plugins (`x`, `gmail`, `google-*`, `notion`, `youtube`, `wrike`, `s3`, `web`, `webhooky`, `anydoc`, `resend`, `thread`, `instagram`, `meta-marketing`, `tiktok-business`, each with `noko-plugin.toml` + standalone `bins/noko-*`) and macOS standalone `noko-apple` (`D16`), verified against `NokoSpec.Plugins` tier-isolation & domain Lean 4 specs. | Phase 1 |
| **Phase 4: Workflow Core & Stores** | `noko-workflow`, `noko-history`, `noko-memory`, `noko-session` (owning runner-facing `NodeAdapter` / `FollowUpSender` traits), `noko-store`, `noko-runner` (with `D18` Node Stall Watchdog verified against `Core/NodeStallWatchdog.lean`), `noko-loop`, `noko-distributed`, `noko-retention`, `noko-specialist`, `noko-observe`, `noko-surface`. | Phase 0 |
| **Phase 5: Work Runtime, DirTxn, Registry & Packages** | `noko-work`, `noko-dirtxn`, `noko-registry`, `noko-pkg` (alongside Phase 4 independent `noko-retention`), verified against Lean 4 WorkRuntime, DirTxnAtomicity, RetentionPolicy, and PkgRegistryResolve specs. | Phase 4 |
| **Phase 6: Services, `noko-plugin`, Bots, Ask & Remotes** | `noko-graphql`, `noko-server`, `noko-events`, `noko-adapter` (concrete `NodeAdapter`/`FollowUpSender` implementations), `noko-sandbox`, `noko-plugin` (`herdr`-style `noko-plugin.toml` manifest & subprocess runtime per `D20`, zero compile-time coupling to Layer 3), `noko-publicweb`, `noko-hook`, `noko-telemetry`, `noko-bot`, `noko-modelcatalog`, `noko-pairing`, `noko-remote`, `noko-ask`. | Phases 2, 4, 5 |
| **Phase 7: Primary CLI (`noko`)** | `noko-app-core`, `bins/noko` (all 35 top-level subcommands including `noko plugin` + composition-root adapter injection), and full CLI/surface tests. | Phases 3, 6 |
| **Phase 8: Native GPUI Desktop (`noko-app`)** | `crates/desktop/noko-desktop`, `bins/noko-app`, all native GPUI views (including Plugins Manager), macOS menu bar & notarized cask packaging, Linux GPUI support. | Phases 6, 7 |
| **Phase 9: Containers, Homebrew & Conformance** | Conformance example workflows, container images, Homebrew formula/cask generation (24 units, 59 binaries, 58 formulas, 1 cask), user docs & skills. | Phases 7, 8 |
| **Phase 10: Completeness & Security Audit** | Final capability parity verification against `design-docs/specs/design-verification-cutover.md`, whole-project security review, formal-oracle verification, and release readiness. | All |

---

## 8. References

- [decisions.md](decisions.md) — Binding owner decisions `D1`-`D21`
- [command.md](command.md) — Complete CLI command tree, `noko plugin` surface, environment variables, and Homebrew units
- [dependencies.md](dependencies.md) — Rust crate selections and supply-chain vulnerability triage policy
- [design-lean-verification.md](design-lean-verification.md) — Lean 4 specification architecture and verification workflow
- [design-bot-drone-orchestration.md](design-bot-drone-orchestration.md) — Future architecture: `noko run` vs. `noko send`, Main Bot / Drone / Topic orchestration, direct output pass-through, and unidirectional Main-to-Sub multi-node delegation
