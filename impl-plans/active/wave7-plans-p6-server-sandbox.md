# Wave 7 Child Plan: Phase 6 Plans for HTTP/GraphQL Server, Sandbox, and PublicWeb

> Historical Wave 7 planning record. The [D25 execution schedule](../SCHEDULE.md#d25-scope-and-merge-gate) controls current work and acceptance. Do not dispatch superseded scope from this record.

**Plan ID**: `wave7-plans-p6-server-sandbox`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-server-cli-bots-ask.md` (§1, §2, §3, §7.2, §9, §10, §11 `U-P6-01`..`U-P6-11`/`U-P7-04`/`U-P7-05`/`U-P7-09`/`U-P7-10`, §12 C1/C3), `design-docs/specs/decisions.md` (D1–D21), `design-docs/specs/dependencies.md`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, idiomatic Rust Phase 6 implementation plan documents ready for downstream Rust coding:
1. `impl-plans/active/p6-server-http-graphql.md` (Crates: `noko-graphql`, `noko-server`, `noko-telemetry`, `noko-hook`)
2. `impl-plans/active/p6-sandbox-publicweb.md` (Crates: `noko-sandbox`, `noko-publicweb`)

Every contract must trace verbatim to the accepted `design-docs/specs/design-server-cli-bots-ask.md` with zero omitted capabilities, zero dead GraphQL stubs, and all D21 remediations incorporated.

### Reference Sources to Imitate / Trace (Read-Only)
- Plan format & style to imitate: `impl-plans/active/p4-runner-core.md`, `impl-plans/active/p4-session-store.md` (concise executable contract, target `< 600` lines, hard cap `< 1000` lines per file, Rust trait/struct/enum signatures only, NO full function bodies).
- `p6-server-http-graphql.md` upstream refs: `/Users/taco/gits/tacogips/vemna/impl-plans/active/{p6-graphql-schema,p6-server-http,p6-server-auth,p6-server-passkeys,p6-server-distributed,p6-telemetry-hook}.md` (if present) and `/Users/taco/gits/tacogips/riela/Sources/{RielaGraphQL,RielaServer,RielaTelemetry,RielaHook}/`.
- `p6-sandbox-publicweb.md` upstream refs: `/Users/taco/gits/tacogips/vemna/impl-plans/active/{p6-sandbox,p6-publicweb}.md` (if present), `/Users/taco/gits/tacogips/riela/Sources/{RielaAdapters/NativeProcessSandbox.swift,RielaAdapters/SeatbeltSandbox.swift,CRielaPublicWeb/CRielaPublicWeb.c,RielaCLI/PublicWebHTTP.swift,RielaCLI/Resources/PublicWebBrowser.py}`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT write Rust production code in `src/` or edit `Cargo.toml`, `mise.toml`, `design-docs/`, `formal/`, `impl-plans/README.md`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT expose `/note`, `GET /note/register`, removed `/api/v1/workflow-editor/generations`, dead GraphQL stub fields (`U-P7-04`), or `"gateway"` in user-facing CLI/help/error/SDL text (`D12`).
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/active/p6-server-http-graphql.md` (Crates: `noko-graphql`, `noko-server`, `noko-telemetry`, `noko-hook`)
Must specify task table, module trees, public Rust trait/struct/enum signatures, invariants, pitfalls, test matrices, verification commands, and Lean traceability (`ServerAuthSandbox.lean`) covering:
1. **`noko-graphql` (`async-graphql` Unified Executable Schema — 98 Executable Roots, Zero Dead Stubs)**:
   - Enumerate all **98 executable roots** (**32 Queries / 66 Mutations**: all 93 upstream executable roots from `design-server-cli-bots-ask.md` §2.1 across Workflow Registry, Execution & Session Control, Workflow Definition & History, Routine, Task Handover, Console, Configuration with all 10 `config_mutation_fields()`, Bots/Activity/Memory/Jobs/Catalog/Pairing/Remotes, Ask, plus 5 D20 Plugin roots: `plugins`, `plugin`, `enablePlugin`, `disablePlugin`, `runPluginAction`). Explicitly exclude all 17 dead upstream stub fields (`U-P7-04`).
   - Include the **Host Surface Profile Matrix** (`serve machine`, `serve browser`, `CLI/library`, `noko-app`) controlling mounted domain modules per host.
   - Specify pre-execution **all-operations** `ScopePolicy` authorization check (§7.2, `U-P7-05`: 30 Read + 2 Admin Queries; 46 Operate + 20 Admin Mutations; fail-closed on unknown field; CI SDL bijection test).
   - Specify **Selected-Operation Envelope & Report Size Alignment (`W7-DES-01`)**: `5 MiB` (`5_242_880` bytes) HTTP transport cap on `POST /graphql`; preflight enforces `5 MiB` raw-body allowance **strictly** when the validated selected executable operation is a `Mutation` whose resolved root fields consist **solely** of `Mutation.reportAttempt` (rejecting unselected `reportAttempt` documents and mixed-root selected operations above `2 MiB` with `413` / `PAYLOAD_TOO_LARGE`, and rejecting ambiguous multi-operation documents without a matching `operationName`); `Mutation.reportAttempt` enforces its `4 MiB` (`4_194_304` byte) decoded report limit.
   - Specify producer identity fields: optional top-level `origin: BotOrigin` on `ProviderListPayload`, `ProviderPayload`, `ModelCatalogPayload`, plus `extensions.origin = { serverId, serverName }` and HTTP response header `X-Noko-Server-Id` (`W7-DES-06`).
2. **`noko-server` (`axum` + `tower` + `hyper` + `webauthn-rs`)**:
   - Listener & `ConnectionLimits`: `max_connections` (default `128`, `>= 1`), `request_read_timeout` (`15s`, `[10ms, 300s]`), `32 KiB` headers (`431`), exact per-route body caps (`5 MiB` `/graphql` with `2 MiB` non-`reportAttempt`-only preflight and `4 MiB` decoded `reportAttempt`, `2 MiB` `/distributed/v1/worker` & `/api/v1/*`, `64 KiB` `/api/v1/auth/*`, `4 KiB` `/api/v1/pairing/redeem`), duplicate `Host` rejection (`403 invalid_host`), percent-decoded path NUL/`\`/`.`/`..` rejection (`U-P6-09`), security headers (`X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, `Cache-Control: no-store` on auth/pairing/worker), graceful shutdown (`503 Server stopping`).
   - Exact 7-tier route precedence table (§2.2): `1. POST /api/v1/pairing/redeem` (pre-auth), `2. POST /distributed/v1/worker`, `3. /api/v1/auth/*`, `4. GET /healthz, /overview` (`serviceName = "noko"`), `5. POST /graphql`, `6. /api/v1/*`, `7. Static SPA Asset Resolver` (no `/note`, no `/note/register`).
   - **Request Security Gate & Two-Stage Ordered Bearer Dispatch (`WebRequestSecurity`, `U-P6-03`, `W7-DES-02`)**: case-insensitive ASCII `Host`, exact `Origin`, constant-time `X-Noko-CSRF` (legacy `X-Riela-CSRF`), trimmed `application/json`; native bearer dispatch checks **Stage 1 `PluginInvocationRegistry` (`noko_plg_` tokens)** FIRST (active -> `Principal::Plugin(ctx)`, unconditional `403` on owner-control ops; revoked/unknown `noko_plg_` -> fail-closed `401` with ZERO fallthrough to `ApiKeyStore`/owner/anonymous) and **Stage 2 `ApiKeyStore` (`Purpose::Client`)** SECOND (explicit anonymous policy scope when `require_client_key == false`, never silent `Admin`, `U-P7-09`).
   - **Static Asset Resolver (`U-P6-04`)**: `noko-fsafe::Root` (`openat(O_NOFOLLOW)` per component), reserved namespaces, CSP, cache headers, 6-path search order.
   - **Scoped `ApiKeyStore` (`U-P6-01`, `U-P6-05`, `W7-DES-05`)**: `noko-fsafe::Root` + `noko-flock` (`api-keys.lock`), SHA-256 hex digests, `Zeroizing` raw tokens, `Purpose::{Client, Worker}`, `Scope::{Read, Operate, Admin}` (missing legacy scope defaults fail-closed to `Read`), shared persisted `GrantActivation::{Provisional, Active, Revoked}` where `verify` admits a key **iff** `activation == Active && revoked_at.is_none() && unexpired` (keeping `Provisional` unusable across all live readers and restarts), constant-time full scan, 60s `touch`.
   - **WebAuthn `PasskeyService` (`webauthn-rs`, `U-P6-05`, `U-P6-10`)**: origin validation, `"Noko"` RP name, `noko-fsafe` `0600` atomic `credentials.json`, isolated capacity/rate buckets (256 ceremonies, 256 device codes, 60 starts/60s per bucket, 32 creds/user, 1024 sessions @ 8h TTL, 900s invitations), strict `UserVerification::Required`, `crossOrigin != true`, CBOR depth `<= 16`, backup flag & `sign_count` checks, immediate revocation check in `is_authenticated`.
   - **Distributed Worker Router (`/distributed/v1/worker`) & Serving Controller / Admission Control**: exact 6 operations (`register`, `claim`, `renew`, `events`, `complete`, `stopped`), `Purpose::Worker` only, `409 execution_conflict` / `404`, JSONL admission frames (`120s` lease, `1 MiB` frame cap).
