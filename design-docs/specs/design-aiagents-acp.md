# ACP Protocol, Tool SDK Kit, OAuth/GoogleAuth, and AI Agents Design

This document specifies the Rust-native architecture, behavioral contracts, security boundaries, intentional divergences from Swift (`riela`) and Go (`vemna`), and Lean 4 formal specification boundaries for four foundational Phase 1 and Phase 2 subsystems of `noko`:

1. **Agent Client Protocol (`noko-acp`)** — JSON-RPC 2.0 NDJSON wire layer, transports, bidirectional connection, ACP v1 and v2 wire types, dual-stack server, client, and in-process pairing.
2. **Tool SDK Kit & GraphQL Subset Runtime (`noko-tool-kit`)** — minimal shared kit crate (the Rust-native evolution of `vemna`'s `gatewaykit`/`PluginKit`) for loosely-coupled official plugin crates and standalone `noko-*` CLIs (D20): `Runner` contract, neutral operation catalog, compile-time and runtime tier isolation, SDL export, bounded linear-time schema search, selection planner, document/argv builders, bounded diagnostics, two-shape result envelope, and catalog-driven GraphQL subset engine.
3. **OAuth 2.0 & Google Authentication (`noko-oauth`, `noko-google-auth`)** — PKCE (S256), RFC 3986 form/query codecs, async loopback callback listener, token POST, browser launcher, Google product scope registry, private XDG credential storage, `gcloud` CLI runner, 17-step CLI bootstrap, and `WriteRetry`-compliant HTTP auth middleware.
4. **AI Agents Runtime, Drivers, Utilities, Embedding, and CLI (`noko-ai-agents`, `noko-ai-agents-cli`)** — vendor catalog (all 9 CLI/API vendors including Codex app-server and Antigravity `agy`), provider configuration and routing, tool-policy presets and template resolution, dual-stack ACP agent, stream and permission bridges, non-ACP utilities (`usage`, `models`, `decisions`, `transcription`), in-process host embedding, and the `noko-ai-agents` CLI.

This design enforces binding owner decisions **D1-D21** recorded in `design-docs/specs/decisions.md` (including **D19** optimal Rust-native architecture, **D20** `herdr`-style simple plugins with loosely-coupled official plugin crates and standalone CLIs, and **D21** Lean 4 verification, zero-omission traceability, and upstream defect remediation). Wave 2 established the planning and Lean 4 specification baseline; **`IMPL-01` is explicitly owner-authorized** to implement all four Phase 1 SDK crates under `crates/sdk/*` (`noko-acp`, `noko-tool-kit`, `noko-oauth`, `noko-google-auth`) atop the landed Phase 0 Part A foundation workspace, while Phase 2 (`noko-ai-agents`) remains out of `IMPL-01` scope.

---

## 1. Crate Topology, Dependency DAG, and Cross-Cutting Rules

### 1.1 Workspace Crates, Phase 0 Foundation Binding, and Plan Mapping

Phase 0 Part A (`IMPL-00A`) has landed `design-docs/specs/architecture.md`, `crates/foundation/{noko-buildinfo,noko-clock,noko-redact,noko-fsafe,noko-flock,noko-httpx,noko-retry}`, and `crates/tooling/noko-archtest`. All four Phase 1 SDK crates reside under `crates/sdk/*` matching `architecture.md` §2/§3.2 and `noko-archtest` layer rules. They retain small consumer-side traits (`HttpTransport`, `ProcessRunner`, `ProcessSpawner`, `PrivateStorage`, `Clock`) for deterministic testing while providing default production adapters bound directly to the landed Phase 0 Part A foundation crates (`noko-clock`, `noko-redact`, `noko-fsafe`, `noko-flock`, `noko-httpx`) and safe `tokio::process::Command` subprocess adapters until Phase 0 Part B (`noko-procrun`) lands. Under **D20**, `noko-tool-kit`, `noko-oauth`, and `noko-google-auth` serve as minimal shared kit crates for loosely-coupled official plugin crates (`crates/plugins/<name>`) and MUST NEVER depend on `noko` core runtime internals (`crates/core/*`, `crates/services/*`, `crates/app/*`, `crates/desktop/*`).

| Rust Crate | Responsibility | Implementation Plan | Lean 4 Spec Module(s) |
|---|---|---|---|
| `crates/sdk/noko-acp` | ACP wire framing, JSON-RPC 2.0, transports, `Conn`, v1/v2 types, dual-stack `Server`, `Client`, `InProcess` | `impl-plans/active/p1-acp-protocol.md` | `NokoSpec/Protocol/AcpWire.lean`, `NokoSpec/Protocol/AcpStateMachine.lean` |
| `crates/sdk/noko-tool-kit` | `Runner`, `EnvMap`, `ProgressWriter`, `Catalog`, tier isolation, SDL, schema search, builders, `Envelope`, GraphQL subset runtime | `impl-plans/active/p1-gatewaykit-graphql.md` | `NokoSpec/Protocol/GatewayKitTier.lean`, `NokoSpec/Protocol/GatewayKitGqlBudget.lean` |
| `crates/sdk/noko-oauth` | PKCE (S256), RFC 3986 form/query, async loopback HTTP listener, token POST, browser opener, `SecretString` | `impl-plans/active/p1-oauth-googleauth.md` | (mechanisms; token/retry invariants in `Common/WriteRetry.lean`) |
| `crates/sdk/noko-google-auth` | Google product profiles, private XDG storage, client registration, callback server, `gcloud` runner, bootstrap, HTTP auth middleware | `impl-plans/active/p1-oauth-googleauth.md` | Reuses `NokoSpec/Common/GoogleTokenSource.lean`, `NokoSpec/Common/WriteRetry.lean` |
| `crates/ai-agents/noko-ai-agents` (Phase 2, out of `IMPL-01` scope) | Vendor enum, params, provider routing, `ChildEnvironment`, `Executor`/`Session`, CLI/HTTP/Codex/Antigravity drivers, ACP `Agent`, utilities, `inproc::Host`, CLI library | `impl-plans/active/p2-aiagents-*.md` | `NokoSpec/Agents/AgentDriverPolicy.lean`, `NokoSpec/Agents/CodexIsolatedResume.lean`, `NokoSpec/Protocol/AcpStateMachine.lean` |

Dependency direction is strictly acyclic:

```mermaid
flowchart TD
    FND["Phase 0 Foundation (noko-clock, noko-redact, noko-fsafe, noko-flock, noko-httpx)"]
    ACP["crates/sdk/noko-acp"]
    TK["crates/sdk/noko-tool-kit"]
    OAUTH["crates/sdk/noko-oauth"]
    GAUTH["crates/sdk/noko-google-auth"]
    AI["crates/ai-agents/noko-ai-agents (Phase 2)"]

    OAUTH --> TK
    OAUTH --> FND
    GAUTH --> OAUTH
    GAUTH --> TK
    GAUTH --> FND
    AI --> ACP
```

**Concrete Phase 1 SDK Implementation & Foundation Binding Rules (`IMPL-01`)**:

1. **Workspace & Offline Lockfile Discipline**: Root `Cargo.toml` adds `"crates/sdk/*"` to `[workspace] members`, includes all four SDK crates in `workspace.default-members` (retaining `"."`, foundation crates, and `noko-archtest`), preserves `[profile.dev]` and `[profile.dev.package."*"]`, and promotes only already-locked offline-cached crates (`base64 = "=0.22.1"`, `rand = "=0.9.5"`, `rand_core = { version = "=0.9.5", features = ["os_rng"] }`, `regex = "=1.13.2"`, `ring = "=0.17.14"`, `zeroize = "=1.9.2"`) into `[workspace.dependencies]`. No uncached crates (`async-trait`, `secrecy`, `sha2`) are introduced.
2. **Dyn-Compatible Async Traits (No `async-trait`)**: All dyn-compatible async traits across Phase 1 SDK (`Transport`, `Runner`, `ToolSdk`, `HttpTransport`, `BrowserOpener`, `ProcessRunner`, `ProcessSpawner`, `TokenProvider`, `BootstrapPrepare`, `V1Agent`, `V2Agent`, `ClientHandler`) return `Pin<Box<dyn Future<Output = ...> + Send + '_>>`, matching Phase 0 (`noko_clock::Clock` and `noko_httpx::HttpDoer`).
3. **Zero-Unsafe `SecretString`, Fallible CSPRNG (`TryRngCore`), & PKCE S256**: `noko-oauth` provides a zero-unsafe `SecretString` newtype backed directly by `zeroize::Zeroizing<String>` (zeroized on drop, `Debug`/`Display` emit `"[REDACTED]"`, explicit `expose_secret(&self) -> &str`) and re-exports it for `noko-google-auth`. PKCE S256 hashing uses `ring::digest::digest(&ring::digest::SHA256, ...)`. Random byte generation for PKCE verifiers (32 or 48 bytes) and CSRF `state` (32 bytes) uses `rand_core` `=0.9.5` with feature `os_rng` through a fallible `&mut impl rand_core::TryRngCore` seam (with production entrypoints using `&mut rand_core::OsRng`, which implements `TryRngCore`, never panicking and never falling back to weak randomness): any entropy failure returns `Err(OAuthError::Entropy(_))` before creating or publishing a verifier or state, while tests inject either deterministic `RngCore`/`TryRngCore` implementations or failing `TryRngCore` doubles.
4. **Direct Phase 0 Foundation Adapters**:
   - `noko-clock::Clock` supplies monotonic/wall-clock time and cancellation-aware waits for loopback callback deadlines and `noko-google-auth`'s 60-second expiry margin (`expires_at <= now + 60`).
   - `noko-redact::Redactor` scrubs secret tokens, verifiers, authorization codes, and client secrets BEFORE any truncation in `noko-oauth` and `noko-google-auth`.
   - `noko-httpx` (`HttpxClient` with `RedirectPolicy::RefuseRedirects`, `HttpDoer`, `DispatchFailure`, `WriteRetryDecision`, `read_body`) backs the default `HttpTransport` in `noko-oauth` (1 MiB bounded response, redirects refused) and `AuthMiddleware` in `noko-google-auth` (enforcing `WriteRetry` stage/`bytes_written` semantics directly alongside the separate single-401 reactive refresh rule).
   - `noko-flock::LockFile` (`LockMode::Exclusive`, `lock_async` with `CancellationToken`) backs cross-process `<token_path>.lock` serialization alongside in-process per-profile `tokio::sync::Mutex` singleflight in `noko-google-auth`.
   - **Pinned-Directory Private Storage (`FsafePrivateStorage` in `noko-google-auth`)**: Because `noko_fsafe::ensure_private_dir` drops its validated directory descriptor and `noko_fsafe::{read_private, write_private}` reopen paths independently, `FsafePrivateStorage` MUST NOT perform separate path-reopening `ensure_private_dir -> read_private -> write_private` calls. Instead, `FsafePrivateStorage` implements an SDK-owned, zero-`unsafe` pinned-directory binding using verified public workspace primitives (`rustix::fs::{openat, statat, mkdirat, fstat, fchmod, renameat, unlinkat, fsync}`, `rustix::process::geteuid`, `uuid::Uuid`, and `noko_fsafe::{check_owner_policy, OwnerCheck, FileInfo, FileKind, Identity, FsafeError, valid_component}` — requiring zero Foundation API changes):
     - **Single pinned directory open & validation**: Walk from `/` component-by-component via `openat(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` (creating missing components with mode `0700` on write; traversing ordinary `0755` ancestors without modifying them; permitting ONLY root-owned `/var` and `/tmp` under a root-owned non-group/world-writable parent on `#[cfg(target_os = "macos")]`), validate the final pinned `dir_fd` via `fstat` + `noko_fsafe::check_owner_policy(..., &OwnerCheck { want_dir: true, require_single_link: false, allowed_perm: None }, euid)` (`uid == euid` and `mode & 0o077 == 0`), and record its `(dev, ino)` `Identity`.
     - **Outgoing size guard before publication (`write`)**: Reject `data.len() > 1_048_576` (1 MiB) before touching the directory or target, leaving any prior credential completely intact.
     - **Same-FD destination check, owner-only read policy, & streamed-byte cap (`read` and `write`)**: Open `leaf` directly through the SAME validated `dir_fd` via `openat(O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)` (ignoring only `ENOENT` on `write`), and validate via `fstat` + `noko_fsafe::check_owner_policy(..., &OwnerCheck { want_dir: false, require_single_link: false, allowed_perm: None }, euid)` — enforcing regular file, `uid == euid`, and `mode & 0o077 == 0` (accepting readable owner-only modes such as `0400` and `0600` while rejecting `0644`/group/other access, foreign ownership, symlinks, and non-regular files) plus metadata `size <= 1_048_576` (`1 MiB`). On `read`, consume bytes from that SAME verified file descriptor through a hard stream cap of `1_048_577` bytes (`Read::take(1_048_577)`, matching `crates/foundation/noko-fsafe/src/private.rs:126-139`), stopping immediately at the single extra detection byte and returning `TooLarge` whenever more than `1_048_576` bytes are read (before returning or parsing any credential payload).
     - **Same-FD atomic publication, descriptor `fchmod(0600)`, & directory-identity fail-closed check (`write`)**: Create a temporary file directly in that SAME `dir_fd` via `openat(O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)` (never mutating the process-wide `umask`), immediately enforce exact mode `0600` on the open temporary file descriptor via safe `rustix::fs::fchmod(&temp_fd, Mode::from_raw_mode(0o600))` (retrying `EINTR`, matching `crates/foundation/noko-fsafe/src/tree.rs:162`, so an inherited owner-masking `umask` such as `0477` can never publish an unreadable `0200` credential), write `data`, `fsync` the temp file, verify the live parent path still resolves (without disallowed symlinks) to the recorded validated `Identity` (`(dev, ino)`) — failing closed with `DirectoryIdentityChanged` if the directory was replaced — then `renameat(&dir_fd, temp, &dir_fd, leaf)` and `fsync(&dir_fd)`. Any error before `renameat` (including an `fchmod` permission-setting error, write error, `fsync` error, or directory-identity mismatch) routes through pre-publication cleanup (`unlinkat(&dir_fd, temp, ...)`), preserving the previous credential intact. Newly published credentials always have exact mode `0600`.
   - Default `ProcessSpawner` (`noko-oauth`) and `ProcessRunner` (`noko-google-auth`) use safe argv-only `tokio::process::Command` with `env_clear()` + explicit `&EnvMap` (never ambient env) and, on Unix, safe `Command::process_group(0)` + `rustix::process::kill_process_group` for non-interactive `SIGTERM` -> 2s -> `SIGKILL` cleanup under `unsafe_code = "forbid"`, remaining cleanly replaceable by Phase 0 Part B `noko-procrun` at composition roots.
5. **`noko-archtest` Compliance**: All four `crates/sdk/*` crates inherit `[lints] workspace = true` (`unsafe_code = "forbid"`, `clippy::all = "deny"`), contain zero `std::env::{var, var_os, vars, vars_os, set_var}` imports or calls (including inside `crates/sdk/noko-google-auth/src/env.rs`, which reads exclusively from `&EnvMap`, requiring zero `EnvIsolation` exemptions), keep every `.rs` source file strictly `< 1000` lines, and exclude `"gateway"` from all user-facing text, errors, and SDL while confining legacy compatibility constants (`*_GATEWAY_*`, `*-gateway` XDG fallback names, `agentGateway` / `io.github.tacogips/agentGateway`) strictly to `env.rs` and ACP wire metadata constants.

Inside `noko-ai-agents`, module dependency direction is also acyclic: `core` and `agent` never import any vendor driver module; `driver::proc` is a leaf; `driver::executor` is the internal dispatch root; `utilities::usage` reuses `driver::codex::appserver` and `driver::proc`; `inproc` and `cli` sit at the top.

### 1.2 Binding Cross-Cutting Invariants

1. **D12 User-Facing Naming Rule**: The word `"gateway"` MUST NOT appear in any user-facing CLI binary name, subcommand, help/usage text, SDL header, error message, log prose, or Homebrew formula description. Legacy wire metadata keys (`agentGateway`, `io.github.tacogips/agentGateway`) and legacy environment/XDG directory fallbacks (`*_GATEWAY_*`, `~/.config/gmail-gateway`, etc.) are strictly confined to compatibility tables inside `env.rs` or wire-codec constants.
2. **D14 Binary & Environment Variable Naming**:
   - Primary CLI is `noko`; companion binaries are `noko-*` (e.g., `noko-ai-agents`, `noko-gmail-reader`, `noko-google-service-reader`).
   - Canonical environment variables use `NOKO_*` (no `GATEWAY` segment). Documented legacy fallbacks (`RIELA_*`, `*_GATEWAY_*`) are resolved exclusively inside each crate's `env.rs` module. When both a canonical `NOKO_*` variable and its legacy alias are set to distinct non-empty values, resolution fails closed with an invalid-configuration conflict error.
   - Reserved host-runtime variable names rejected for user-supplied `provider.apiKeyEnv`: the six `NOKO_*` runtime names (`NOKO_AGENT_BACKEND`, `NOKO_WORKFLOW_ID`, `NOKO_SESSION_ID`, `NOKO_STEP_ID`, `NOKO_NODE_ID`, `NOKO_EXECUTION_INDEX`) plus their legacy `RIELA_*` and `VEMNA_*` equivalents.
3. **Composition-Root Environment Isolation**:
   - Library crates MUST NEVER call `std::env::var`, `std::env::var_os`, or `std::env::vars` in production code. Only binary entrypoints (`main.rs`) snapshot the process environment once into an immutable `EnvMap` (`BTreeMap<String, String>`) and pass it downward.
   - Taking `EnvMap` as a required non-optional value (or returning `Err(EnvError::NotProvided)` on builder/FFI seams where optional) enforces isolation at compile time and eliminates ambient environment fallbacks.
   - An empty `EnvMap::new()` is valid and represents an intentionally empty environment.
4. **Secret Protection & Redaction**:
   - Sensitive strings (`AccessToken`, `RefreshToken`, `ClientSecret`, `PkceVerifier`, `AuthorizationCode`, API keys) are wrapped in `SecretString` (backed by `zeroize::Zeroizing<String>`, zeroized on drop, redacted `Debug`/`Display` emitting `"[REDACTED]"`).
   - `ChildEnvironment` and `McpServer` redact all environment values in `Debug`, `Display`, structured logging, and serialization; secret values are exposed only at process spawn or HTTP header construction.
   - Redaction ALWAYS runs on the full error/body text BEFORE any length truncation (preventing partial-secret survival at truncation boundaries).
5. **D15 & D19 Rust-Idiomatic Feature Parity**:
   - Use `serde`/`serde_json` (RFC 8259), `tokio` structured concurrency (`CancellationToken`, `JoinSet`, `Semaphore`, bounded `mpsc`), `thiserror`, algebraic `enum`s, validated newtypes, Cargo workspace crates + feature flags, and `clap`.
   - Drop Swift and Go compatibility quirks listed in Section 6; preserve 100% of external capabilities, security invariants, and protocol wire semantics.
   - No Rust source file may exceed 1,000 lines; split cleanly by domain module.
6. **D20 Plugin Architecture Boundary**:
   - Use **`plugin`** (never `"addon"`) across CLI, docs, configs, crates, and Lean specs.
   - Official plugins (Gmail, Google Analytics/Docs/Calendar/Marketing/Service, OCR, Notion, Wrike, YouTube, X, Instagram, Meta Marketing, TikTok Business, Resend, Thread, Web, Webhooky, S3, Anydoc) live in loosely-coupled workspace crates (`plugins/<name>` or `crates/plugins/<name>`) depending only on minimal shared kit/foundation crates (`noko-tool-kit`, `noko-oauth`, `noko-google-auth`) and NEVER on `noko` core runtime internals.
   - Each official plugin executes BOTH as a `noko` plugin via declarative `noko-plugin.toml` subprocess actions (`herdr`-style, receiving `NOKO_BIN_PATH`, `NOKO_SOCKET_PATH`/`NOKO_API_URL`, `NOKO_PLUGIN_ID`, `NOKO_PLUGIN_ROOT`, `NOKO_PLUGIN_CONFIG_DIR`, `NOKO_PLUGIN_STATE_DIR`, `NOKO_PLUGIN_EVENT_JSON`, with no custom plugin RPC/SDK) AND as a standalone CLI binary (`noko-<tool>[-tier]`, independently installable via Homebrew).
7. **D21 Upstream Defect Remediation & Formal Verification**:
   - Never port bugs, security weaknesses, or fragile workarounds from `riela` or `vemna`; specify and prove the remediated behavior directly and record every remediation in Section 6 for traceability into `design-docs/specs/design-verification-cutover.md`.
   - Every Wave 2 Lean 4 module under `formal/NokoSpec/{Protocol,Agents}/` MUST contain substantive domain theorems, compile cleanly under `cd formal && lake build` (`-DwarningAsError=true`), and have zero `sorry`/`admit`.

---

## 2. Subsystem 1: Agent Client Protocol (`noko-acp`)

### 2.1 NDJSON Framing and JSON-RPC 2.0 Wire Layer

- **Framing**: One compact UTF-8 JSON object per line terminated by `\n` (`0x0A`), written atomically in a single write under a serialized writer task/lock. Diagnostics go to `stderr` only.
- **`LineBuffer`**:
  - Splits strictly on `0x0A` (`\n`), dropping empty lines (`len == 0`).
  - Trailing `\r` from CRLF is tolerated as JSON whitespace by `serde_json`.
  - `flush()` yields any non-empty unterminated final line on EOF.
  - Enforces a configurable `max_frame_bytes` ceiling (default `64 MiB`, sufficient for base64 image prompt blocks while preventing hostile OOM). Exceeding `max_frame_bytes` fails closed with a framing error rather than buffering unboundedly.
  - Non-UTF-8 bytes or raw NUL/unescaped control characters inside strings fail parsing with `-32700` (`ParseError`, `id: null`).
- **Canonical Encoding**: Single-line JSON, deterministic sorted object keys at every depth (`BTreeMap` / sorted serializer), no HTML/slash escaping, no embedded `\n`.
- **Wire Dialect (`Dialect`)**:
  - `Dialect::acp()`: requires `"jsonrpc": "2.0"` on ingress, writes `"jsonrpc": "2.0"` on egress, enables `"$/cancel_request"` cancellation notifications.
  - `Dialect::codex_app_server()`: omits `"jsonrpc"` on egress, ignores its absence/presence on ingress, disables `"$/cancel_request"`.
- **`RequestId`**: Algebraic enum `Int(i64) | Str(String)` (`Eq`, `Hash`). Distinct namespaces: `Int(1) != Str("1")`. Rejects `null`, `bool`, non-integer floats (including `7.0`), out-of-range integers, arrays, and objects. Outgoing client IDs allocate from a per-connection monotonic `i64` counter starting at `1`.
- **Message Classification Precedence (`parse_message`)**:
  1. Invalid UTF-8 or RFC 8259 JSON syntax -> `ReplyError { id: None, code: -32700 }`.
  2. Root JSON array (including `[]`) -> `ReplyError { id: None, code: -32600, "JSON-RPC batches are not supported" }`.
  3. Root non-object -> `ReplyError { id: None, code: -32600 }`.
  4. Under `Dialect::acp()`, missing or `!= "2.0"` `"jsonrpc"` -> `ReplyError { id: None, code: -32600 }`.
  5. If `"method"` is present:
     - Non-string `"method"` -> `ReplyError { id: None, code: -32600 }`.
     - `"params"`: absent or `null` normalizes to `{}`; non-object/non-array returns `ReplyError { id: valid_id, code: -32600 }` (preserving valid request ID if present).
     - No `"id"` member -> `Notification { method, params }`.
     - `"id"` present (including `"id": null`!) and invalid -> `ReplyError { id: None, code: -32600 }`. An object with `"method"` and `"id": null` is NEVER a notification.
     - Valid `"id"` -> `Request { id, method, params }`.
  6. If `"method"` is absent:
     - No valid `"id"` AND non-null `"error"` -> **`DropUnaddressedError`** (dropped silently by default to prevent infinite `-32600` ping-pong storms between peers).
     - No valid `"id"` otherwise -> `ReplyError { id: None, code: -32600 }`.
     - Valid `"id"` -> `Response { id, outcome }`: if `"error"` is present and non-null, decode `AcpError` (malformed error object synthesizes `-32603 "peer returned a malformed error object"`, ensuring pending callers never hang; error wins if both `error` and `result` appear); otherwise capture raw `"result"`.

### 2.2 Error Code Registry

| Code | Name | Usage |
|---|---|---|
| `-32700` | `ParseError` | Malformed JSON / invalid UTF-8 / frame error |
| `-32600` | `InvalidRequest` | Batch, non-object, bad `jsonrpc`, `id: null` on request, pre-`initialize` request, post-lock `initialize`, concurrent v1 `session/prompt` |
| `-32601` | `MethodNotFound` | Unknown method, unadvertised optional method, cross-version method, unknown extension |
| `-32602` | `InvalidParams` | Param decode failure, `protocolVersion` outside `0..=65535`, relative `cwd`, invalid `idempotencyKey` (outside `1..=255`), unsupported `replayFrom`, invalid MCP/systemPrompt |
| `-32603` | `InternalError` | Unexpected handler failure, encode failure, `"connection closed"` |
| `-32000` | `AuthRequired` | Authentication required |
| `-32002` | `ResourceNotFound` | Unknown/inactive session (`data: {"sessionId": "..."}`) |
| `-32022` | `UnsupportedVersion` | No hosted version `<= requested` (`data: {"requested": n, "supported": [...]}`) |
| `-32800` | `RequestCancelled` | Cancelled via `$/cancel_request` or `session/cancel` |

### 2.3 Transports and Bidirectional `Conn`

- **`Transport` trait**: `read_line(cancel) -> Result<Option<Vec<u8>>>`, `write_line(&[u8]) -> Result<()>`, `close() -> Result<()>`.
- **Implementations**:
  - `StreamTransport`: wraps `AsyncRead` + `AsyncWrite` (stdio or child pipes), enforces `max_frame_bytes`, flushes tail on EOF, never closes process stdin/stdout FDs on drop.
  - `MemoryPipe`: paired bounded FIFO queues (`new_memory_pipe(capacity)`). Closing one end drains already-queued outbound lines to the peer before EOF while immediately terminating inbound reads on the closed end.
  - `TransportDecorator`: optional client-end transport wrapper hook (`wrap_client_transport`) guaranteeing every line in both directions passes through once in exact wire order before the first frame.
- **`Conn` Dispatch & Concurrency**:
  - Single ingress read task reads lines in order, invokes optional `LineObserver`, classifies, and dispatches:
    - `Request`: invokes `on_request(req)` **inline** on the read loop to preserve wire admission order, returning `Disposition::{Respond(raw), Reject(err), Run(future), Unhandled}`. `Run` registers `in_flight[id]` with a child `CancellationToken` and spawns on a `JoinSet`. Receiving `$/cancel_request` ONLY signals that `CancellationToken` and NEVER overrides a settled handler outcome: when the handler finishes, `Conn` removes `in_flight[id]` (if still matching) and emits the handler's settled outcome **once** (matching `vemna/internal/acp/conn_dispatch.go:88-114`):
      1. `Ok(result)` -> encodes and writes the JSON-RPC result verbatim (e.g., an already-inserted v2 `SubmitPrompt` returns its original `messageId` once even if `$/cancel_request` arrived before emission).
      2. `Err(HandlerError::Protocol(acp_err))` -> preserves ANY typed `AcpError` and its `code`, `message`, and optional `data` verbatim (e.g., `-32601 MethodNotFound` from the fail-closed default `ClientHandler`, `-32002 ResourceNotFound` with `data.sessionId` for a missing session, `-32602 InvalidParams`, or `-32800 RequestCancelled`).
      3. `Err(HandlerError::Cancelled)` -> maps an untyped cancellation error to `-32800 RequestCancelled`.
      4. `Err(HandlerError::Internal(_))` (or result encoding failure) -> maps to `-32603 InternalError` without leaking internal error details.
    - `Notification`: if `method == dialect.cancel_method`, signals `in_flight[requestId]`'s token (unknown or already-completed IDs are no-ops and emit no second response); otherwise runs `on_notify` inline in arrival order.
    - `Response`: removes `pending[id]` and resolves its `oneshot::Sender`.
  - Outgoing `call(cancel, method, params)`: registers `pending[id]` before writing; if `cancel` triggers while awaiting reply, sends `$/cancel_request` (when dialect supports it) and continues awaiting the peer's single response or connection close.
  - Outgoing `notify(method, params)`: serialized through the single writer channel to preserve total wire order.
  - Idempotent shutdown: marks writes closed, fails all `pending` entries with `-32603 "connection closed"`, cancels all `in_flight` tokens, and drains the `JoinSet`.

### 2.4 Protocol Types, Three-State `Patch<T>`, and Open Vocabularies

- **`Patch<T>`**: `enum Patch<T> { Unchanged, Clear, Set(T) }`.
  - Wire encoding: `Unchanged` omitted, `Clear` writes `null`, `Set(v)` writes `v`.
  - Lenient v2 decoding: absent -> `Unchanged`, `null` -> `Clear`, valid value -> `Set(v)`, malformed value -> `Unchanged` (never aborts enclosing update).
  - `apply_metadata(current, patch)`: `Unchanged` preserves map; `Clear` empties map; `Set(obj)` merges top-level keys where `null` deletes a key and non-null replaces it.
- **Separate v1 and v2 Wire Modules (`v1`, `v2`)**: v1 (schema 1.35.0) and v2 (schema 2.0.0-beta.4 Preview) wire types stay distinct and are never implicitly converted into each other.
  - Shared types: `Implementation`, `EnvVariable`, `SystemPrompt`, `ContentBlock` (`Text | Image | Audio | ResourceLink | Resource | Other(Value)`), `PermissionOption`, `PermissionOutcome` (`Cancelled | Selected { option_id } | Other(Value)`), `RequestPermissionResponse`, `SessionConfigOption` (v1 writes `"id"`/`"group"`, v2 writes `"configId"`/`"groupId"`; reader accepts both), `SupportMarker` (`{}`), `ListSessionsRequest`/`Response`, `SessionRequest`, `CancelNotification`.
  - Open vocabularies in Rust: `ToolKind`, `ToolCallStatus`, `V2SessionState`, `StopReason`, `PlanPriority`, `PlanStatus`, `PermissionOptionKind`, `DiffOperation`, `NoticeSeverity` are algebraic enums with an `Other(String)` variant (eliminating Riela's dual-decoder hack while preserving unknown forward-compatible values). Unknown `PermissionOptionKind` MUST NEVER be treated as approval.
  - Tagged unions (`SessionUpdate` [6 variants + `Other`], `V2SessionUpdate` [20 variants + `Other`], `ToolCallContent`, `V2ToolCallContent`, `V2McpServer`, `V2ReplayFrom`, `V2Plan`, `V2PermissionSubject`, `V2AvailableCommand`) are Rust `enum`s with `Other(serde_json::Value)`, making empty or multi-variant states unrepresentable.
  - `V2StateUpdate` preserves unknown top-level members in `extra_fields: BTreeMap<String, Value>`.
  - v2 terminals (`V2TerminalUpdate`, `V2TerminalOutputChunk`, `terminal/cancel`) and v2 tool-call cancellation (`tool_call/cancel`) track `capabilities.cancel` via `Patch<Value>`.

### 2.5 Dual-Stack Version Negotiation, Session Lifecycle, and Client Trackers

- **Server Negotiation Gate (`NegotiationPhase`)**:
  - `Uninitialized`: any non-`initialize` request -> `-32600`; any notification -> ignored.
  - `initialize` reads `protocolVersion` first (`0..=65535`, else `-32602`), selects highest hosted version `<= requested` (else `-32022` with `{requested, supported}` and state unchanged). If `requested > selected` and params fail to parse, falls back to minimal placeholder client info. Overwrites response `protocolVersion = selected`.
  - `Initialized(v)`: repeatable `initialize` updates `v`; the first non-`initialize` request transitions to `Locked(v)`.
  - `Locked(v)`: any further `initialize` -> `-32600`; all requests dispatch strictly to version `v` handlers (v1-only methods `authenticate`, `session/load`, `session/set_model` cannot reach v2; v2-only methods `auth/login`, `auth/logout`, `tool_call/cancel`, `terminal/cancel` cannot reach v1).
- **Client `negotiate()`**: sends v2 `initialize`; if peer selects `1` and a v1 fallback request is provided, performs one best-effort v1 `initialize` repeat; any unsupported version returns `-32022`.
- **Versioned Method Dispatch & Capability Gate Matrix** (source-backed by `vemna/internal/acp/router.go:207-372`, `client.go:9-38`, and `aiagents/agent*.go`):

| Method | Direction | v1 | v2 | Ownership, Capability Gate, and Default Behavior |
|---|---|---|---|---|
| `initialize` | C -> A | Req | Req | Handled by router negotiation gate; repeatable only before first other request |
| `authenticate` | C -> A | Req | - | v1 optional (`-32602` when unsupported); rejected on v2 (`-32601`) |
| `auth/login`, `auth/logout` | C -> A | - | Req | v2 optional (`-32601` default); rejected on v1 (`-32601`) |
| `session/new` | C -> A | Req | Req | Required. Requires absolute `cwd` (`-32602`), resolves vendor/model/MCP/`systemPrompt`; v1 returns `{sessionId, models?, configOptions?, _meta?}`, v2 returns `{sessionId, configOptions?, availableCommands?, _meta?}` |
| `session/load` | C -> A | Req | - | v1 only (`agentCapabilities.loadSession`); replays retained history as `*_chunk` before responding |
| `session/resume` | C -> A | Req | Req | v1 reattaches without replay; v2 reattaches with optional `replayFrom: {"type":"start"}` replay + `replay_complete`, always preceding response with `state_update` + `session_info_update` |
| `session/list` | C -> A | Req | Req | Required on v2, optional on v1 (`sessionCapabilities.list`). Filters exact normalized `cwd`, sorts by `updatedAt` desc then `sessionId`, paginates 50/page using an **opaque wire cursor** (reference encoding: strict standard base64 of `"offset:<n>"` with `n > 0` and no `\r`/`\n`, per `agent_session.go:348-375`; malformed/unknown cursor -> `-32602`) |
| `session/close` | C -> A | Req | Req | Idempotent (unknown/already-closed succeed; keeps session listed/resumable). **v1** (`agent_v1.go:116-149`): cancels any in-flight prompt, marks session inactive, closes idle executor, and responds `{}` **immediately without waiting** for prompt completion (no v2 idle update). **v2** (`agent_v2.go:205-250`): drops held prompts (`-32800`), cancels foreground work, **waits** until final updates + `state_update(idle, cancelled)` are sent, detaches, and then responds `{}` |
| `session/delete` | C -> A | Req | Req | Idempotent (`session.delete` capability on v2); closes (using v1 or v2 close semantics above) and permanently removes session |
| `session/prompt` | C -> A | Req | Req | v1 blocking turn -> `{stopReason}`; v2 inline `SubmitPrompt` -> `{messageId}` |
| `session/cancel` | C -> A | Notif | Notif | Inline arrival order; interrupts active turn and (v2) withdraws prior held prompts with `-32800` |
| `session/update` | A -> C | Notif | Notif | Decoded strictly under negotiated version; delivered to `ClientHandler` before `UpdateHub` |
| `session/set_model` | C -> A | Req | - | Legacy v1 only (`agent_v1.go:161-177`; `-32601` on v2). Distinct from `session/set_config_option`: accepts **any non-empty pass-through `modelId`** for an active session (including CLI sessions and IDs outside advertised lists; vendor validates at prompt time); empty `modelId` -> `-32602`, unknown/inactive session -> `-32002` (default `-32601` if unimplemented) |
| `session/set_config_option` | C -> A | Req | Req | Mutates advertised session config options (e.g., `model` on API vendors; validates against advertised values; unsupported option/value -> `-32602`, unknown/inactive session -> `-32002`, unimplemented default -> `-32601`). v1 encodes keys `id`/`group` with bare string select value and sends no update notification; v2 encodes `configId`/`groupId` with `{type, value}` and emits `config_option_update` **only when the effective value changed** (no-op when unchanged, per `agent_v2.go:163-183`) |
| `tool_call/cancel`, `terminal/cancel` | C -> A | - | Req | v2 only; gated by advertised `capabilities.cancel` (`-32601` default when unimplemented) |
| `session/request_permission` | A -> C | Req | Req | Mid-turn permission request dispatched to `ClientHandler::handle_request` (cancellable via `$/cancel_request`) |
| `fs/read_text_file`, `fs/write_text_file` | A -> C | Req | - | v1 client-capability gated (`clientCapabilities.fs`); dispatched to `ClientHandler::handle_request`, fail-closed `-32601` when unadvertised/unhandled |
| `elicitation/create`, `elicitation/complete` | A -> C | - | Req/Notif | v2 client-capability gated (`capabilities.elicitation`); fail-closed `-32601` for unhandled requests |
| `$/cancel_request` | Bi-dir | Notif | Notif | Signals `CancellationToken` of matching `in_flight[requestId]` |
| Extension methods (`_*`) | Bi-dir | Req | Req | Dispatched to `V1Agent`/`V2Agent::extension_request` (or `ClientHandler::handle_request`); fail-closed default `-32601` |

- **Client-Side Handler Boundary (`ClientHandler`)**:
  - `on_session_update_v1(n)` and `on_session_update_v2(n)` run inline on the read loop strictly before per-session `UpdateHub` subscribers.
  - `handle_request(cancel: CancellationToken, method: &str, params: Value) -> Result<Value, AcpError>` runs on its own spawned task per agent-initiated request (`session/request_permission`, `fs/read_text_file`, `fs/write_text_file`, `elicitation/create`, or extensions), observes `cancel` when the agent sends `$/cancel_request`, and defaults fail-closed to `Err(AcpError::method_not_found(method))` (`-32601`).
- **v1 vs v2 Turn Semantics**:
  - **v1**: single prompt per session (second concurrent prompt -> `-32600`), `session/prompt` blocks until turn end returning `{stopReason}`, vendor errors return RPC errors.
  - **v2**: `SubmitPrompt` runs **inline** on the read loop to preserve exact arrival order relative to other prompts and `session/cancel`. Insertion versus withdrawal is a **single atomic decision** under the session mutex for both immediate and held prompts (matching `vemna/internal/aiagents/agent_v2_turn.go:62-92`):
    - If session is idle (and no held prompts exist): atomically inserts the message (`messageId` assigned, `user_message` + `state_update(running)` emitted) and settles the submission as `Inserted(V2PromptResponse { message_id })`.
    - If foreground work is active: appends a held entry to the FIFO queue; dequeues and atomically inserts the next held prompt only after the active turn emits `state_update(idle)` (strict idle boundary between turns).
    - **Insertion vs. Cancellation Race Orders**:
      - *Cancellation before insertion*: if `$/cancel_request` (or `session/cancel`) acquires the session mutex while the prompt is still in `held_prompts`, the entry is removed without insertion and resolves to `Err(AcpError::RequestCancelled)` -> `Conn` emits one `-32800` response.
      - *Cancellation after insertion (before RPC response is written)*: once an immediate or dequeued held prompt has been atomically committed/inserted, cancellation CANNOT un-insert it; its handler resolves to `Ok(V2PromptResponse { message_id })` and `Conn` emits that original `messageId` once (never `-32800`, preventing duplicate turn execution on client retry without an idempotency key).
    - `idempotencyKey` (`1..=255` chars, else `-32602`): retrying an inserted key returns original `messageId` without re-execution; retrying a held key shares that held entry's outcome.
    - Error response to `session/prompt` guarantees the message was NOT inserted; failure after insertion arrives as `state_update(idle, stopReason: "error", error)`.
    - `session/cancel`: rejects all prior held prompts with `-32800` and interrupts active work (emitting `idle(cancelled)` if running; no-op if idle).
    - `session/close`: cancels active work and waits for final updates + `idle(cancelled)` before replying `{}`; keeps session listed and resumable; idempotent. `session/delete` closes and permanently removes; idempotent.
    - `session/resume` with `replayFrom: {"type":"start"}`: synchronously (without interleaving live updates) emits retained whole-message upserts + in-progress text + `replay_complete`, followed by current `state_update` snapshot and `session_info_update`. Unsupported `replayFrom` type -> `-32602`.
- **Client Update Hub & v2 Turn Tracker**:
  - Global `ClientHandler::on_session_update` ALWAYS executes strictly before per-session `UpdateHub` subscribers in exact wire arrival order.
  - `V2TurnTracker`: subscribes before sending `session/prompt`; ignores stale `idle` updates arriving when `!accepted && !saw_active`; treats `running`/`requires_action` as active (clearing any stale `idle`); treats unknown states as neither active nor idle; finishes iff `accepted && final_idle.is_some()`; unblocks cleanly on cancel or connection close; yields zero events after completion.
  - `V2MessageTextAccumulator`: tracks `messageId` insertion order; `*_chunk` appends text; whole-message `Patch::Set` replaces chunks, `Patch::Clear` clears to `""`, `Patch::Unchanged` preserves.
- **Tool Call Monotonicity & Settlement**: rank `pending (0) < in_progress | paused (1) < completed | failed | cancelled (2)`. Status never regresses; no updates after terminal status; all open tool calls are settled (`completed` on success, `failed` on error/cancel) before emitting v1 `PromptResponse` or v2 `state_update(idle)`.
- **Permission Round-Trip Safety**: client MUST validate selected `optionId` is in the agent's offered `options` (else reply `cancelled`); agent MUST validate reply against its offered options (unknown/cancelled/error -> never accept).

---

## 3. Subsystem 2: Tool SDK Kit & GraphQL Subset Runtime (`noko-tool-kit`)

### 3.1 `Runner` Execution Contract, `EnvMap`, and D20 Plugin Alignment

Under **D20**, official plugins are NOT linked into `noko` core runtime internals; `noko` invokes plugins as subprocesses through their declarative `noko-plugin.toml` actions (`herdr`-style). Inside each official plugin crate (`plugins/<name>` or `crates/plugins/<name>`), implementing `Runner` from `noko-tool-kit` provides one uniform, testable execution contract shared by the standalone CLI binary (`noko-<tool>[-tier]`), middleware wrappers (such as `noko-google-auth`'s `BootstrapMiddleware`), and hermetic test harnesses:

```rust
pub struct RunResult {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub exit_code: i32,
}

pub trait Runner: Send + Sync {
    fn run<'a>(
        &'a self,
        cancel: CancellationToken,
        args: &'a [String],
        env: &'a EnvMap,
        stdin: Option<&'a mut (dyn AsyncRead + Unpin + Send)>,
    ) -> Pin<Box<dyn Future<Output = RunResult> + Send + 'a>>;
}
```

- **Cancellation & Pull-Based Input**:
  - `cancel` provides cooperative shutdown across standalone CLI signal handlers, plugin subprocess invocations, middleware wrappers (including `noko-google-auth`'s `BootstrapMiddleware`, which propagates `cancel` into `gcloud` subprocesses, callback listeners, and the wrapped `next.run(...)`), and hermetic test harnesses.
  - `stdin: None` represents an absent/closed input stream (no upfront buffering required); `stdin: Some(reader)` permits incremental pull-based reading by commands that consume stdin while leaving commands that ignore stdin untouched.
- **Environment & Live Progress**: Runners MUST observe ONLY the supplied `&EnvMap` (which includes any `NOKO_PLUGIN_*` variables passed to the plugin subprocess when invoked via `noko-plugin.toml`, snapshotted once in `main.rs`). Interactive tools that display live output before completion (such as OAuth authorization URLs or interactive `gcloud`) accept an optional `ProgressWriter` at construction; text written live is never duplicated in buffered `stderr`.

### 3.2 Dual-Layer Tier Isolation (Compile-Time + Runtime)

Companion tools span both linear hierarchies (`reader < writer < admin`) and role-partitioned capability DAGs (e.g., `google-service`: `reader`, `writer`, `deleter`, `admin`, `auth`; `gmail`: `reader`, `sender`, `draft`, `threads`, `message-box`; `x`: disjoint `reader` and `writer`).

1. **Compile-Time Isolation (D19)**:
   - Each tool separates capability resolvers into tier-scoped crates or Cargo feature modules (`read`, `write`, `delete`, `admin`, `auth`, etc.).
   - Lower-tier binary crates depend ONLY on permitted capability crates/features in `Cargo.toml`. Write/admin/delete resolver code is absent from reader binaries at compile time. Workspace manifest tests verify forbidden crate edges never appear in `cargo metadata`.
2. **Runtime Capability Gate (`Runtime::new(full_catalog, authorized_catalog, resolvers)`)**:
   - `full_catalog` is used to parse and validate incoming GraphQL documents so unauthorized operations yield `CAPABILITY_DENIED` rather than `UNKNOWN_FIELD`.
   - `authorized_catalog` defines both `printed_schema()` (SDL discovery never leaks higher-tier operations) and the authorization set keyed strictly by **`(OperationKind, OperationName)`** (preventing a `query` named `foo` from authorizing a `mutation` named `foo`).
   - **D19 Improvement**: `Runtime::new` requires resolvers ONLY for operations present in `authorized_catalog` (never requiring stub resolvers for unauthorized higher tiers in reader binaries).
   - **All-or-Nothing Pre-Execution Gate**: After validation succeeds, every `ValidatedRootField` is checked against `authorized_catalog`. If ANY root field is unauthorized, **zero resolvers run**; execution returns `data: null`, exit code `1`, and one `CAPABILITY_DENIED` error per denied root field (`path: [responseKey]`, message `"root field '<name>' is not available to tier '<tier>'"`).

### 3.3 Catalog Schema, `TypeRef`, Validation, Typecheck, SDL, and Builders

- **Catalog Model**: `Catalog { provider, tier, operations: Vec<Operation>, types: Vec<NamedType> }`.
  - `OperationKind`: `Query | Mutation | Command`.
  - `DefinitionKind` (stable sort order `0..=6`): `Query`, `Mutation`, `Command`, `Object`, `InputObject`, `Enumeration`, `Scalar`.
  - `NamedType`: algebraic `NamedTypeKind::{Object { fields }, InputObject { input_fields }, Enumeration { values }, Scalar}` + `name` + `description: Option<String>`.
  - Built-in scalars (`ID`, `String`, `Int`, `Float`, `Boolean`, `JSON`) never require a catalog entry.
  - Duplicate lookups use first-wins semantics; `Catalog::validate()` reports all problems in deterministic order (operations, then types): duplicate names, unknown types, required argument with default, query/mutation without result type, empty object/enum, and result type yielding empty default selection.
- **`TypeRef`**: `Named(String) | List(Box<TypeRef>) | NonNull(Box<TypeRef>)`. Parses/formats GraphQL type notation (`[Foo!]!`), rejecting double non-null (`Foo!!`) and newlines.
- **Variable Type Check (`check_variable`)**: rejects non-finite floats recursively; `NonNull` rejects `null`; nullable accepts `null`; `List` checks array elements or coerces a single non-array value to a 1-element list; `Int` requires integer; `Float` accepts integer or finite float; `Enumeration` requires declared string value; `InputObject` rejects unknown keys, validates present keys, and requires all required fields without defaults.
- **SDL Export (`Catalog::sdl`, `sdl_fragment`)**: emits `Scalar`, `Enumeration`, `InputObject`, `Object` (each sorted by name), then `type Query`, `type Mutation`, `type Command` (catalog order). Sanitizes non-`[A-Za-z0-9_]` identifier chars to `_` and escapes `"""` before line splitting to prevent SDL injection.
- **Selection Planner (`Selection::{Default, Fields(Vec<String>), Raw(String)}`)**:
  - `Default`: walks object fields in catalog order up to `MAX_DEFAULT_SELECTION_DEPTH = 3`, skipping fields with required args and breaking type cycles; drops empty object subtrees.
  - `Fields`: merges dot paths in first-seen order; rejects empty segments, unknown fields, required-arg fields, or descent below a leaf; expands trailing object leaves with depth reset to `0` while keeping ancestor cycle set.
- **Document & Argv Builders**:
  - Shared `bind_variables`: checks unknown variable (sorted), missing required variable without catalog default (`null` counts as missing), then `check_variable` (catalog order).
  - `build_document`: rejects `Command` ops; declares only supplied variables (catalog order, first-wins deduplicated); emits `<kind> <UpperCamel(name)>(...) { ... }`.
  - `build_argv`: rejects `Query`/`Mutation` ops; splits command name on spaces; renders flags in catalog order (`true` -> `--flag`, `false`/`null` omitted, list repeats `--flag <elem>`, nested containers as compact sorted-key JSON).
- **Tool SDK Facade & Operation Invocation (`ToolSdk`, `invoke`)**:
  - Every companion tool exposes a `ToolSdk` facade: `provider() -> &str`, `tier() -> &str`, `authorized_catalog() -> &Catalog` (driving `printed_schema` / `schema_sdl` and `search_schema` so discovery never leaks unauthorized tiers), and `execute(cancel: CancellationToken, input: ExecutionInput, env: &EnvMap) -> Envelope`, where `ExecutionInput` is an algebraic enum `GraphQl { document: String, variables: BTreeMap<String, Value> } | Command { argv: Vec<String> }` (replacing Go's JSON-encoded argv string while preserving typed dispatch).
  - `invoke(sdk, cancel, req: OperationRequest, env) -> Envelope`: looks up `req.operation` in `sdk.authorized_catalog()`:
    - `OperationKind::Command` -> builds argv via `build_argv(req)` and calls `sdk.execute(cancel, ExecutionInput::Command { argv }, env)`.
    - `OperationKind::Query | Mutation` (or unknown op) -> builds document via `build_document(req)` and calls `sdk.execute(cancel, ExecutionInput::GraphQl { document, variables }, env)`.
    - **Builder Failure Envelope**: Any builder or variable-binding error (`UnknownOperation`, `UnknownVariable`, `MissingRequiredVariable`, `VariableTypeMismatch`, `InvalidSelectionPath`, `EmptySelection`, etc.) returns `Envelope::failure(err, 2)` immediately with **zero** calls to `sdk.execute(...)`.

### 3.4 Bounded Linear-Time Schema Search

- **Pre-Compilation Admission Gate (`validate_search_pattern`)**: O(n) single-pass check enforcing:
  1. Max length `256` UTF-8 bytes.
  2. Rejects backreferences (`\0..\9`, `\k`, `\g`), extension groups `(?...)`, unmatched `]` or `)`, grouped alternation `|` inside `(...)`, counted quantifiers `{`/`}`, unbounded quantifiers `*`/`+`, quantified groups `(...)?`, more than one `?` quantifier total, and incomplete trailing escape / unclosed group or class.
  - Guarantee: every admitted pattern is a set of top-level `|` alternatives with at most one optional `?` atom, guaranteeing linear-time matching with zero backtracking risk.
  - Admitted patterns compile via Rust's linear-time `regex` crate (dropping 750 lines of Swift `Regex` emulation under D15/D19).
- **Ranking & Referenced Types**: direct matches rank `is_exact` DESC -> `kind.order()` ASC -> `name` ASC. When `include_referenced_types` is enabled, appends non-builtin types referenced transitively through matched operation input objects plus result type and 1 level of result object fields (`referenced-by:<op>`), bypassing `options.kinds`, deduplicated against direct matches, then truncated by `limit`.

### 3.5 Bounded Diagnostics, Two-Shape Envelope, and D12-Clean Error Taxonomy

- **`Diagnostics`**: `http_status: Option<u16>` (strictly `100..=599`, else dropped) and `provider_error_code: Option<u32>` (strictly `0..=99999`, else dropped). Serialized under `"extensions"` only when non-empty; never holds raw provider prose or secrets.
- **Two-Shape `Envelope` Classifier (`parse_cli_output(stdout, exit_code)`)**:
  - Always preserves `exit_code` and `raw_output = stdout`, and extracts `data` (treating `null` as `None`) and `extensions.requestId` first even on degraded output.
  - **Shape B** (command tools): boolean `ok` present, `errors` absent/null -> parses `error` object (`message`, optional `code`, bounded `extensions`); `ok: false` without `error` -> `"unknown error"`; non-object `error` -> degrades to raw stdout.
  - **Shape A** (GraphQL tools): no `ok`, no `error`, and (`data` key present or non-null `errors`) -> parses `errors` array (`message`, `code` or `extensions.code`, stringified `path`, bounded `extensions`).
  - Invalid JSON, non-object JSON, null/non-bool `ok`, mixed Shape A + Shape B markers, non-array `errors`, or no markers -> degrades to single error `{ message: stdout }` (never silently reports an empty success).
- **Error Prose (D12)**: All `KitError` (`thiserror`) variants use D12-clean phrasing with zero occurrences of `"gateway"` (e.g., `"operation '<name>' is a command operation and requires argv encoding"`).

### 3.6 GraphQL Subset Runtime & Exact Resource Limits

| Limit Constant | Value | Enforcement Stages |
|---|---|---|
| `LIMIT_DOCUMENT_BYTES` | `262_144` (256 KiB) | Parser entry (`SYNTAX` at 1:1) |
| `LIMIT_TOKENS` | `20_000` | Lexer (comments included; `SYNTAX`) |
| `LIMIT_DEPTH` | `32` | Parser (`SYNTAX`), Validator budget & default cycle check (`RESOURCE_LIMIT`), Result budget (`RESOLVER_SHAPE`) |
| `LIMIT_SELECTIONS` | `1_000` | Parser (`SYNTAX`), Validator budget (`RESOURCE_LIMIT`) |
| `LIMIT_ROOT_FIELDS` | `64` | Parser (`SYNTAX`), Validator budget (`RESOURCE_LIMIT`) |
| `LIMIT_CONTAINER_ENTRIES` | `1_000` | Parser (`SYNTAX`), Validator AST + JSON variables (`RESOURCE_LIMIT`), Result budget (`RESOLVER_SHAPE`) |
| `LIMIT_INPUT_VALUE_NODES` | `10_000` | Cumulative across AST args (variables excluded to avoid double-counting) + variable defaults + supplied JSON variables + materialized catalog defaults (`RESOURCE_LIMIT`) |
| `LIMIT_RESOLVER_RESULT_NODES` | `10_000` | Pre-projection walk over ENTIRE resolver JSON result including unselected keys (`RESOLVER_SHAPE`) |
| `LIMIT_CONCURRENT_QUERY_RESOLVERS` | `8` | `tokio::sync::Semaphore` during query execution |

- **Supported Subset**: Single `query` (including shorthand `{ ... }`) or `mutation`. Explicitly rejects `subscription`, `fragment`/`...`, multiple operations, trailing tokens, `@` directives, and `__schema`/`__type`/`__typename` introspection with fixed syntax errors.
- **Deterministic Validation Order** (first failure wins):
  1. Cumulative budget pass (`RESOURCE_LIMIT`, reporting each limit's own exact maximum via typed `ResourceLimitKind`, fixing `vemna`'s `gql_coerce.go` misreporting bug).
  2. Direct AST checks: `DUPLICATE_VARIABLE`, root `DUPLICATE_ALIAS`, `DUPLICATE_ARGUMENT`.
  3. Root lookup (`UNKNOWN_FIELD`).
  4. `MULTIPLE_MUTATIONS` if mutation selects `> 1` root field.
  5. Nested field arguments (`INVALID_SELECTION`).
  6. Variable checks (sorted deterministic order): `UNKNOWN_VARIABLE`, `UNUSED_VARIABLE`, `UNDECLARED_VARIABLE`, `MISSING_VARIABLE`, `VARIABLE_TYPE`.
  7. Per root field: `UNKNOWN_ARGUMENT`, variable/argument type compatibility, literal coercion (GraphQL-standard enum literal rule preserved; JSON/custom scalar object literals accepted), catalog default materialization with recursive cycle guard (`depth`) and cumulative `input_nodes` budget check, `MISSING_ARGUMENT`, missing result (`UNKNOWN_FIELD`), recursive selection check (`INVALID_SELECTION`, `DUPLICATE_ALIAS`).
- **Execution & Exit Code Partition**:
  - Parse/validation/budget error -> exit `2`, `data: null`, 1 error.
  - Capability denied -> exit `1`, `data: null`, `>= 1` `CAPABILITY_DENIED` errors, 0 resolvers invoked.
  - Mutation executes its single root field sequentially; query executes root fields with concurrency `<= 8` and reassembles results in exact document order.
  - Pre-projection budget walks ALL nodes (selected and unselected) and rejects non-finite floats or over-limit payloads with `RESOLVER_SHAPE`.
  - Non-published resolver errors are masked as `RESOLVER_ERROR` / `"resolver failed"` (no internal detail leak).
  - Exit `0` iff 0 errors; exit `1` if `>= 1` field/projection errors (partial data preserved with `null` at failed keys).

---

## 4. Subsystem 3: OAuth 2.0 and Google Authentication (`noko-oauth`, `noko-google-auth`)

### 4.1 Pure OAuth 2.0 Mechanisms (`noko-oauth`)

Holds zero provider URLs, zero tool error codes, and zero process-environment reads:

- **PKCE (RFC 7636 S256) & CSRF `state`**: Fallible CSPRNG via `rand_core` `=0.9.5` (`os_rng` feature) through `&mut impl rand_core::TryRngCore` (production entrypoints pass `&mut rand_core::OsRng`; tests inject deterministic `RngCore`/`TryRngCore` or failing `TryRngCore` doubles). Generates unpadded base64url verifiers (32 or 48 bytes) and 32-byte CSRF state; `S256` challenge only via `ring::digest::SHA256` (`plain` never emitted). Any entropy failure returns `Err(OAuthError::Entropy(_))` before verifier or state publication with zero weak-randomness fallback.
- **Form & Query Codecs**: Strict RFC 3986 percent-encoding (`%20` for space, never `+`), sorted deterministic form bodies (`authorization_code` and `refresh_token` grant builders omitting empty `client_secret`), ordered query items preserving duplicates, bare keys, and literal `+`, while strictly rejecting malformed percent-escapes and non-origin-form request targets (dropping Foundation `URLComponents` quirks under D15/D19).
- **Async Loopback Callback Listener (`LoopbackListener`)**:
  - Accepts only literal IPv4 (default restricted to `127.0.0.0/8`, opt-in `allow_non_loopback` for reverse-proxy listeners) or `::1`; rejects hostnames and IPv6 zones; `port: 0` binds ephemeral port; sets `SO_REUSEADDR`.
  - Reads HTTP request head up to `max_request_bytes` (`16_384` for Google tools, `8_192` for Wrike) until `\r\n\r\n`, never reading request body; validates UTF-8, strictly 3 tokens (`GET`, target, `HTTP/1.1` or `HTTP/1.0`).
  - Returns `(CallbackConn, Result<CallbackRequest, RequestError>)` so callers can answer HTTP `400` (`Connection: close`) before closing on malformed requests. Bounded by monotonic `Clock` + `CancellationToken`.
- **Token Endpoint POST (`post_form`)**: `application/x-www-form-urlencoded`, optional `Accept: application/json`, bounded response body (1 MiB), MUST use an `HttpTransport` with redirects strictly refused (`Policy::none()`). Scrubs `code`, `code_verifier`, `refresh_token`, `client_secret`, and `access_token` from all error text.
- **Platform Browser Opener (`BrowserOpener`)**:
  - Validates URL starts with `https://` or `http://`.
  - macOS: `/usr/bin/open`; Linux: `xdg-open` resolved on caller-supplied `EnvMap["PATH"]` (never `std::env`); other platforms: `OAuthError::BrowserUnavailable`.
  - Argv-only launch passing explicit desktop `EnvMap` from composition root (closing `vemna`'s `InheritEnv` ledger gap), waits `500ms` launch grace then detaches. `present()` opens browser or writes `<url>\n` to live `ProgressWriter` when `--no-open` is set.

### 4.2 Google Authentication (`noko-google-auth`)

- **Product & Scope Registry (`GoogleProduct`, `#[non_exhaustive]`)**:
  - Covers all 9 shared bootstrap products (`calendar`, `gmail`, `docs`, `sheets`, `drive`, `analytics`, `marketing` [sub-products `google-ads`, `adsense`, `admob`, `analytics-data`, `search-console` with exact role restrictions], `ocr`, `service`) plus `youtube` (uses shared callback/OAuth primitives without `gcloud` bootstrap).
  - Exact per-role OAuth scopes preserved from `vemna/internal/googleauth/product.go` and `youtube/core/oauth.go`. `gcloud` login always appends `https://www.googleapis.com/auth/cloud-platform` when missing.
  - `GoogleProduct` maps both canonical `NOKO_*` env prefixes and legacy `*_GATEWAY_*` fallbacks + legacy XDG directory names strictly inside `env.rs`.
- **Credential Precedence, Revocation Sentinel & Refresh Margin**:
  - Directly implements `NokoSpec.Common.GoogleTokenSource`:
    1. **`Explicit`**: any external env var present (`ACCESS_TOKEN`, `TOKEN_STORE_JSON`, `TOKEN_STORE_PATH`, `SERVICE_ACCOUNT_JSON`, `SERVICE_ACCOUNT_PATH` at product or `CREDENTIAL_<PROFILE>_` scope, including legacy `GOOGLE_DOCUMENTS_GATEWAY_` for docs/sheets/drive; presence counts even when empty). External credentials are NEVER modified or deleted by `logout`.
    2. **`Stored`**: active `gcloud` provider binding (`provider.json`) or native XDG state vault token.
    3. **`Legacy` guarded by `!revoked`**: pre-XDG legacy token path, permanently excluded once the sibling `.migration-complete` / revocation sentinel exists (written on migration AND on `Delete`/`logout`/`revoke`, proving logout never resurrects stale legacy tokens).
    4. **`None`**: returns `AUTH_REQUIRED` (exit code `4`).
  - **Proactive refresh margin**: `60` seconds (`expires_at <= now + 60`), protected by in-process singleflight (`tokio::sync::Mutex` per profile) + cross-process advisory `flock` on `<token_path>.lock` with post-lock freshness re-check.
- **Private XDG Storage Security**:
  - `ProfileName` newtype: `1..=128` ASCII `[A-Za-z0-9_-]`, rejecting `.` and `..`.
  - XDG paths require absolute `HOME` / `XDG_CONFIG_HOME` / `XDG_STATE_HOME`.
  - `create_private_dir` (matching `vemna/internal/fsafe/private.go:65-105`):
    - **Ancestor traversal**: walks component-by-component from `/` using `openat(O_DIRECTORY | O_NOFOLLOW)`, tolerating ONLY root-owned `/var` and `/tmp` platform symlinks on macOS and refusing all other symlinks or non-directories along the walk. Existing ancestor directories (e.g., `/Users` `root:0755`, `/home` `root:0755`, `/Users/<user>` `0755`) are traversed without requiring `euid` ownership or `0700` mode, and their permissions are NEVER modified.
    - **Creation**: any missing component from the first absent segment through the leaf is created with mode `0700`.
    - **Final credential directory check**: ownership (`uid == euid`) and strict privacy (`mode & 0o077 == 0`) are enforced via `fstat` on the **final credential directory descriptor**.
    - **Acceptance / refusal cases**: (1) `0700` user-owned leaf beneath normal `0755` ancestors -> accepted; (2) final directory with group/other permission bits (e.g. `0755`) or wrong owner -> rejected; (3) disallowed symlink at any ancestor or leaf -> rejected.
  - `private_read`: pinned-directory `openat(O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)`, verifies regular file, `uid == euid`, owner-only permissions (`mode & 0o077 == 0`, accepting readable owner-only modes such as `0400` and `0600` via `OwnerCheck { allowed_perm: None }`), metadata `size <= 1_048_576` bytes (`1 MiB`), and streams from that SAME verified FD with a `1_048_577`-byte cap (`Read::take(1_048_577)`), rejecting `> 1_048_576` bytes before returning or parsing credentials.
  - `private_write`: rejects outgoing payloads `> 1_048_576` bytes (`1 MiB`) before touching disk (preserving any prior credential intact); pins and validates the final private directory once (via `create_private_dir` semantics with `fstat` + `uid == euid` + `mode & 0o077 == 0`); validates any existing target through that SAME pinned directory FD (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, regular file, `uid == euid`, `mode & 0o077 == 0` via `allowed_perm: None`, `<= 1_048_576` bytes); creates a temp file (`O_CREAT | O_EXCL | O_NOFOLLOW`, `0600`) in that SAME pinned directory, enforces exact mode `0600` on the open temp FD via `rustix::fs::fchmod` (independent of inherited `umask`, without mutating process `umask`), writes `data`, `fsync`s temp, fails closed on directory-identity replacement (`(dev, ino)` mismatch) without publishing, then executes atomic `renameat` and `fsync` on the pinned directory (unlinking temp and preserving the prior credential on any pre-publication failure including `fchmod`).
  - Config resolution: product XDG config dir first, then shared `service` dir, preserving the callback isolation rule (non-`service` product with its own `oauth-client.json` or env client NEVER falls back to shared `service` `oauth-callback.json`).
- **Fail-Closed Client Endpoint, Redirect, & Callback Validation**:
  - **Two Distinct Google OAuth Client Input Contracts** (keeping `noko-oauth` provider-neutral):
    1. **Full Client Schema (`clients register` before persistence AND native OAuth flows before any network I/O)**:
       - Root JSON must be an object containing **exclusively** either `"installed"` or `"web"` (never both, never neither; `null` counts as present and fails).
       - Non-empty `"client_id"`.
       - **`"auth_uri"`** MUST strictly equal one of the two Google authorization URLs: `https://accounts.google.com/o/oauth2/auth` or `https://accounts.google.com/o/oauth2/v2/auth`.
       - **`"token_uri"`** MUST strictly equal `https://oauth2.googleapis.com/token`.
       - Missing, empty, or foreign `"auth_uri"` / `"token_uri"` (including any other HTTPS host or path) MUST be rejected with a configuration error before saving configuration or passing endpoints to `noko-oauth`.
       - Non-empty `"redirect_uris"` array where every entry passes `ValidatedRedirectUri`.
    2. **Desktop Client Input for `gcloud` Login (`auth login --provider gcloud` on products requiring a custom client, i.e., all products except `service` and `ocr`)**:
       - Accepts either a full registered Desktop (`"installed"`) client OR a minimal Desktop client document `{"installed": {"client_id": "<non-empty>"}}` (from product/profile `OAUTH_CLIENT_JSON` or `OAUTH_CLIENT_PATH`, never both simultaneously, `<= 1 MiB`), matching `vemna/internal/googleauth/env.go:119-160` and `upstream_test.go:277-299`.
       - Rejects non-Desktop (`"web"`-only or missing `"installed"`), empty/missing `"client_id"`, or oversized (`> 1 MiB`) inputs before writing `--client-id-file` or invoking `gcloud`.
       - If `"auth_uri"` or `"token_uri"` is explicitly supplied in the Desktop JSON, it MUST still satisfy the exact Google endpoint allowlist above (`auth_uri` in the two Google authorization URLs; `token_uri == https://oauth2.googleapis.com/token`); any foreign or non-string explicit endpoint is rejected before persistence or subprocess launch.
  - `ValidatedRedirectUri`: `Https(Url) | HttpLoopback(Url)` — `<= 2048` bytes, no `%`, no userinfo, no query, no fragment, valid port `1..=65535`, printable ASCII path `33..=126`.
  - `OAuthClientConfig`: `Installed { .. }` (requires `HttpLoopback` redirect) | `Web { client_secret: SecretString, .. }` (requires non-empty `client_secret` and exact match in registered `redirect_uris`, making missing web secret unrepresentable).
  - `CallbackServer`: validates path, non-duplicate query keys, exact `state`, XOR of `code` and `error`, Google issuer `https://accounts.google.com` when `iss` present, strict allowlist of query params, and strict printable ASCII result (`33..=126` / `0x21..=0x7E`, fixing `vemna/internal/googleauth/callback.go:65` which admitted bytes `128..=255`) `<= 8192` bytes BEFORE sending HTTP `200`; answers invalid/stray probes with HTTP `400` up to 32 rejections (unified for both `CallbackServer` and plain loopback flows under D15/D19/D21).
- **`gcloud` CLI Runner & 17-Step CLI Bootstrap**:
  - Executable: canonical `NOKO_GOOGLE_GCLOUD_PATH` (fallback `GOOGLE_GATEWAY_GCLOUD_PATH`, must be absolute and executable) else `gcloud` on `EnvMap["PATH"]`, argv-only.
  - Isolated env sets `CLOUDSDK_CONFIG=<profile-dir>/gcloud`, `CLOUDSDK_CORE_LOG_HTTP=false`, `CLOUDSDK_CORE_VERBOSITY=warning`, and removes `GOOGLE_APPLICATION_CREDENTIALS` and `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`.
  - Non-interactive (`print-access-token`, `revoke`): 30s timeout, 8,192-byte stdout cap (draining excess), process-group `SIGTERM` -> 2s -> `SIGKILL`, captured stdout never included in errors.
  - Interactive (`login`): inherits real TTY FDs (`stdout` & `stderr` routed to host `stderr`, preserving structured JSON on host `stdout`) in foreground process group to avoid `SIGTTIN`, or mutex-serialized pipes when hosted in-process.
  - `Bootstrap::prepare` preserves the exact 17-step decision order anchored to `vemna/internal/googleauth/bootstrap.go:72-194` (`clients register`, `--provider` help/options, early callback validation, `gcloud` login/revoke/status/refresh/token injection, local-only `logout` preserving external credentials, obsolete-file deferred cleanup on exit 0 only). Specifically, on the stored `gcloud` revoke path (step 13, reached only when a stored `provider.json` binding exists and no explicit external credential takes precedence):
    - Requires an explicitly selected profile via one of the accepted profile aliases (`--credential`, `--profile`, or `--oauth-profile`; repeating profile flags fails with `"Select one credential/profile"`). Omitting explicit profile selection fails closed before spawning `gcloud` (`"auth revoke requires an explicit --credential or --profile"`, zero `gcloud` calls).
    - For the five guarded products (`gmail`, `docs`, `sheets`, `drive`, `ocr`), ALSO requires an exact `--confirm-credential <profile>` matching the selected profile before spawning `gcloud` (`"auth revoke requires an exact --confirm-credential"`, zero `gcloud` calls).
    - Runs `gcloud auth application-default revoke --quiet` exclusively against the selected profile's isolated `CLOUDSDK_CONFIG` store (`<profile-dir>/gcloud`, never the user's ambient gcloud config or external credentials) and removes `provider.json` ONLY after `gcloud` revoke exits `0`.
  - `BootstrapMiddleware` wraps any `Runner`, propagating caller `cancel` and optional pull-based `stdin` through `Bootstrap::prepare` and `next.run(...)`, and emits `exit 4` + `AUTH_REQUIRED` JSON envelope on stderr using clean D12 prose (`"Authentication configuration failed"`).
- **HTTP Auth & `WriteRetry`-Compliant Refresh Middleware**:
  - Injects `Authorization: Bearer <token>`, disables redirects (`Policy::none()`), and tracks dispatch stage (`beforeSend | sending | response` + `bytes_written`) per `NokoSpec.Common.WriteRetry`:
    - Any transport error with `bytes_written == true` returns `.unknown` and **never retries** (`written_never_retries`).
    - Pre-connection transport errors retry only when `safe_method == true` (or explicit pre-dispatch policy).
    - HTTP `401 Unauthorized` (server rejected auth before handler execution) allows at most **one** reactive force-refresh + replay iff: (1) credential source is refreshable (never static explicit env token), (2) request body is replayable, and (3) policy allows auth-rejection replay. A second `401` fails immediately with `AuthRequired`.

---

## 5. Subsystem 4: AI Agents Runtime, Drivers, Utilities, Embedding, and CLI (`noko-ai-agents`)

### 5.1 Core Types, Vendor Catalog, Provider Routing, and Policy Resolution

- **Protocol Version**: `AGENT_PROTOCOL_VERSION = "1.0"` (checked by `Execute`, `Readiness`, `Models`, `SubscriptionUsage`, `Transcribe`; distinct from ACP v1/v2).
- **Vendor Enum (all 9 vendors, ordered)**:
  - **CLI (`is_cli() == true`)**: `ClaudeCode` (`claude-code`, default `claude`), `Codex` (`codex`, default `codex`), `Cursor` (`cursor`, default `cursor-agent`), `Antigravity` (`antigravity`, default `agy`).
  - **API (`is_cli() == false`)**: `CursorApi` (`cursor-api`), `OpenAi` (`openai`), `Anthropic` (`anthropic`), `Gemini` (`gemini`), `OpenRouter` (`openrouter`).
  - Capability predicates (total over `Vendor`): `supports_mcp` (`ClaudeCode | Codex`), `supports_models` (`!is_cli()`), `supports_usage` (`ClaudeCode | Codex`), `supports_transcription` (`OpenAi | Gemini | OpenRouter`).
- **Provider Configuration & Routing**:
  - `ProviderConfiguration { name, base_url, api_key_env: Option<EnvVarName> }`: validated in order `name` (`^[a-z0-9][a-z0-9_-]*$`, len `1..=64`), `base_url` (HTTPS or loopback-only HTTP `localhost`/`127.0.0.1`/`::1`, no userinfo/query/fragment, valid UTS 46 / Punycode host), `api_key_env` (valid env var identifier and not in reserved runtime env names).
  - Bare `--base-url` without `--provider-name` on `codex` or `claude-code` selects implicit provider `"custom"` and model `"custom"`.
  - Built-in OpenRouter presets: `https://openrouter.ai/api/v1` (Codex) and `https://openrouter.ai/api` (Claude Code), default env `OPENROUTER_API_KEY`.
  - `codex_configuration_overrides(provider)` emits ordered `-c` strings (`model_provider`, `.name`, `.base_url`, optional `.env_key` — never secret values).
  - `claude_code_environment(provider, env)` returns redacted `ChildEnvironment` setting `ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN` (error naming var only if empty/missing), and clearing `ANTHROPIC_API_KEY=""` unless `api_key_env == "ANTHROPIC_API_KEY"`.
- **Tool-Policy Presets & Template Resolution (carried from `RielaCore`)**:
  - Presets: `NoTools`, `WebSearch`. Support matrix: both for `codex-agent`, `claude-code-agent`, `official-openai`, `official-anthropic`, `official-gemini`; `NoTools` only for `official-cursor`; neither for `cursor-cli-agent`, `antigravity-agent`, or `(WebSearch, official-cursor)`.
  - `codex_preset_arguments(preset, session_reuse, keep_client_mcp)`: emits `--ignore-user-config`, `--ignore-rules`, `--strict-config`, `-c web_search="disabled"|"live"`, `-c tools.experimental_request_user_input.enabled=false`, `-c tools.update_plan.enabled=false`, `-c mcp_servers={}` (omitted only when `NoTools && keep_client_mcp`), `--skip-git-repo-check`, `--ephemeral` (only when `!session_reuse`), and `--disable <f>` for all 18 disabled features (`apps`, `auth_elicitation`, `browser_annotation_api`, `browser_use`, `browser_use_external`, `browser_use_full_cdp_access`, `computer_use`, `goals`, `image_generation`, `in_app_browser`, `memories`, `plugin_sharing`, `plugins`, `remote_plugin`, `shell_tool`, `unified_exec`, `unified_exec_tty`, `view_image`).
  - `claude_preset_arguments(preset, keep_client_mcp)`: emits `--tools ""|"WebSearch"`, optional `--allowedTools WebSearch`, `--strict-mcp-config`, optional `--mcp-config '{"mcpServers":{}}'`, `--disable-slash-commands`, `--setting-sources ""`.
  - Trusted-variable template resolution (matching `riela/Sources/RielaCore/AgentToolPolicyResolution.swift:34-65`): tool-policy argument templates may bind ONLY author/operator-controlled `node_variables` and `workflow_input` (`runtimeVariables.*`), NEVER upstream model/step output. Before rendering or vendor dispatch, every referenced template path MUST resolve in the trusted source to a **present, non-null** value; any missing key or `null` value MUST fail closed with `TemplateResolutionFailed` (never substituting an empty string or falling back to a default). If the same path resolves to a different value in the merged prompt variables (upstream step output shadowing), fail closed with `PolicyBlocked`. All rendered arguments (literal or templated) reject NUL bytes and length `> 65_536` UTF-8 bytes (`InvalidInput`); literal arguments with zero template references pass through without injection checks; templated arguments additionally reject injected `\n`/`\r` (not present in the raw template) and `{{...` templates rendering to a leading `-` option (`PolicyBlocked`).
- **Executor Contract & Readiness**:
  - Session-oriented `Executor::open_session(cfg, client_handle) -> Box<dyn Session>` where `Session` supports `prompt(turn_input, sink)`, `interrupt()`, `vendor_session_id()`, `close()`.
  - `ReadinessChecker::readiness(params)`: checks `ProtocolVersion` first (`unsupported protocol version`), then CLI executable lookup (`PATH` from `EnvMap`, ignoring empty segments) or API credential env var presence (non-empty, never exposing value).
- **MCP Pass-Through**:
  - v1 accepts stdio (`type` absent or `"stdio"`, non-empty `command`), silently ignoring servers on non-MCP vendors; v2 accepts ONLY `stdio` with absolute `command`, unique names, and rejects non-empty lists on unsupported vendors (`-32602`).
  - Renders `--mcp-config <json>` for Claude Code and `-c mcp_servers.<sanitized_key>.{command,args,env}=...` for Codex.

### 5.2 Core CLI and HTTP Drivers

- **Process Contract (`driver::proc`, `lineexchange`)**: Replaces C `GatewayProcessNative` with native Rust Unix process-group lifecycle (`setsid`/`setpgid`, `SIGTERM` -> grace -> `SIGKILL` on group, `128 + signal` exit codes, 16 MiB bounded output per stream, 2 KiB stderr tail on interactive children).
- **CLI Drivers (`cliturn`, `claudecode`, `cursor`)**:
  - One child process per turn; `Session` tracks `vendor_session_id` (updated only on completed turn); `interrupt()` returns `InterruptUnsupported` so caller cancels token and kills process group.
  - **Claude Code**: `claude -p --output-format stream-json --include-partial-messages --verbose [--resume <id>] --model <m> <args...> <mcp...>`, prompt on stdin, parses `stream_event`/`assistant`/`user`/`result`, `TodoWrite` -> `PlanEvent`, main-thread context usage, titles capped at 120 chars.
  - **Cursor CLI (`driver::cursor`) and `cursor-cli-agent` Adapter Handoff** (source-backed by `riela/Sources/RielaAdapters/AgentGatewayNodeAdapter.swift:788-913` and `AdapterUtilities.swift:122-138`):
    - Command: `cursor-agent --print --output-format stream-json [--resume <id>] --model <m> <args...> -- <system+prompt>`, empty stdin, parses `subtype == "delta"`, `result`/`text` snapshots, and `tool_call` activity events.
    - Workflow adapter handoff (owned by Phase 6 adapter; inputs accepted by `SessionConfig`):
      - Executable precedence: `node.variables["cursorExecutable"]` -> `NOKO_CURSOR_CLI_AGENT_EXECUTABLE` (legacy fallback `RIELA_CURSOR_CLI_AGENT_EXECUTABLE`) -> default `cursor-agent`.
      - Ordered vendor argv assembled by the adapter and forwarded verbatim in `SessionConfig.arguments`: `[--sandbox <agentSandbox>]` (when set), repeatable `[--image <path>]` (for resolved image paths), `agentToolPolicyArguments` (`policy.additionalArguments + policy.cursorArguments`), and `node.variables["cursorAdditionalArgs"]`.
      - Effort-suffix model resolution (matching `riela/Sources/RielaAdapters/AgentGatewayNodeAdapter.swift:893-913`): when `effort` is set, the model does NOT start with `composer-`, and the model contains `-` (otherwise returned unchanged), the adapter strips any trailing `-fast` (preserving it at the end) to form `base`, matches the GPT-5.5 family strictly as `base == "gpt-5.5" || base.starts_with("gpt-5.5-")` (`uses_extra_high`), and sets `requested = "extra-high"` when `effort == xhigh && uses_extra_high` else `effort.raw_value`:
        1. *Replacement first*: if `base` ends with `-extra-high` or its final `-`-delimited token is a recognized effort token (`none | low | medium | high | xhigh | max`), replace that suffix with `requested` (including for `effort == medium`, e.g., `claude-sonnet-4-high-fast` + `medium` -> `claude-sonnet-4-medium-fast`) and re-append any `-fast`.
        2. *Append second*: only when no recognized effort suffix was present, omit appending `medium` when `!uses_extra_high` (leaving e.g. `claude-sonnet-4-fast` unchanged); otherwise append `-{requested}` plus any `-fast` (e.g., `gpt-5.5-fast` + `medium` -> `gpt-5.5-medium-fast`, `gpt-5.5` + `xhigh` -> `gpt-5.5-extra-high`).
      - Session reuse: `--resume <vendor_session_id>` continues a CLI conversation across turns (updated on completed turns).
      - Restrictions: no MCP pass-through, no tool-policy preset expansion (`noTools`/`webSearch` rejected), no API model listing (`-32020`), no subscription usage (`-32040`).
- **HTTP Drivers (`httpturn`, `openai`, `anthropic`, `gemini`, `openrouter`, `cursorapi`)**:
  - Incremental SSE streaming on all platforms over `reqwest` (no redirects `Policy::none()`, no cookies, 60s idle timeout, 16 MiB line cap, 64 KiB error read, redacted 500-char excerpt `-32010`).
  - **Fail-Closed Retry Gate (`WriteRetry` Dispatch Certainty, D1-D13/D21)**: governed strictly by `NokoSpec.Common.WriteRetry.decide(stage, bytes_written, safe_method)` (`stage: BeforeSend | Sending | Response`, `bytes_written: bool`, `safe_method: bool` = explicit retry-safe classification) with bounded exponential backoff (`RetryPolicy` clamped to `max_attempts` in `1..=10`, delays in `0..=60_000ms`, delay `min(initial * 2^(attempt-1), max)`):
    1. *Verified pre-dispatch failure with explicit retry-safe classification* (`stage == BeforeSend && !bytes_written && safe_method`, e.g., DNS/connect/TLS failure before any request bytes are transmitted on an attempt explicitly classified retry-safe): returns `Decision::Retry` and retries up to `max_attempts` with bounded exponential backoff.
    2. *Pre-dispatch failure without explicit retry-safe classification* (`!bytes_written && !safe_method`): returns `Decision::Stop` (`unsafe_never_retries`) and fails closed (`-32010`) with **zero replay**.
    3. *Transport failure after possible transmission* (`bytes_written == true`, including a connection drop after sending a provider POST and before the first SSE event, or mid-stream): returns `Decision::Unknown` (`written_never_retries`) as an unknown-outcome failure (`-32010` / transport error) with **zero replay**, guaranteeing at most one POST is transmitted.
    4. *Received HTTP error response (`stage == Response`, including `408 | 409 | 429 | 500..=599` or any non-2xx)*: **zero response-stage replay** for all listed AI Agents POSTs (`decide .response false _ = .stop`, `decide .response true _ = .unknown`); fails closed (`-32010`) with no provider-specific response-stage replay exception (and never retries after any SSE event is emitted). `cursor-api` additionally enforces single-attempt execution (`safe_method = false`, zero retries even on pre-dispatch errors) and redirect refusal (`Policy::none()`).
  - Exact vendor endpoints & auth:
    - `openai`: `POST /responses`, `Bearer`, `previous_response_id` on reuse, `tools: [{type: "web_search"}]`, data-URL images (`<= 20 MiB`).
    - `anthropic`: `POST /messages`, `x-api-key` + `anthropic-version: 2023-06-01`, `max_tokens` default `4096`, `web_search_20250305`.
    - `gemini`: `POST /models/<m>:streamGenerateContent?alt=sse&key=<k>` (key redacted from all URLs/errors), leading user content for system prompt, `google_search`.
    - `openrouter`: `POST /chat/completions`, `Bearer`, `stream_options.include_usage`, `plugins: [{id: "web"}]`.
    - **`cursor-api` (`driver::cursorapi`, Cursor Cloud Agents)** (source-backed by `vemna/internal/aiagents/driver/cursorapi/request.go:13-48`, `driver.go:1-50`, and `AgentGatewayNodeAdapter.swift:947-958`):
      - Single non-streaming `POST <base>/agents` with `Basic base64("<key>:")` auth (`CURSOR_API_KEY` default) and **no retries**.
      - Typed options (`CursorApiOptions` on `SessionConfig`, populated by CLI flags `--cursor-*` or adapter env `CURSOR_REPOSITORY_URL`, `CURSOR_STARTING_REF`, `CURSOR_WORK_ON_CURRENT_BRANCH`, `CURSOR_AUTO_CREATE_PR`):
        - `repository_url: Option<String>` (non-empty) and optional `starting_ref: Option<String>` (non-empty) serialize into `"repos": [{"url": ..., "startingRef": ...?}]` (omitted if `repository_url` is absent/empty).
        - `work_on_current_branch: Option<bool>` and `auto_create_pr: Option<bool>`: `None` is omitted from JSON; **`Some(false)` MUST be serialized explicitly as `false`** (distinct from absence).
      - Execution & result handoff: `vendor_session_id` is NOT reused (every turn creates a new cloud agent); emits one `agent.created` snapshot event whose text is `result` when present else a summary of `id`/`status`/`latestRunId`/`url`, and returns `vendor_session_id = id` in `TurnResult`.
      - Restrictions: rejects image inputs and `web_search` with `-32602`; supports `noTools` preset only (rejects `webSearch`).

### 5.3 Codex App-Server Driver (Isolated Resume, Linked Sessions, Auth Write-Back)

There is NO `codex exec` path. Requires `codex-cli >= 0.172.0` (`-32601` from `thread/start` maps to `-32012`).

- **App-Server Transport (`driver::codex::appserver`)**:
  - One long-lived `codex app-server` child per executor session using `noko_acp::Conn` with `Dialect::codex_app_server()`.
  - Ingress filter drops non-JSON-RPC lines unanswered and logs redacted prefix; default 32 MiB line cap.
  - Handshake: `initialize {clientInfo}` -> `initialized` -> `thread/start` (new) or `thread/resume {threadId, excludeTurns: true}` (reuse).
  - Turn: `turn/start {threadId, input, model?, effort?, outputSchema?}` with system prompt prepended by `\n\n` and image inputs (`localImage` / `image` data URL). Interrupt sends `turn/interrupt {threadId, turnId}`.
  - Crash recovery: child exit mid-turn returns `-32012`; next `prompt()` respawns and calls `thread/resume` unless `--ephemeral`, in which case the session is permanently dead.
  - Notifications mapped inline in wire order (`Mapper::observe` records items synchronously so concurrent approval tasks find preceding items; command output deltas capped at 64 KiB streaming accumulation; reasoning snapshots suppressed if deltas seen).
  - Server requests handled concurrently on separate tasks (cancelled cleanly by `serverRequest/resolved`):
    - `item/commandExecution/requestApproval` (`denied` precedes `abort` so `reject` policy lets turn continue), `item/fileChange/requestApproval`, `item/permissions/requestApproval` (refusal sets `strictAutoReview: true`), `mcpServer/elicitation/request` (only `mode == "form"` + `_meta.codex_approval_kind == "mcp_tool_call"` prompts user; others declined), legacy `execCommandApproval`/`applyPatchApproval`, `item/tool/requestUserInput` (`{answers:{}}`), `item/tool/call` (`{success:false, contentItems:[]}`), unknown (`-32601`).
    - Cancelled / unknown option / error / `PermissionNone` ALWAYS yields refusal/cancel decision, never accept.
- **Total Argument Translation (`codex::translate`)**:
  - Translates `codex exec` style argv into app-server launch args, `ThreadStartParams`, `TurnDefaults`, and `private_home: bool`:
    - Provider overrides + MCP overrides + `-c`/`--config` (extracting `model_reasoning_effort` into `turn.effort`), `--enable`/`--disable`/`--strict-config`, `-s`/`--sandbox`, `-a`/`--ask-for-approval` (`on-failure` rejected), `--full-auto`, `--dangerously-bypass-approvals-and-sandbox`, `-p`/`--profile`, `-i`/`--image`, `-m`/`--model`, `-C`/`--cd`, `--output-schema <file>` (read & validated JSON).
    - `--ignore-user-config` or `--ignore-rules` sets `private_home = true`.
    - `--ephemeral` sets `thread.ephemeral = true`; combined with `vendor_session_id` (resume) -> rejected `-32602`.
    - Explicit no-ops: `--skip-git-repo-check`, `--json`, `--color`.
    - Every other flag or positional argument -> `-32602` (naming flag only, never value).
    - Default approval policy: when no approval flag/config was supplied and `permissions != Ask`, sets `approvalPolicy = "never"`.
- **Isolated `CODEX_HOME`, Linked Sessions, Private File-Backed Auth Staging, and Guarded Write-Back**:
  - `user_home` resolved from `EnvMap["CODEX_HOME"]` else `<EnvMap["HOME"]>/.codex`.
  - Provisioning creates a `0700` directory (`noko-codex-home-*`) inside a pinned private container and verifies `initialize.codexHome` matches it.
  - **Private file-backed credential staging & baseline fingerprint (no writable `auth.json` symlink)**:
    - `noko` **NEVER** symlinks `user_home/auth.json` into `private_home` (closing the upstream write-through hole where in-place child rewrites bypassed the lock and baseline check).
    - `AuthRequired` (default; missing `<user_home>/auth.json` -> `-32602 ErrAuthFileNotFound`) vs `AuthOptional` (when custom provider `base_url` is set; authenticates via `env_key` and leaves `<private_home>/auth.json` absent if no shared file exists).
    - When `user_home/auth.json` is present, provisioning reads it via pinned `private_read` (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK`, regular file, `uid == euid`, `mode & 0o077 == 0`, size `<= 1 MiB`), stages a **private `0600` regular copy** at `<private_home>/auth.json`, and records only the non-secret baseline SHA-256 content digest `b` (never retaining plaintext credentials in memory).
    - All child credential updates — whether Codex writes `<private_home>/auth.json` **in place** or replaces it via **atomic rename** — stay strictly confined inside `private_home` and leave shared `user_home/auth.json` untouched until guarded publication at cleanup.
  - **Linked entries (strict allowlist; every target verified inside `user_home`)**:
    - When **non-ephemeral**: `sessions` (created `0700` under `user_home` if absent), plus `session_index.jsonl` and `thread-writer-locks` if present (`lstat`).
    - When **`--ephemeral`**: thread storage links are **omitted** so ephemeral sessions remain strictly throwaway.
    - **Strictly excluded (never linked)**: `auth.json` (staged privately as a regular file, never linked), `config.toml`, `rules`, `AGENTS.md`, `prompts`, `skills`, `plugins`, and SQLite state files (`state_*.sqlite`, `thread_history_*.sqlite`, `sqlite/`).
  - **Cleanup, Guarded Publication, & Durability Confirmation Invariant**:
    1. Inspect `<private_home>/auth.json` with `lstat` (no follow):
       - No `auth_target` (`AuthOptional` without staged credential) or `ENOENT` (child sign-out): no write-back; proceed to unlink session symlinks and remove `private_home`.
       - **Trusted source boundary**: ONLY a private regular file inside `private_home` — opened with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK`, verified via `fstat` as regular file, `uid == euid`, `mode & 0o077 == 0`, `nlink == 1`, size `<= 1 MiB`, and parsed as a valid non-empty JSON object — is eligible. Any symlink (to anywhere), non-regular file, wrong-owner/non-private file, over-size file, or invalid JSON is **refused** without following or writing back (`HomeKept { dir, reason: UntrustedSource }`).
       - Compute candidate SHA-256 digest `r` of the validated staged file:
         - If `r == baseline` (`b`): the child did not change credentials -> no write-back needed; remove `private_home`.
         - If `r != baseline` (`b`) — covering BOTH in-place child rewrites and atomic-rename child replacements identically — enter guarded publication under lock:
       - **Pinned destination, coordination precondition, serialized conflict check, & durability confirmation**:
         - Open `user_home` through a pinned `fsafe` root (`PinResolvedBase`, canonicalized path) and unconditionally create/open and acquire an exclusive cross-process `flock` (5s timeout) on a **stable Noko-owned coordination lock** keyed by canonical `user_home` (stored under Noko's `0700` state lock directory as `codex-auth-<sha256(canonical_user_home)>.lock`, mode `0600`, keeping `user_home` itself free of unexpected files). This unconditionally serializes all concurrent Noko isolated closes targeting the same `user_home`.
         - **Shared-writer coordination precondition**: merely checking *already-existing* vendor lock files leaves a check-then-rename window if an external shared-home Codex writer later creates/acquires a lock absent at lookup and replaces `baseline` with `E` before Noko's `renameat`. Therefore, publishing a changed credential (`r != b`) into a shared-writer `user_home` is permitted **ONLY when external-writer coordination is established and held across the entire inspect -> digest-compare -> publish -> durability-confirm critical section**:
           - Either the owner-verified vendor synchronization lock protocol from Section 8.2 item 2(b) (confirmed to use a stable lock path created/opened and held exclusively across inspect through rename without inode replacement/unlinking) is acquired and held in deterministic order alongside the Noko lock,
           - OR the caller explicitly designates the `user_home` as Noko-exclusive (no concurrent external shared-home writers).
           - **Fail closed when coordination cannot be established**: if shared-writer coordination is unverified/unavailable, a vendor lock path is non-regular/untrusted, or lock acquisition times out, `noko` MUST NOT publish over `user_home/auth.json`; it leaves shared `user_home/auth.json` untouched (preserving any external refresh `E`), retains `private_home`, and returns `CodexError::HomeKept { dir, reason: CoordinationUnavailable }` (or `LockFailed`).
         - Holding the required lock(s) across the **entire** inspect -> compare -> publish -> durability-confirm critical section, inspect live `user_home/auth.json` (`live_digest`):
           - **Uncontested (`live_digest == baseline`)**: attempt atomic publication (`0600` temp file `O_CREAT | O_EXCL | O_NOFOLLOW` -> `fsync(temp)` -> `renameat` -> `fsync(user_home_dir)`), distinguishing three outcomes:
             1. `FailedBeforePublish`: failure before `renameat` (temp unlinked; `user_home/auth.json` stays at `baseline`, leaving `baseline` eligible for retries or competing sessions) -> preserve `private_home`, return `HomeKept { dir, reason: WriteFailed }`.
             2. `PublishedUnconfirmed`: `renameat` succeeded (making `r` visible at `user_home/auth.json`), but post-rename durability confirmation (`fsync(user_home_dir)`) failed -> **preserve `private_home`** (never delete the recovery copy before durability is confirmed), return `HomeKept { dir, reason: DurabilityUnconfirmed }`.
             3. `Durable`: `renameat` and `fsync(user_home_dir)` both succeeded -> log the write-back event without content and remove `private_home`.
           - **Destination already matches candidate (`live_digest == r`)**: a prior close may have succeeded at `renameat` and failed before `fsync(user_home_dir)` (`PublishedUnconfirmed`), so matching bytes alone MUST NOT remove `private_home`. Under the lock(s), confirm durability via `fsync` on the pinned `user_home/auth.json` FD and `fsync` on the pinned `user_home` directory FD:
             1. Durability confirmation succeeds (`SyncResult::Ok`) -> remove `private_home` (`confirmAndRemove`).
             2. Durability confirmation fails (`SyncResult::Failed`) -> **preserve `private_home`** and return `HomeKept { dir, reason: DurabilityUnconfirmed }`.
           - **Destination conflict (`live_digest != baseline && live_digest != r`)**: whether caused by another durable close, a `PublishedUnconfirmed` close for a different candidate, or an external refresh -> **refuse overwrite**, leave shared `user_home/auth.json` untouched, preserve `private_home`, and return retryable `CodexError::HomeKept { dir, reason: DestinationConflict }`.
       - **Fail-Safe Credential Preservation**: On ANY refused source, unavailable coordination, conflict, lock acquisition/timeout failure, pre-rename read/validation/write error, or post-rename/retry durability confirmation failure, **DO NOT delete `private_home`**; return `CodexError::HomeKept { dir, reason }` (naming dir and reason, NEVER file content). Cleanup remains idempotent/retryable; `HomeKept` propagates unwrapped through `Session::close`, `Agent::close`, `inproc::Host::close`, and CLI stderr.
       - **Required regression matrix**:
         1. Unchanged staged `auth.json` (`r == b`), both when shared `user_home/auth.json` is still `b` AND when an external writer refreshed shared `user_home/auth.json` to `E != b` -> no write-back, externally refreshed shared auth `E` preserved untouched, `private_home` removed (`noWriteRemove`).
         2. Absent staged `auth.json` (sign-out) or `AuthOptional` with no shared file -> no write-back, home removed.
         3. Valid `0600` staged update (`r != b`) via **in-place rewrite** AND via **atomic rename**, with verified coordination, unchanged destination (`live == b`), and durable write -> atomic `0600` write-back + dir `fsync`, home removed.
         4. Untrusted symlink or non-private/invalid staged source -> refused, shared auth untouched, `HomeKept(UntrustedSource)`.
         5. Shared `user_home/auth.json` modified externally before close -> refused for BOTH in-place and atomic-rename child updates, newer shared auth preserved, `HomeKept(DestinationConflict)`.
         6. **Simultaneous two-process Noko close (Noko-exclusive home, vendor locks absent)** from baseline `b` with `R1 != b` and `R2 != R1`, exercised for BOTH in-place and rename child writes -> shared `user_home/auth.json` stays untouched during execution; serialized under the Noko coordination lock, Close 1 publishes `R1` and removes its home (on durable commit), while Close 2 observes `DestinationConflict`, preserves `R1`, retains its home, and returns `HomeKept(DestinationConflict)`.
         7. **Post-rename `fsync(user_home_dir)` failure (`PublishedUnconfirmed`)**: (a) Close 1 leaves `R1` visible, keeps its home, and returns `HomeKept(DurabilityUnconfirmed)`; (b) retrying Close 1 (`R1`) while durability `fsync` still fails keeps its home (`HomeKept(DurabilityUnconfirmed)`); (c) retrying Close 1 (`R1`) once durability `fsync` succeeds removes its home (`confirmAndRemove`); (d) a competing Close 2 with `R2 != R1` arriving after `PublishedUnconfirmed` observes `DestinationConflict`, leaves `R1` untouched, keeps its home, and returns `HomeKept(DestinationConflict)`.
         8. **Pre-rename failure (`FailedBeforePublish`)**: shared `auth.json` stays at `b`, Close 1 keeps its home (`HomeKept(WriteFailed)`), and a subsequent retry or Close 2 (`R2 != b`) observes unchanged baseline `b` and evaluates the normal baseline rule.
         9. **Intervening shared-home external writer**: (a) when shared-writer coordination is unverified/unavailable (e.g., vendor lock absent at lookup and uncoordinated), isolated close refuses publication, preserves any external refresh `E` and recovery copy `R`, and returns `HomeKept(CoordinationUnavailable)`; (b) when verified shared-writer coordination is established and held across inspect -> compare -> publish -> confirm, an external writer publishing `E` serializes either strictly before (causing Noko to observe `live_digest == E != b` -> `HomeKept(DestinationConflict)`, preserving `E` and `R`) or strictly after (operating on published `R`, never clobbered mid-check).
    2. Unlink every session symlink individually before removing the private home container so targets inside `user_home` are NEVER modified or deleted.

### 5.4 Antigravity (`agy`) CLI Driver

Incorporates upstream `agent-gateway` commit `54bd7dc` and the `riela` `delta-agy.md` specification:

- **Vendor**: `Vendor::Antigravity` (`"antigravity"`, `is_cli() == true`), ordered immediately after `Cursor`.
- **Executable**: default `agy`; env override `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` (legacy fallback `RIELA_ANTIGRAVITY_AGENT_EXECUTABLE`).
- **Command**: `agy --output-format stream-json [--resume <id>] [--model <m>] <caller args...> -p=<prompt>` (prompt is a single `-p=<prompt>` argv element; empty stdin; empty env additions).
- **Capabilities**: CLI readiness via executable lookup; NO MCP pass-through; NO API model listing (`-32020`); NO subscription usage (`-32040`); pricing lookup uses Gemini key order (`["gemini/<model>", "<model>"]`); tool-policy presets unsupported (grouped with Cursor CLI).
- **Event & Activity Parsing**:
  - Event kind from `"event"` (fallback `"type"`), session ID from `"conversation_id"`.
  - `step_update`: `step_type == "agent_response"` -> `text_delta`; reasoning -> `thinking_delta` or `thought_delta`; `usage`; `step_type == "tool"` -> tool call (`tool_call_id` or `step-<index>`, `tool_info.parameters`/`output`, status mapping `DONE|COMPLETED -> completed`, `ERROR|FAILED -> failed`, `ACTIVE|RUNNING -> in_progress`, else `pending`, title/location from `Path`/`path` and `CommandLine`/`command`, tool kind mapping `read|edit|execute|search|fetch|other`).
  - `result`: emits `response` snapshot UNLESS `status == "ERROR"`, plus `usage`.
- **Workflow Adapter Contract** (for Phase 6 consumer plans): backend `antigravity-agent`, executable override key `antigravityExecutable` (env fallback `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` -> `RIELA_ANTIGRAVITY_AGENT_EXECUTABLE`), policy field `antigravityArguments` (omitted when empty), node variable `antigravityAdditionalArgs`, adapter args `--disable-slash-commands`, `--effort <e>`, sandbox args (read-only: `--sandbox --dangerously-skip-permissions`; workspace-write: `--mode accept-edits --dangerously-skip-permissions`; full/unset: `--dangerously-skip-permissions`), `--add-dir <dir>` per image dir, and reasoning-model manifest entries (`gemini-4-neon`, `gemini-4-carbon`, `gemini-4-argon`, `gemini-4-hydrogen`, `gemini-3.8-flash`, `claude-opus-5-5`, `claude-sonnet-5-5`).

### 5.5 Dual-Stack ACP Agent, Bridges, Utilities, In-Process Embedding, and CLI

- **Dual-Stack ACP `Agent`**:
  - Single mutex-protected session table serving both `acp::V1Agent` and `acp::V2Agent` views.
  - Preserves wire metadata keys `agentGateway` (v1) and `io.github.tacogips/agentGateway` (v2) for existing ACP consumers (`ResultMeta { vendor, model, result_text, vendor_session_id, usage }`, `_meta.permissionMode`).
  - `StreamBridge`: scopes tool call and plan IDs per turn (`t<n>-`), deduplicates growing snapshots against deltas, enforces monotonic tool-call status and end-of-turn settlement, emits `usage_update` only when both context `used` and attributed window `size` are known.
  - `PermissionBridge`: flushes ordered stream barrier before sending `session/request_permission`, brackets v2 requests with `requires_action`/`running`, maps cancellation/errors/`-32601`/`PermissionNone` to `Cancelled`.
- **Non-ACP Utilities**:
  - `utilities::usage`: stdio-only CLI exchange for `claude-code` (`control_request: get_usage`) and `codex` (`codex app-server` `account/rateLimits/read`), never reads credential files or calls HTTP; classifies `fiveHour` (300m), `weekly` (10080m), `other`; derives `status`, `limitHit`, `nextResetAt`.
  - `utilities::models`: `GET <base>/models` for API vendors (`-32020` for CLI vendors), 15s timeout, 64 MiB cap, redirects refused; attaches pricing (`auto | offline | off`) from LiteLLM -> fallback table -> embedded `model-prices.json`, caching under `<cache_dir>/noko-ai-agents/` (read-only legacy fallback to `agent-gateway/`), never failing listing on pricing failure.
  - `utilities::decisions`: OpenRouter `POST <base>/decisions` (`choice | score | noul`), strict request (`-32602`) and response (`-32031`) validation, `WriteRetry`-gated bounded retry (`NokoSpec.Common.WriteRetry.decide`: retries with bounded exponential backoff ONLY on verified pre-dispatch `stage == BeforeSend && !bytes_written` failures when explicitly classified retry-safe (`safe_method == true`); unclassified pre-dispatch failures return `stop`; received HTTP error responses (`stage == Response`) perform zero response-stage replay; post-transmission transport failures (`bytes_written == true`) return unknown-outcome `-32030` with zero replay).
  - `utilities::transcription`: `openai | gemini | openrouter` (`-32021` others), strict pre-I/O validation order (vendor -> protocolVersion -> timeout -> credential -> cancel -> local file `<= 25_000_000` bytes -> MIME), single non-retried wire request with redirects refused, exact failure classification (`quotaExhausted | rateLimited | serverError | authFailed | invalidRequest | transport | unknown`), `Retry-After` parsing, and redaction BEFORE truncation (`500` byte excerpt, `16_384` byte `rawBody`).
- **In-Process Host (`inproc::Host`)**:
  - Connects `acp::Server` and `acp::Client` over `MemoryPipe` with optional `wrap_client_transport`. Requires explicit `EnvMap` (never reads process env).
  - Never auto-closes pipe on turn end or error so callers can drain permission cancellations first.
  - Idempotent `Host::close(timeout)` runs strictly in 4 steps: (1) `agent.close()` (propagating `CodexError::HomeKept` unwrapped), (2) `client.close()`, (3) await server connection exit then `server.close()`, (4) await client read loop exit.
- **Standalone CLI (`noko-ai-agents`, `cli` module)**:
  - Subcommands: `server`, `client`, `readiness`, `models`, `subscription-usage`, `transcribe`, `decide`.
  - Exit codes: `0` (success / `end_turn` / ready / help / version), `1` (runtime / RPC / unavailable / non-`end_turn`), `2` (usage error).
  - **Mandatory Flag Rule**: On `client`, `--permission <cancel|allow|reject>` configures the client's `PermissionResponder` policy (valid in both embedded and external `--agent` modes), whereas `--permissions <none|ask>` configures the in-process hosted agent's permission mode. Combining `--permissions` and `--agent` (in either argument order) MUST fail at parse time with exit code `2` (`UsageError: --permissions cannot be combined with --agent`) before spawning any child or opening any ACP session.
  - **Standalone `client` I/O, Resume, ACP Negotiation, and Wire Output Contract**:
    - *Prompt & multimodal inputs*: `--prompt-blocks -` reads a non-empty JSON array of ACP `ContentBlock`s from `stdin` (non-array JSON or empty array -> exit-2 usage error) and, when supplied, **takes precedence over** co-supplied `--prompt`, `--image`, and `--image-data` flags (matching `vemna/internal/aiagents/cli/client_test.go:176`, yielding only the stdin blocks without error). Otherwise, `--prompt <text>` is required (`--prompt -` reads full UTF-8 text from `stdin`; invalid UTF-8 -> exit-2 usage error) and repeatable `--image <path>` and `--image-data <mimeType>:<base64>` append ACP `Image` `ContentBlock`s after the leading `Text` block.
    - *Session resume handoff*: on the **embedded** vendor path (without `--agent`), `--session-id <id>` passes `_meta.<key>.vendorSessionId = <id>` on `session/new`, keyed by the **negotiated** ACP version (`agentGateway` on negotiated v1, `io.github.tacogips/agentGateway` on negotiated v2). On the **external** `--agent` path, vendor resume metadata is suppressed and `session/new` omits `_meta.<key>.vendorSessionId` (matching `vemna/internal/aiagents/cli/options.go:437-443`).
    - *Single-turn ACP negotiation & execution*: defaults to ACP v1 (`initialize` v1 -> `session/new` -> blocking `session/prompt`, exiting `0` iff `stopReason == "end_turn"`). With `--acp-version 2`, invokes `client.negotiate` (v2 `initialize` with v1 fallback): when the peer selects v2, runs `session/new` (v2) + `prompt_turn_collecting` awaiting `state_update(idle)` (`stopReason == "end_turn"` -> exit `0`; `stopReason == "error"` writes `agent error <code>: <message>` to `stderr` -> exit `1`); when the peer selects v1, falls back to the v1 `session/new` + `session/prompt` flow.
    - *Embedded vs. external host & ordered stdout/stderr*: `client` without `--agent` runs `inproc::Host` in-process (no self-reexec); `client --agent <path>` resolves `<path>` on `EnvMap["PATH"]` (defaulting to `/usr/bin:/bin` if `PATH` is absent), spawns the external ACP process with passthrough args after `--`, and relays child `stderr` directly to `stderr`. In **both** modes, the client transport is wrapped with an `echo` `TransportDecorator` (`wrap_client_transport`) that writes every incoming agent NDJSON frame verbatim + `\n` to `stdout` in exact wire arrival order before connection processing; all diagnostics, agent errors (`agent error <code>: <message>`), child `stderr`, and teardown warnings (`CodexError::HomeKept`) go strictly to `stderr`. Bounded `10s` teardown runs even on cancellation (closing `inproc::Host` or closing external child stdin -> wait -> terminate).
  - Composition root `crates/noko-ai-agents-cli/src/main.rs` captures `EnvMap` once, installs `SIGINT`/`SIGTERM`/`SIGHUP` cancellation (10s grace for process-group cleanup), and delegates to `noko_ai_agents::cli::run`.

---

## 6. Intentional Divergences & Upstream Defect Remediations (D12, D14, D15, D19, D20, D21)

Per **D21**, buggy, fragile, or insecure behaviors in `riela` (Swift) and `vemna` (Go) are NOT ported; each upstream defect below is remediated directly in `noko` and recorded here for traceability into `design-docs/specs/design-verification-cutover.md` (and formally proved in `formal/NokoSpec/` where noted).

| Area | Upstream `riela` / `vemna` Behavior (and Defect Reference) | `noko` Rust-Native Design / Remediation | Ruling |
|---|---|---|---|
| Binary & CLI surface naming | `agent-gateway` / `vmn-ai-agents`, `gatewaykit` error prose mentioning `"GatewayArgvBuilder"`, `"addon"` naming | `noko-ai-agents`, `noko-tool-kit`, `"plugin"` terminology, zero `"gateway"` in user-facing help, CLI, SDL, or errors | D12, D14, D20 |
| Plugin boundary & kit coupling | Gateway add-ons coupled to host runtime / in-process registry or custom worker RPC | `noko-tool-kit`, `noko-oauth`, `noko-google-auth` serve loosely-coupled official plugin crates (`plugins/<name>` or `crates/plugins/<name>`) executed both as standalone CLIs (`noko-<tool>[-tier]`) and as `herdr`-style subprocess plugins via `noko-plugin.toml`, with zero dependency on `noko` core runtime internals | D20 |
| Environment variable defaults | `driver.ProcessEnvironment()`, `oauth/browser.go:77` `InheritEnv: true`, ambient `os.Environ()` fallbacks | Required explicit `EnvMap` in all libraries; only `main.rs` reads `std::env::vars()`; canonical `NOKO_*` with isolated `env.rs` legacy fallback + fail-closed conflict check (`AgentDriverPolicy.lean`) | D14, D21 |
| `--permissions` + `--agent` | Silently ignored `--permissions` when `--agent` was set (`vemna/internal/aiagents/cli/options.go`) | Rejected as exit-2 `UsageError` in either flag order before spawning any agent (`AgentDriverPolicy.lean`) | D21 |
| ACP unbounded line buffer | `vemna/internal/acp/linebuffer.go` appended raw bytes without a size ceiling (OOM hazard on unterminated input) | Bounded `LineBuffer` enforcing `max_frame_bytes` (default `64 MiB`), failing closed on overflow (`AcpWire.lean`) | D21 |
| ACP unaddressed error responses | Defaulted to replying `-32600` (ping-pong storm hazard) unless opt-in flag set | Always drops unaddressed error responses by default (`AcpWire.lean`) | D15, D21 |
| Tier isolation | Go `go list -deps` forbid checks + dummy resolvers for unauthorized ops | Cargo workspace crates / feature flags at compile time + `Runtime` only requires resolvers for `authorized_catalog` while validating against `full_catalog` (`GatewayKitTier.lean`) | D19 |
| JSON & Swift quirks | `swiftjson` (`\/` escaping, 2001 epoch), trailing commas, `7.0` as integer `RequestID`, Swift `DecodingError` strings, `AsyncLineSequence` `0xC2`/`0xE2` quirks, `parseSwiftInt`/`parseSwiftBool` silent drops, `\u+041` escapes | Strict RFC 8259 via `serde_json`, RFC 3339 timestamps, `thiserror` messages, standard UTF-8 SSE framing, strict `clap` typed flag validation, standard GraphQL scalar lexing | D15, D19 |
| Schema search regex engine | 750-line custom Swift `Regex` emulator | Exact 256-byte + 10-rule linear-time admission gate + Rust `regex` crate | D15, D19 |
| GraphQL validator bugs | `vemna/internal/gatewaykit/gql_coerce.go:20-27` reported `10000` for non-depth limit names; refused inline object literals for `JSON` scalar; emitted duplicate catalog args | Typed `ResourceLimitKind` reporting exact limit maximum; accept inline object literals for `JSON`/custom scalars; first-wins deduplication (`GatewayKitGqlBudget.lean`) | D15, D21 |
| Google OAuth client endpoints | `noko-oauth` is provider-neutral; omitting Google endpoint allowlisting at registration or native OAuth load risks sending OAuth secrets to arbitrary HTTPS endpoints, while over-applying full registration schema breaks `gcloud` minimal Desktop JSON (`vemna/internal/googleauth/env.go:119-160`) | Enforce full schema + Google endpoint allowlist (`https://accounts.google.com/o/oauth2/auth`, `https://accounts.google.com/o/oauth2/v2/auth`, `https://oauth2.googleapis.com/token`) at `clients register` (before persistence) and native OAuth load (before network I/O); accept minimal `{"installed":{"client_id":"..."}}` Desktop input for `gcloud login` while still rejecting any foreign explicitly supplied `auth_uri`/`token_uri` | D1-D13, D21 |
| OAuth loopback & callback validation | Plain `googleservice` loopback sent HTTP 200 before validating `state`; `vemna/internal/googleauth/callback.go:65` (`< 33 \|\| == 127`) admitted non-ASCII bytes `128..=255` | Unified hardened `CallbackServer` validating path, `state`, and strict printable ASCII `33..=126` BEFORE HTTP 200 and tolerating stray probes up to 32 rejections | D15, D19, D21 |
| ACP v1 closed enums | Closed v1 `ToolKind`/`ToolCallStatus`/`StopReason` forced Riela raw-JSON bypass | Open enums with `Other(String)` across v1 and v2 (strict checks only on explicit validator boundaries) | D15, D19 |
| Codex isolated `--ephemeral` | Linked `sessions` dir even for `--ephemeral` | Omit thread-storage links when `--ephemeral` is set; keep links for non-ephemeral isolated sessions (`CodexIsolatedResume.lean`) | D15, D21 |
| Codex `auth.json` staging, coordination, & durability | Writable `auth.json` symlink allowed in-place child writes to bypass locking/conflict checks (`vemna/internal/aiagents/driver/codex/homeauth.go:50-133`); followed alternate symlinks (`os.Open`), skipped absent vendor locks (leaving an uncoordinated check-then-rename window vs external writers), unconditionally overwrote shared auth, and conflated rename visibility with dir-`fsync` durability | Stage `auth.json` as a private `0600` regular copy (never symlinked) so BOTH in-place and atomic-rename child updates route through locked `O_NOFOLLOW` guarded publication; gate shared-writer publication on verified vendor/exclusive coordination (failing closed with `HomeKept(CoordinationUnavailable)` when unestablished); distinguish `FailedBeforePublish`, `PublishedUnconfirmed`, and `Durable` and require locked `fsync` durability confirmation before deleting the recovery copy on matching destination (`CodexIsolatedResume.lean`) | D1-D13, D15, D21 |
| `ToolSdk` command invocation | Encoded command `argv` as a JSON string passed in GraphQL `document` (`vemna/internal/gatewaykit/sdk.go:38-46`) | Typed algebraic `ExecutionInput::{GraphQl { document, variables } \| Command { argv }}` preserving `invoke` exit-2 builder-failure envelope | D19 |
| HTTP turn & decisions POST retry | `vemna/internal/aiagents/driver/internal/httpturn/turn.go:75-122` (and `decisions`) retried provider POSTs on `408\|409\|429\|5xx` and on any transport error before the first SSE event even after transmitting request bytes, risking duplicate billable turns or conversation state | Enforce `NokoSpec.Common.WriteRetry.decide(stage, bytes_written, safe_method)` directly: retry with bounded exponential backoff ONLY on verified pre-dispatch failures (`stage == BeforeSend && !bytes_written`) with explicit retry-safe classification (`safe_method == true`); unclassified pre-dispatch failures return `stop`; post-transmission failures (`bytes_written == true`) return unknown-outcome failure with zero replay; received HTTP error responses (`stage == Response`) perform zero response-stage replay for all listed AI Agents POSTs; `cursor-api` remains single-attempt | D1-D13, D21 |

---

## 7. Lean 4 Formal Specification Architecture (`formal/NokoSpec/`)

All six Wave 2 Lean 4 modules live under `formal/NokoSpec/Protocol/` and `formal/NokoSpec/Agents/` and are wired into the default `NokoSpec` library target via:
- `formal/NokoSpec/Protocol.lean` — imports `NokoSpec.Protocol.AcpWire`, `NokoSpec.Protocol.AcpStateMachine`, `NokoSpec.Protocol.GatewayKitTier`, and `NokoSpec.Protocol.GatewayKitGqlBudget`.
- `formal/NokoSpec/Agents.lean` — imports `NokoSpec.Agents.AgentDriverPolicy` and `NokoSpec.Agents.CodexIsolatedResume`.
- `formal/NokoSpec.lean` — preserves all six existing `NokoSpec.Common.*` imports (`AssocMap`, `ListLemmas`, `Rel`, `WriteRetry`, `GoogleTokenSource`, `TomlSubset`) and adds `import NokoSpec.Protocol` and `import NokoSpec.Agents`.

`formal/lakefile.toml` stays unmodified (`defaultTargets = ["NokoSpec"]`, `moreLeanArgs = ["-DwarningAsError=true"]`). Every module MUST compile cleanly under `cd formal && lake build`, use only standard Lean axioms, contain substantive domain theorems (D21), and contain **zero `sorry` and zero `admit`**.

### 7.1 Reuse of Existing `NokoSpec.Common` Modules

| Common Module | Reused By |
|---|---|
| `NokoSpec.Common.AssocMap` | `AcpWire` (metadata patch maps), `AcpStateMachine` (pending/in-flight/session/idempotency/accumulator tables), `AgentDriverPolicy` (environment/config maps) |
| `NokoSpec.Common.ListLemmas` | `AcpWire` (line framing), `GatewayKitTier` / `GatewayKitGqlBudget` (bounded folds, nodup response keys, order preservation), `CodexIsolatedResume` |
| `NokoSpec.Common.Rel` | `AcpStateMachine` (atomic table transitions / error rollback / frame lemmas) |
| `NokoSpec.Common.GoogleTokenSource` | Referenced by `noko-google-auth` token selection & 60s refresh margin (already proved) |
| `NokoSpec.Common.WriteRetry` | Referenced by `noko-google-auth` HTTP auth/retry middleware (with §4.2's separate single-401 auth-refresh rule) and enforced directly by `noko-ai-agents` `httpturn`/`utilities::decisions` fail-closed retry gates (`written_never_retries`, `unsafe_never_retries`, `unknown_never_retries`, zero response-stage replay; already proved) |

### 7.2 Module & Theorem Inventory

#### 1. `formal/NokoSpec/Protocol/AcpWire.lean`
- **Model**: `Dialect` (`acp`, `codexAppServer`), `RequestId` (`int Int | str String`), `ErrorCode`, `Patch α` (`unchanged | clear | set`), `RawJson`, `WireMessage`, `ParseOutcome` (`ok | dropUnaddressedError | replyError`), bounded `LineFrameState` (`feed`, `flush`).
- **Required Theorems**:
  - `id_namespace_disjoint`: `RequestId.int n ≠ RequestId.str s`.
  - `batch_rejected`: JSON array root yields `replyError none (-32600)`.
  - `strict_version_required`: under `Dialect.acp`, missing or non-`"2.0"` `"jsonrpc"` yields `replyError none (-32600)`.
  - `null_id_request_not_notification`: object with `"method"` and `"id": null` always yields `replyError none (-32600)`, never `ok (notification ...)`.
  - `unaddressed_error_dropped`: object without `"method"`, non-null `"error"`, and absent/`null` `"id"` yields `dropUnaddressedError` (no ping-pong storm).
  - `params_error_preserves_valid_id`: invalid scalar/bool `"params"` on a valid-ID request replies `-32600` preserving that `id`.
  - `encode_parse_roundtrip`: encoding then parsing a well-formed `WireMessage` recovers it.
  - `patch_apply_laws` & `metadata_patch_delete_frame`: `unchanged` preserves, `clear` empties, `set` replaces, and null key deletion preserves unrelated keys.
  - `line_frame_no_empty_no_lf` & `line_frame_bound`: emitted frames are non-empty, contain no `0x0A`, and respect `maxFrameBytes`.

#### 2. `formal/NokoSpec/Protocol/AcpStateMachine.lean`
- **Model**: `NegotiationPhase` (`uninitialized | initialized v | locked v`), `ConnState` (`nextId`, `pending`, `inFlight`, `closed`), `V2SessionState` (`idle | running | closed | deleted`, FIFO `heldPrompts`, `idempotency`), `V2PromptRaceOutcome`, `V2TurnTracker`, `ToolCallRank`, `PermissionCheck`.
- **Required Theorems**:
  - `pre_init_rejects_non_init_requests` and `pre_init_ignores_notifications`.
  - `select_version_is_highest_compatible`: selected version `v` satisfies `v ∈ hosted ∧ v ≤ requested` and maximizes `v`; returns `none` (`-32022`) iff no hosted version `≤ requested`.
  - `post_lock_rejects_repeat_init`: once `locked v`, `initialize` returns `-32600` and version remains `v`.
  - `unique_outgoing_ids` and `at_most_once_response`: `$/cancel_request` only signals an `inFlight` entry without overriding a settled handler outcome; `inFlight` removal ensures duplicate completion or late cancellation emits zero additional responses.
  - `cancel_before_insertion_yields_cancelled_no_insert`: when `$/cancel_request` or `session/cancel` wins before a held v2 prompt is inserted, the prompt is withdrawn (never inserted) and produces one `-32800` response.
  - `cancel_after_insertion_yields_original_message_id_once`: when `$/cancel_request` arrives after an immediate or dequeued v2 prompt is atomically committed/inserted (even before the RPC response is emitted), the handler's settled `messageId` is emitted once (never `-32800` and no second response).
  - `v2_idle_boundary_and_fifo_held`: held prompts are never inserted while `running`; `session/cancel` drops all prior held prompts with `-32800`.
  - `v2_idempotency_no_duplicate_insert`: repeating an inserted `idempotencyKey` returns the original `messageId` without mutating state.
  - `v2_tracker_ignores_stale_idle` and `v2_tracker_finishes_iff_both_halves`: `finished = true` iff `accepted ∧ finalIdle.isSome`.
  - `tool_call_status_monotonic` and `turn_end_settles_all_open`.
  - `permission_never_selects_unoffered` and `permission_cancelled_always_cancels`.

#### 3. `formal/NokoSpec/Protocol/GatewayKitTier.lean`
- **Model**: `OpKind` (`query | mutation | command`), `OpKey := OpKind × String`, `CrateSpec` (dependency closure + `forbiddenCrates`), `Catalog`, `RuntimeConfig` (`fullCatalog`, `authorizedCatalog`, `resolvers`), `ExecOutcome`.
- **Required Theorems**:
  - `compile_time_isolation`: if a crate's transitive dependencies exclude all `forbiddenCrates`, no forbidden crate is reachable; linear-tier corollary (`reader` excludes `write`/`admin`, `writer` excludes `admin`).
  - `kind_scoped_authorization`: authorizing `(.query, name)` does not authorize `(.mutation, name)`.
  - `all_or_nothing_pre_exec_denial`: if any validated root field is unauthorized, `execute` returns `capabilityDenied` with `invoked = []`, `data = none`, `exitCode = 1`.
  - `no_unauthorized_execution`: every invoked root field is authorized in `authorizedCatalog`.
  - `authorized_resolver_completeness`: when `authorizedCatalog` has complete resolvers, no authorized execution hits `missingResolver` and unauthorized resolvers are never needed.
  - `schema_no_capability_leak`: `printedSchema` exposes only operations in `authorizedCatalog`.
  - `readonly_tier_forbids_mutations`: a read-only tier catalog contains zero mutations and zero destructive operations.

#### 4. `formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean`
- **Model**: Exact limit constants (`262144`, `20000`, `32`, `1000`, `64`, `1000`, `10000`, `10000`, `8`), `GqlValue`, `GqlSelection`, `JsonVal`, `checkDocumentBudget`, `checkMaterializedDefaultsBudget`, `checkResultBudget`, `checkDiagnostics`, `classifyEnvelope`, `runtimeExitCode`.
- **Required Theorems**:
  - `doc_bytes_and_tokens_capped`: accepted documents satisfy `bytes ≤ 262144` and `tokensWithComments ≤ 20000`.
  - `cumulative_input_nodes_bound_and_monotone`: `checkDocumentBudget` returns `n = astNodes + varNodes ≤ 10000` (with `GqlValue.variable` contributing `0`), and `checkMaterializedDefaultsBudget` returns `n' = n + defaultNodes ≤ 10000` with `n ≤ n'`.
  - `depth_selections_roots_containers_capped`: accepted documents satisfy `depth ≤ 32`, `selections ≤ 1000`, `rootFields ≤ 64`, `containerEntries ≤ 1000`.
  - `mutation_single_root`: a validated mutation has `rootFields.length = 1`.
  - `result_budget_counts_unselected_and_rejects_nonfinite`: `checkResultBudget` bounds total nodes (`≤ 10000`), depth (`≤ 32`), container width (`≤ 1000`), and finiteness across ALL members regardless of selection set.
  - `exit_code_partition_total`: parse/validation -> `2`, capability denied -> `1` (`data = none`), runtime field errors -> `1` (`data.isSome`), clean execution -> `0`.
  - `query_concurrency_capped`: active query resolvers `≤ min rootFields.length 8 ≤ 8` with document-order output preservation.
  - `diagnostics_bounds_sound`: accepted `httpStatus ∈ [100, 599]` and `providerErrorCode ∈ [0, 99999]`.
  - `envelope_never_drops_failure`: malformed/mixed/non-object CLI output always yields non-empty `errors` and preserves `exitCode`.

#### 5. `formal/NokoSpec/Agents/AgentDriverPolicy.lean`
- **Model**: `Vendor` (all 9 vendors including `antigravity`), `DriverTarget`, `ReadinessFacts`, `PermissionPolicy` (`cancel | allow | reject`), `CliClientFlags`, `EnvSupply` (`missing | provided`), `ToolPolicyPreset` (`noTools | webSearch`), `TemplateCheck`, `TranscriptionFailureInput`.
- **Required Theorems**:
  - `dispatch_total_and_injective`: every `Vendor` maps to a distinct non-`none` `DriverTarget`.
  - `readiness_iff_version_and_resource`: `classifyReadiness` returns `.ready` iff `versionSupported ∧ available`, distinguishing CLI executable vs API credential detail.
  - `mcp_implies_cli`: `supportsMCP v = true → isCLI v = true`.
  - `permissions_with_agent_rejected`: CLI `client` parser ALWAYS rejects `--permissions` combined with `--agent` (in either flag order) as `UsageError` (exit `2`).
  - `missing_env_always_rejected`: library session open / host start with `EnvSupply.missing` always returns `envNotProvided`; `EnvSupply.provided []` (empty map) is permitted.
  - `reserved_env_rejected_in_provider`: any `apiKeyEnv` in the reserved `NOKO_*`/`RIELA_*`/`VEMNA_*` set is rejected by `validateProvider`.
  - `permission_policy_only_selects_offered`: `selectPermissionOption policy offered` returns `selected id` only if `id` is in `offered` with matching allow/reject kind; `cancel` always returns `cancelled`.
  - `preset_support_sound`: `antigravity` and `cursor` reject all presets; `cursorApi` rejects `webSearch`.
  - `template_missing_or_null_rejected`: any tool-policy template reference that is missing or `null` in the trusted source fails before rendering with `templateResolutionFailed` (never substituting an empty string or falling back to a default), while a present unshadowed trusted binding resolves cleanly.
  - `template_injection_blocked`: shadowed upstream variables, injected newlines, or `{{`-originating leading `-` options are rejected with `policyBlocked` (distinct from `templateResolutionFailed` and `invalidInput`).
  - `transcription_classification_precedence`: quota/rate vendor codes override generic HTTP status; `401`/`403` -> `authFailed`; `5xx` -> `serverError`; transport errors -> `transport`.

#### 6. `formal/NokoSpec/Agents/CodexIsolatedResume.lean`
- **Model**: `CodexFlag`, `TranslateOutcome`, `IsolationPlan` (`privateHome`, `ephemeral`, `authStageMode`, `linkedEntries`), `StagedAuthState` (`absent | unchanged | changedPrivateRegular | untrustedOrInvalid`), `CoordinationState` (`verified | unavailable`), `SharedAuthState` (`digest : Nat`, `durable : Bool`), `WriteBackResult` (`failedBeforePublish | publishedUnconfirmed | durable`), `SyncResult` (`ok | failed`), `CleanupAction` (`noWriteRemove | confirmAndRemove | writeAndRemove | keepHomeWithError`), `SessionPhase` (`open | running | interrupted | crashed | dead | closed`).
- **Locking & Serialization Assumptions**: `CoordinationState.verified` models the precondition that the Noko coordination lock plus either verified external-writer mutual exclusion (Section 8.2 item 2b) or Noko-exclusive home ownership is held continuously across the entire inspect -> digest-compare -> publish -> durability-confirm critical section (preventing unserialized intervening external writes inside that critical section). `CoordinationState.unavailable` models any shared-writer home where external-writer coordination cannot be established.
- **Required Theorems**:
  - `translate_total_no_silent_drop`: every flag either maps to a documented parameter, is an explicit documented no-op (`--skip-git-repo-check`, `--json`, `--color`), or fails with `-32602`.
  - `isolation_flags_imply_private_home`: `--ignore-user-config` or `--ignore-rules` always sets `privateHome = true`.
  - `ephemeral_resume_rejected`: `--ephemeral` combined with a non-empty `vendorSessionId` always fails with `-32602`.
  - `isolated_links_exclude_user_config_and_auth`: `linkedEntries` never contains `auth.json` (staged privately, never linked), `config.toml`, `rules`, `AGENTS.md`, `prompts`, `skills`, `plugins`, or SQLite state files.
  - `child_writes_confined_until_guarded_close`: because `auth.json` is privately file-backed rather than symlinked, both in-place and atomic-rename child updates leave shared `user_home/auth.json` unchanged until guarded publication runs under the coordination lock.
  - `ephemeral_omits_thread_storage_links`: when `ephemeral = true`, `sessions`, `session_index.jsonl`, and `thread-writer-locks` are absent from `linkedEntries`.
  - `non_ephemeral_isolated_links_sessions`: when `privateHome = true ∧ ephemeral = false`, `sessions` is linked (enabling cross-session `thread/resume`).
  - `uncoordinated_shared_writer_refuses_publish_and_keeps_home`: whenever `stagedAuth = changedPrivateRegular` and `coordination = unavailable`, `cleanup` leaves shared `auth.json` untouched (preserving any intervening external refresh `E`) and returns `keepHomeWithError`.
  - `credentials_never_discarded`: `cleanup` removes `private_home` (`noWriteRemove`, `confirmAndRemove`, or `writeAndRemove`) ONLY IF `stagedAuth` is `absent`, `unchanged`, or (`stagedAuth = changedPrivateRegular` AND `coordination = verified` AND ((`shared.digest = baseline` AND `writeBack = durable`) OR (`shared.digest = candidate` AND `durabilityConfirm = SyncResult.ok`))), guaranteeing every removed recovery copy has a durable shared counterpart when credentials changed.
  - `post_rename_sync_failure_keeps_home`: when `stagedAuth = changedPrivateRegular`, `coordination = verified`, `shared.digest = baseline`, and `writeBack = publishedUnconfirmed`, shared state becomes `{ digest := candidate, durable := false }` and `cleanup` returns `keepHomeWithError` (retaining the private recovery copy).
  - `equal_retry_requires_durability_confirmation`: under `coordination = verified`, when retrying an equal candidate (`shared.digest = candidate`), `cleanup` returns `confirmAndRemove` (setting `durable := true`) iff `durabilityConfirm = SyncResult.ok`, and returns `keepHomeWithError` (keeping `private_home` and leaving `durable` unchanged) when `durabilityConfirm = SyncResult.failed`.
  - `unchanged_stage_removes_home_and_preserves_shared`: whenever `stagedAuth = unchanged` (even if an external writer refreshed `shared.digest` to `E ≠ baseline`), `cleanup` performs no write-back, leaves shared `auth.json` at `E` untouched, and removes `private_home` (`noWriteRemove`).
  - `untrusted_or_conflicted_preserves_shared_and_keeps_home`: whenever `stagedAuth = untrustedOrInvalid` OR (`stagedAuth = changedPrivateRegular ∧ shared.digest ≠ baseline ∧ shared.digest ≠ candidate`, including after another session's `publishedUnconfirmed`/`durable` publication or a serialized external refresh `E`), `cleanup` NEVER overwrites shared `auth.json` and ALWAYS returns `keepHomeWithError` (preserving both shared credentials and the isolated home for retry/inspection).
  - `serialized_concurrent_closes_never_clobber`: under `coordination = verified`, modeling two serialized isolated closes provisioned against baseline `b` with valid `changedPrivateRegular` candidates `r1 ≠ b` and `r2`: whenever Close 1 publishes `r1` (either `WriteBackResult.durable` returning `writeAndRemove` or `WriteBackResult.publishedUnconfirmed` returning `keepHomeWithError`), for any distinct candidate `r2 ≠ r1`, Close 2 observes conflict (`r1 ≠ b ∧ r1 ≠ r2`), leaves shared `auth.json` at `r1`, and returns `keepHomeWithError`; for an equal candidate `r2 = r1`, Close 2 removes its home (`confirmAndRemove`) iff durability confirmation succeeds (`SyncResult.ok`) and otherwise returns `keepHomeWithError`.
  - `pre_rename_failure_preserves_baseline_eligibility`: under `coordination = verified`, in the same two-close serialized model against baseline `b`, if Close 1 leaves shared `auth.json` at `b` — either because `stagedAuth = unchanged` (`r1 = b`, returning `noWriteRemove`) or because publication failed before rename (`WriteBackResult.failedBeforePublish`, returning `keepHomeWithError`) — then Close 2 observes `shared.digest = b` and evaluates the normal baseline rule (`r2 = b` -> `noWriteRemove`; `r2 ≠ b ∧ durable` -> `writeAndRemove` committing `r2`; `r2 ≠ b ∧ publishedUnconfirmed` -> `keepHomeWithError` exposing `(r2, false)`; `r2 ≠ b ∧ failedBeforePublish` -> `keepHomeWithError` leaving `b`).
  - `symlinks_unlinked_before_destroy`: cleanup unlinks session symlinks without following targets into `userHome`.
  - `ephemeral_crash_is_terminal`: crashing in an ephemeral session transitions to `dead` (no resume); non-ephemeral crash allows respawn + `thread/resume`; no turn starts after `closed`.
  - `approval_cancel_never_accepts`: cancelled, unknown-option, or `PermissionNone` approval decisions never map to an accept/grant Codex response.

---

## 8. Rollout Constraints, Verification, and Open Items

### 8.1 Verification Gate for Wave 2 and Phase 1 SDK (`IMPL-01`)

1. **Formal proofs & root/umbrella wiring (D17, D21)** (already landed in Wave 2; `formal/NokoSpec/` stays unmodified during `IMPL-01`):
   - All six Wave 2 Lean 4 modules are wired through `formal/NokoSpec/Protocol.lean`, `formal/NokoSpec/Agents.lean`, and `formal/NokoSpec.lean`.
2. **Phase 1 SDK Rust verification gate (`IMPL-01`)**:
   - All four crates live under `crates/sdk/{noko-acp,noko-tool-kit,noko-oauth,noko-google-auth}`, wired into root `Cargo.toml` (`"crates/sdk/*"` in `workspace.members`, all four crates in `workspace.default-members`, `[profile.dev]` and `[profile.dev.package."*"]` preserved) and `Cargo.lock` using only offline-cached dependencies.
   - **Mandatory Unit & Property Test Gate**: Every Phase 1 SDK crate MUST include both comprehensive unit/integration tests AND `proptest` property tests (using workspace `proptest = "=1.9.0"`). Normalized Step 4 plans (`impl-plans/active/p1-*.md`) MUST name concrete generated-input invariants drawn from each crate's contracts, and Step 6 verification evidence MUST show all planned unit and property suites actually executed and passed under locked `cargo nextest`:
     - `noko-acp`: JSON-RPC encode/parse round-trips, `RequestId` namespace disjointness, `LineBuffer` bounded chunking across arbitrary splits, `Patch<T>` / `apply_metadata` laws, `NegotiationPhase` highest-compatible version selection, and monotonic `ToolCallStatus` rank transitions.
     - `noko-tool-kit`: `TypeRef` format/parse round-trips, `validate_search_pattern` linear-time admission gate, cumulative GraphQL document/defaults/result budget bounds and exact `ResourceLimitKind` max reporting (`GatewayKitGqlBudget.lean`), kind-scoped all-or-nothing tier denial (`GatewayKitTier.lean`), `Diagnostics` bounds (`100..=599`, `0..=99999`), and `parse_cli_output` degraded-envelope non-empty-error invariant.
     - `noko-oauth`: RFC 3986 form/query codec round-trips (duplicates, bare keys, literal `+`, `%20`, invalid percent-escapes), PKCE S256 verifier/challenge lengths and RFC 7636 S256 vector under deterministic `TryRngCore` plus entropy-error propagation, and loopback request-head framing / redaction-before-truncation invariants.
     - `noko-google-auth`: `GoogleTokenSource` precedence (`Explicit > Stored > !revoked Legacy > None`) and 60s refresh margin (`expires_at <= now + 60`), `ProfileName` & `ValidatedRedirectUri` / endpoint allowlist boundaries, `WriteRetry` dispatch matrix (`written_never_retries`, `unsafe_never_retries`, single-401 eligibility), and pinned-directory storage regressions (directory-identity swap fail-closed, `0400` replacement succeeding to `0600`, `0644` rejected, `1_048_576`-byte round-trip, `1_048_577`-byte write rejected before publication with prior credential intact, isolated child with inherited `umask 0477` publishing readable `0600` and pre-publication `fchmod` failure preserving prior credential, and deterministic post-metadata read growth past `1_048_576` returning `TooLarge` while stopping at the `1_048_577`th detection byte).
   - Workspace verification commands MUST exit `0`:
     ```bash
     CARGO_TERM_QUIET=true cargo fmt -- --check
     CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings
     CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace --locked
     ```
   - `noko-archtest` passes with zero violations (`FoundationDeps`, `TierIsolation`, `PluginCoupling`, `UnsafeCodeBoundary`, `EnvIsolation`, `GatewayBan`, `FileLengthLimit` `< 1000` lines per `.rs` file).
3. **Scope boundary (`IMPL-01`)**: Zero modifications to `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, or the read-only reference repositories.

### 8.2 Inline Clarifications, Live-Verification Gates, and Downstream Handoffs

All Phase 1 SDK and Wave 2 clarifications, owner live-check gates, and non-ported upstream test-harness notes are recorded inline in this section; there is no external Q&A file dependency.

1. **Ratified Phase 0 Part A Foundation Crate Bindings & Step 4 Normalization Handoffs**: Phase 0 Part A (`IMPL-00A`) ratified `crates/foundation/{noko-clock,noko-redact,noko-fsafe,noko-flock,noko-httpx,noko-retry}` and `crates/tooling/noko-archtest`. Phase 1 SDK crates keep their consumer-side traits for deterministic testing while providing default production adapters bound directly to those foundation crates (and safe `tokio::process::Command` + `rustix` process-group adapters until Phase 0 Part B `noko-procrun` lands). Step 4 plan normalization MUST carry forward:
   - **Pinned-directory storage (`noko-google-auth`)**: `FsafePrivateStorage` validates and holds one pinned final directory FD (`rustix::fs` including `fchmod` + `noko_fsafe::check_owner_policy`, zero `unsafe`, zero Foundation API changes) for both existing-destination checks (`OwnerCheck { allowed_perm: None }`, accepting readable owner-only `0400`/`0600` while rejecting `0644`), bounded streaming reads (`Read::take(1_048_577)` rejecting `> 1_048_576` bytes even if a file grows after `fstat`), and `0600` atomic publication (`openat` -> `fchmod(&temp_fd, 0o600)` -> `write` -> `fsync` -> directory-identity check -> `renameat` -> `fsync`), rejecting outgoing writes `> 1_048_576` bytes before touching disk and preserving the prior credential on any pre-publication failure (`fchmod`, size, or `(dev, ino)` directory replacement), with explicit regression tests for directory replacement, `0400` replacement, `0644` refusal, `1_048_576`-byte round-trip, `1_048_577`-byte write rejection, inherited `umask 0477` + pre-publication `fchmod` failure, and post-metadata read growth stopping at `1_048_577` bytes.
   - **Fallible CSPRNG (`noko-oauth`)**: Normalize `generate_pkce` and CSRF state generation to accept `&mut impl rand_core::TryRngCore` (with `rand_core = { version = "=0.9.5", features = ["os_rng"] }` and `&mut rand_core::OsRng` production path) and test entropy-error propagation, deterministic injection, 32/48-byte verifier & 32-byte state lengths, and an RFC 7636 S256 vector.
   - **Property test suites (all 4 crates)**: Carry the §8.1 generated-input `proptest` invariants into `impl-plans/active/p1-{acp-protocol,gatewaykit-graphql,oauth-googleauth}.md` as explicit completion criteria.
2. **Owner-Gated Real-CLI Codex Live-Verification Notes (Inline — No External Q&A File Required)**: Three real `codex-cli >= 0.172.0` compatibility checks carried from `vemna/impl-plans/active/p2-aiagents-amendments.md:38-50` are gated on opt-in owner live verification (`NOKO_TEST_LIVE_CODEX=1` under `kinko exec`) prior to runtime sign-off, with fail-closed design defaults active until verified:
   - **(a) SQLite resume dependency (Conditional Reopen Gate)**: verify whether `thread/resume` by ID succeeds with only `sessions/`, `session_index.jsonl`, and `thread-writer-locks` linked. Because §5.3 strictly excludes SQLite files (`state_*.sqlite`, `thread_history_*.sqlite`, `sqlite/`), **if live `codex-cli` verification shows `thread/resume` requires any SQLite file, the isolated Codex storage boundary MUST reopen for explicit owner approval before runtime sign-off** (never silently link SQLite state without reopening design).
   - **(b) Vendor lock protocol & lifetime (Shared-Writer Publication Sign-Off Gate)**: verify (i) the exact synchronization mechanism `codex-cli` uses when updating `auth.json` (`auth.json.lock` vs `auth.lock` vs other lock), and (ii) lock creation semantics and inode lifetime across digest comparison and publication (confirming that creating/opening and holding the vendor lock exclusively prevents an intervening shared-home Codex writer from acquiring a different inode or racing between digest check and rename). Private file-backed staging in §5.3 already isolates both in-place and atomic-rename child updates uniformly, and Noko's own coordination lock serializes Noko sessions; **if live `codex-cli` uses no advisory lock or unlinks/replaces its lock file across writes, automatic write-back to shared-writer homes MUST stay gated off (failing closed with `HomeKept(CoordinationUnavailable)`) until an explicit owner ruling**.
   - **(c) `--skip-git-repo-check`**: confirm behavior outside a git repository (modeled as a documented no-op under `codex app-server`).
   - **Self-Contained Tracking**: Results and any owner rulings from items 2(a)-(c) are recorded directly in this section (and, during Rust implementation, in the Phase 2 progress logs and `design-docs/specs/design-verification-cutover.md`), with no external Q&A file requirement.
3. **Antigravity (`agy`) Riela Delta Pinning**: The `riela` side of `delta-agy.md` was recorded from an uncommitted working tree; Wave 2 specifies the complete `antigravity` driver and adapter contract from `delta-agy.md` and `agent-gateway` commit `54bd7dc`, to be re-checked when `riela` commits that delta.
4. **Google Slides (`slides`)**: Absent from both `vemna` and `riela`; excluded from Wave 2 parity scope (`GoogleProduct` is `#[non_exhaustive]` for straightforward future addition if requested).
5. **Non-Ported Swift Test-Harness Quirks (Inline Clarification, D15/D19)**: Three Swift-only test cases flagged in `vemna/impl-plans/active/p2-aiagents-amendments.md` are intentionally not ported verbatim because their preconditions are Swift/Foundation-specific: (i) `gatewayProcessRejectsStrictOwnershipBeforeSpawn` (strict ownership mode dropped under D15/D19); (ii) `transcription` non-local URL input test (`load_audio` accepts a local `Path`, making remote URLs unrepresentable at the type level); and (iii) non-HTTP `URLResponse` synthesis (impossible in `reqwest`'s typed HTTP response model).

---

## References

- `design-docs/specs/decisions.md` (binding owner decisions D1-D21)
- `formal/NokoSpec/Common/{AssocMap,ListLemmas,Rel,GoogleTokenSource,WriteRetry,TomlSubset}.lean`
- Read-only reference repositories: `/Users/taco/gits/tacogips/vemna` (`impl-plans/`, `design-docs/`, `internal/{acp,gatewaykit,oauth,googleauth,aiagents}/`) and `/Users/taco/gits/tacogips/riela` (`Sources/{RielaAdapters,RielaCore,RielaCLI}/`)
