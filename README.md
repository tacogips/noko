# noko

`noko` is a Rust workspace (`edition = "2024"`, `rust-version = "1.100"`, `VERSION = 0.1.0`) with a `mise`-managed toolchain and formal Lean 4 behavioral specifications under [`formal/NokoSpec/`](formal/NokoSpec/).

## Shipped Workspace (`IMPL-00A`: Phase 0 Foundation Part A)

The root [`Cargo.toml`](Cargo.toml) configures the Phase 0 workspace (preserving fast development and release profiles alongside the transitional root `noko` package until Phase 7 CLI crates land) and ships eight crates:

| Crate | Path | Lint Boundary | Summary |
|---|---|---|---|
| `noko-buildinfo` | `crates/foundation/noko-buildinfo` | `unsafe_code = "forbid"` | Compile-time build metadata (`BuildInfo`, `build_info()`, `format_version()`) reading root `VERSION` with graceful tarball fallback when `.git` is absent. |
| `noko-clock` | `crates/foundation/noko-clock` | `unsafe_code = "forbid"` | `InstantUtc`, `Clock`, `SystemClock`, and deterministic `FakeClock` for testable time and sleep scheduling. |
| `noko-redact` | `crates/foundation/noko-redact` | `unsafe_code = "forbid"` | Longest-first literal string/raw-byte secret redaction, case/separator-normalized recursive JSON redaction, and non-leaking `Debug`. |
| `noko-fsafe` | `crates/foundation/noko-fsafe` | `unsafe_code = "deny"` (audited bridge) | Symlink- and TOCTOU-safe fd-pinned filesystem primitives (`Root`, atomic writes, exclusive rename, private dirs/files, owner-only temp `Container`, injectable `FaultHooks`, and lexical/owner checks matching `Foundation/Fsafe.lean`). |
| `noko-flock` | `crates/foundation/noko-flock` | `unsafe_code = "deny"` (audited bridge) | POSIX advisory `flock(2)` file locks (`LockFile`, `LockMode`, `lock_async`) and explicit `HeldToken`-based per-process re-entrant `LockRegistry` matching `Foundation/Flock.lean`. |
| `noko-httpx` | `crates/foundation/noko-httpx` | `unsafe_code = "forbid"` | Ephemeral fail-closed HTTP/HTTPS client (`hyper`/`hyper-util` + `tokio-rustls`/`rustls` with `ring`), explicit redirect policies (`RefuseRedirects`, `AllowHosts`, `Follow`), `307`/`308` body-replay refusal, connect-time `IpGuard`/`PublicIpGuard` SSRF blocking, bounded body readers, `Retry-After` parsing, and positive-evidence `DispatchTracker` matching `Foundation/Httpx.lean` and `Common/WriteRetry.lean`. |
| `noko-retry` | `crates/foundation/noko-retry` | `unsafe_code = "forbid"` | Idempotent-only async retry driver over `noko-clock::Clock`, saturating `2^62` ms exponential backoff, deterministic/uniform basis-point jitter, and `Retry-After` elapsed-budget enforcement matching `Foundation/Retry.lean`. |
| `noko-archtest` | `crates/tooling/noko-archtest` | `unsafe_code = "forbid"` | Automated 7-rule workspace architectural boundary verifier (foundation dependency isolation, tier isolation, plugin loose coupling, `unsafe_code` allowlist, ambient `std::env` isolation, D12 user-facing naming hygiene, and `< 1000`-line source file limit). |

## Shipped Phase 2 AI Agents (`IMPL-02` / `IMPL-02-CONT-v2`)

Phase 2 adds the AI Agents runtime library and standalone CLI binary under `unsafe_code = "forbid"` with zero `std::env` usage inside library source and zero `"gateway"` strings in user-facing output (`D12`):

| Crate | Path | Lint Boundary | Summary |
|---|---|---|---|
| `noko-ai-agents` | `crates/ai-agents/noko-ai-agents` | `unsafe_code = "forbid"` | Dual-stack ACP v1/v2 `Agent`, `StreamBridge`, `PermissionBridge`, and embeddable `inproc::Host`; total injective 9-vendor `MultiVendorExecutor` (`ClaudeCode`, `Codex`, `Cursor`, `Antigravity`, `CursorApi`, `OpenAi`, `Anthropic`, `Gemini`, `OpenRouter`; no OpenCode); Codex app-server driver with isolated `CODEX_HOME`, pinned-FD ACL checks, fail-closed guarded auth write-back, and stdio `appserver::read_rate_limits`; stdio-only subscription usage (`ClaudeCode`, `Codex`); HTTP utilities (`models`, `decisions`, `transcription`); and embeddable `noko-cliargs`/`noko-buildinfo` CLI library (`server`, `client`, `readiness`, `models`, `subscription-usage`, `transcribe`, `decide`) with `--permissions` + `--agent` exit-2 mutual exclusion, raw NDJSON stdout echo, and bounded 10s teardown. |
| `noko-ai-agents-cli` | `bins/noko-ai-agents` | `unsafe_code = "forbid"` | Thin standalone `noko-ai-agents` binary composition root that snapshots `EnvMap` and CLI arguments once, installs Unix signal cancellation (`SIGINT`/`SIGTERM`/`SIGHUP`), and delegates to `noko_ai_agents::cli::run`. |

## Development Setup and Verification

Install the pinned toolchain with `mise`:

```sh
mise install
```

Run the workspace verification gates with quiet Cargo output:

```sh
export CARGO_TERM_QUIET=true
export NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1

cargo build --workspace --locked
cargo check --workspace --all-targets --locked
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo nextest run --workspace --locked
```

## Documentation and Specifications

- Design specifications: [`design-docs/specs/`](design-docs/specs/) (`architecture.md`, `command.md`, `dependencies.md`, `decisions.md`, `design-aiagents-acp.md`, `design-lean-verification.md`)
- Formal Lean 4 models: [`formal/NokoSpec/`](formal/NokoSpec/)
- Implementation plans and schedule: [`impl-plans/README.md`](impl-plans/README.md) and [`impl-plans/SCHEDULE.md`](impl-plans/SCHEDULE.md)