3. **`noko-telemetry` & `noko-hook` (`U-P7-10`)**:
   - OTLP/HTTP JSON exporter over `noko-httpx` + `tracing`, `EnvMap` config, 2048-record bounded ring buffer, secret-redacting attribute allowlist (256-char cap), traceparent/tracestate/baggage, EINTR/EPIPE-safe writers, `NoOp`/`InMemory`.
   - Unified `HookVendor` (`codex`, `claude`/`claude-code`, `cursor`, `gemini`), stdin JSON default (`--dry-run` for synthetic test payload), 34 canonical hook events, `noko-redact` depth-20 scrubbing, `NOKO_HOOK_STRICT`.

### Deliverable 2: `impl-plans/active/p6-sandbox-publicweb.md` (Crates: `noko-sandbox`, `noko-publicweb`)
Must specify task table, module trees, public Rust trait/struct/enum signatures, invariants, pitfalls, test matrices, verification commands, and Lean traceability (`ServerAuthSandbox.lean`, `PublicWebPolicy.lean`) covering:
1. **`noko-sandbox` (`U-P6-06`, `W7-DES-02`)**:
   - `SandboxBackend::{Auto, Seatbelt, Bubblewrap, Container}` with fail-closed selection (ZERO silent unsandboxed fallback; `PolicyBlocked` on missing binary/unsupported OS).
   - `SandboxIpcProfile::{GeneralCommand, PluginIpc}`:
     - Path, credential & env invariants: non-empty canonical `working_dir`, reject `/`, reject control chars `< 0x20`/`0x7f`, strict logical+physical disjointness between `credential_paths` and writable roots, `inherit_env = false`, isolated `HOME`/`TMPDIR`, reject `LD_*`/`DYLD_*` and reserved keys.
     - **Reserved Owner Path Exclusion Even Under Broad Workflow Mounts (`W7-DES-02`)**: `validate_sandbox_policy` rejects any read/write/working/credential root that equals, is a descendant of, or is an ancestor of `{ <app_root>/control.sock, <app_root>/operator, <app_root>/api-auth, ~/.noko/web-auth }`.
     - **macOS Seatbelt**: strict `(version 1) (deny default)`, no blanket `(allow file-read*)` or `(allow mach-lookup)`, explicit `(deny file* ...)` + `(deny network-outbound (local unix-socket (literal "<control.sock>")))`, and under `PluginIpc` permits ONLY `(allow network-outbound (local unix-socket (literal "<canonical plugin-api.sock>")))`.
     - **Linux Bubblewrap + Classic BPF Seccomp**: direct `noko-procrun` argv-only launch passing BPF on `fd 3` (`ExtraFiles`, ZERO `/bin/sh`), `--unshare-all --unshare-user --disable-userns --assert-userns-disabled --cap-drop ALL`, killing foreign ABI, `EPERM` on x32 and `io_uring` (`425`/`426`/`427`), `GeneralCommand` allowing `socket(AF_INET|AF_INET6)` + `socketpair(AF_UNIX, SOCK_STREAM)`, and `PluginIpc` allowing `socket(AF_INET|AF_INET6|AF_UNIX, SOCK_STREAM)` + single-file `--bind <plugin-api.sock>` in the isolated mount namespace (with host `control.sock` strictly filesystem pathname-only, never abstract Unix socket).
     - **OCI Container Runtime**: `--rm`, dropped caps, read-only rootfs where supported, budget env vars, exit `125` on isolation failure, `PluginIpc` bind-mounting ONLY `<app_root>/plugin/plugin-api.sock`.
   - Cross-process `noko-flock` admission pool (`capacity 1..=64`, `weight`, 25ms poll, no `dup`), ephemeral `0700` credential projection (`0400`/`0600` via `noko-fsafe`), hidden `noko __noko-node-worker` (legacy `__riela-node-worker`, v4 stdin / v2 stdout JSONL `<= 64 MiB`, guest refusal exit `112`).
2. **`noko-publicweb` (Pure Rust, `U-P6-07`, `U-P6-11`, `W7-DES-04`, C1)**:
   - Single authoritative `is_public_ip` classifier shared identically across HTTP mode, Browser mode, and `PublicWebPolicy.lean`: all 15 blocked IPv4 CIDRs with exact RFC 6890 exceptions `192.0.0.9` and `192.0.0.10` (C1); IPv6 global unicast `2000::/3` minus `2001::/23`, `2001:db8::/32`, `2002::/16`, `3fff::/20`, with `::ffff:0:0/96` delegating to IPv4.
   - Bounded async DNS (`tokio::sync::Semaphore(8)`, cancellable, `1..=128` answers, ALL answers public), pinned port-443 TLS dialer (`rustls` SNI + cert verification + post-connect `peer_addr()` check), `https://` only, `RefuseRedirects`, no proxy/cookies/`.netrc`/ambient auth, caps (`<= 4096` URL, `<= 253` host, `<= 20` blocked hosts, upfront rejection of hex/octal/shorthand IPv4, `<= 3` manual redirect hops re-validating destination + `noko-regexpx` `allowed_url_pattern`, HTTP `200`/`304`, conditional headers only with CRLF guard).
   - `parse_xml` (`quick-xml`, `<= 8 MiB`, rejecting ANY `<!DOCTYPE` or DTD subset) + `feed-rs`; `parse_html` (`scraper`, `<= 8 MiB`).
   - **Mediated Browser Reader (`W7-DES-04`, `U-P6-11`)**: `mode: auto | http | browser`, embedded Playwright bridge staged `0700`/`0400`, launched inside `noko-sandbox` (`network_policy = Denied`), `headless=True`, `chromium_sandbox=True`, `offline=True`, `service_workers="block"`, `accept_downloads=False`, Chromium flags disabling background networking/UDP/DNS prefetch, init script disabling `RTCPeerConnection`/`webkitRTCPeerConnection`/`WebTransport`, `context.route_web_socket("**/*", close)`, `context.route("**/*", ...)` allowing `GET`/`HEAD` only, stripping `Set-Cookie`, routing EVERY navigation, subresource, and redirect hop through the single guarded `noko-publicweb` fetch contract (`<= 100` reqs, `<= 20 MiB` total, `<= 2 MiB`/response, `<= 3` redirect hops).
   - Fixed-origin `discovery_exa` (`https://openrouter.ai/api/v1/chat/completions`, `<= 50 KB` req, `<= 500 KB` resp, `Zeroizing` bearer token).

---

## Parallel Execution and Edit Safety Protocol
- Read `design-docs/specs/design-server-cli-bots-ask.md` freshly before writing.
- Touch ONLY this plan's declared `writePaths` (`sharedPaths: []`, `artifactRoots: []`):
  - `impl-plans/active/p6-server-http-graphql.md`
  - `impl-plans/active/p6-sandbox-publicweb.md`
  - `impl-plans/active/wave7-plans-p6-server-sandbox.md`

---

## Verification Commands and Required Evidence

```bash
test -s impl-plans/active/p6-server-http-graphql.md \
  && test -s impl-plans/active/p6-sandbox-publicweb.md \
  && wc -l impl-plans/active/p6-server-http-graphql.md impl-plans/active/p6-sandbox-publicweb.md \
  && rg -n 'reportAttempt|5 MiB|noko_plg_|PluginInvocationRegistry|Provisional|X-Noko-Server-Id|ServerAuthSandbox\.lean' impl-plans/active/p6-server-http-graphql.md \
  && rg -n 'PluginIpc|192\.0\.0\.9|offline=True|route_web_socket|getpeername|DOCTYPE|PublicWebPolicy\.lean|ServerAuthSandbox\.lean' impl-plans/active/p6-sandbox-publicweb.md
```
Expected evidence: both plan files exist, are non-empty, each `< 1000` lines, contain zero emojis, and both `rg` checks exit `0`.

---

## Completion Criteria
- [x] `impl-plans/active/p6-server-http-graphql.md` authored covering all 98 GraphQL roots, host surface profiles, selected-operation sizing (`W7-DES-01`), Stage 1 `noko_plg_` bearer dispatch (`W7-DES-02`), `Provisional`/`Active`/`Revoked` `ApiKeyStore` (`W7-DES-05`), `X-Noko-Server-Id` (`W7-DES-06`), passkeys, worker router, telemetry, hooks, test matrix, and `ServerAuthSandbox.lean` traceability.
- [x] `impl-plans/active/p6-sandbox-publicweb.md` authored covering `noko-sandbox` (`PluginIpc`, reserved owner path exclusion, direct fd-3 BPF, Seatbelt, Container, admission pool, node worker) and `noko-publicweb` (C1 IP classifier, pinned DNS/TLS, DOCTYPE rejection, mediated offline browser reader `W7-DES-04`, Exa discovery), test matrix, and Lean traceability.
- [x] Verification command passes with exit status `0` and both files `< 1000` lines.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Phase 6 plans authored)
**Tasks Completed**: Authored both Phase 6 plans and verified required content and line counts (150 and 106 lines).
**Blockers**: None.
**Notes**: Formal review and downstream Rust implementation remain separate workflow steps. The accepted design specifies 8,000,000-byte parser caps.
