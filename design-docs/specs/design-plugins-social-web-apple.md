# Official Plugins (Social, Messaging, Web, Storage, Document) and Standalone macOS Apple CLI Design

This document specifies the Rust-native architecture, behavioral contracts, compile-time tier isolation, D20 `herdr`-style plugin manifests, security boundaries, upstream defect remediations (`D21`), and Lean 4 formal specification boundaries (`D17`) for Wave 4 (`PLAN-WAVE-4`) of **noko**:

1. **Social Official Plugins (4)** — **X** (`noko-x-{reader,writer}`), **Instagram** (`noko-instagram-{reader,writer}`), **Meta Marketing** (`noko-meta-marketing-{reader,writer,deleter,trusted-head-broker}`), and **TikTok Business** (`noko-tiktok-business-{reader,writer}`).
2. **Messaging Official Plugins (2)** — **Resend** (`noko-resend-{reader,writer}`) and **Thread** (`noko-thread-{reader,writer}`).
3. **Web & Event Relay Official Plugins (2)** — **Web** (`noko-web`, plus the shared public-web SSRF IP guard contract) and **Webhooky** (`noko-webhooky`).
4. **Storage & Document Official Plugins (2)** — **S3** (`noko-s3`) and **Anydoc** (`noko-anydoc`).
5. **Standalone macOS Apple CLI Tools (D16)** — **Apple** (`noko-apple`, `noko-apple-reader`, `libexec/NokoAppleNotifier.app`), strictly standalone macOS utilities and **NOT** built-in `noko` workflow plugins.

This design enforces binding owner decisions **D1-D21** in [decisions.md](decisions.md), aligns with [architecture.md](architecture.md), [command.md](command.md), [dependencies.md](dependencies.md), and [design-lean-verification.md](design-lean-verification.md), and governs the six Wave 4 Phase 3 implementation plans (`impl-plans/active/p3-*.md`) and five Lean 4 modules (`formal/NokoSpec/Plugins/SocialWebApple/*.lean`).

> **Phase Scope**: Wave 4 is planning and Lean 4 formal specification only (`D17`). No Rust production code in `src/` or `crates/`, and no edits to `Cargo.toml`, `mise.toml`, `architecture.md`, `command.md`, or `decisions.md`, occur in this wave.

---

## 1. Architecture, Crate Topology, and Cross-Cutting Contracts

### 1.1 Workspace Crate, Binary, Plan, and Lean 4 Mapping

Per **D19** and **D20**, every one of the 10 official integrations is a loosely-coupled Cargo workspace package under `crates/plugins/<name>/` paired with thin, compile-time tier-isolated binary entrypoints under `bins/noko-*` and a declarative `noko-plugin.toml` manifest. Apple (`crates/plugins/apple/`) is a standalone macOS CLI package (`D16`) with **no** `noko-plugin.toml`.

| Domain | Workspace Crate(s) (`crates/plugins/<name>`) | Standalone Binaries (`bins/`) | Mode (`D20`/`D16`) | Phase 3 Impl Plan | Lean 4 Spec Module |
|---|---|---|---|---|---|
| **X** | `crates/plugins/x/{core,read,write,cli}` | `noko-x-reader`, `noko-x-writer` | Official plugin + standalone CLI (macOS + Linux) | `impl-plans/active/p3-plugin-x-instagram.md` | `SocialWebApple.SocialTierPolicy` |
| **Instagram** | `crates/plugins/instagram/{core,read,write,webhook,cli,cli-reader,cli-writer}` | `noko-instagram-reader`, `noko-instagram-writer` | Official plugin + standalone CLI (macOS + Linux) | `impl-plans/active/p3-plugin-x-instagram.md` | `SocialWebApple.SocialTierPolicy` |
| **Meta Marketing** | `crates/plugins/meta-marketing/{core,catalog,read,deleter,trustedhead,journal,write,cli-reader,cli-deleter,cli-writer,cli-broker}` | `noko-meta-marketing-reader`, `-writer`, `-deleter`, `-trusted-head-broker` | Official plugin (reader/writer/deleter) + standalone CLI (all 4; broker excluded from plugin actions) (macOS + Linux) | `impl-plans/active/p3-plugin-meta-tiktok.md` | `SocialWebApple.SocialTierPolicy` |
| **TikTok Business** | `crates/plugins/tiktok-business/{core,read,write,cli-reader,cli-writer}` | `noko-tiktok-business-reader`, `noko-tiktok-business-writer` | Official plugin + standalone CLI (macOS + Linux) | `impl-plans/active/p3-plugin-meta-tiktok.md` | `SocialWebApple.SocialTierPolicy` |
| **Resend** | `crates/plugins/resend/{core,model,read,write,cli,cli-reader,cli-writer}` | `noko-resend-reader`, `noko-resend-writer` | Official plugin + standalone CLI (macOS + Linux) | `impl-plans/active/p3-plugin-resend-thread.md` | `SocialWebApple.SocialTierPolicy` |
| **Thread** | `crates/plugins/thread/{core,read,write,cli,cli-reader,cli-writer}` | `noko-thread-reader`, `noko-thread-writer` | Official plugin + standalone CLI (macOS + Linux) | `impl-plans/active/p3-plugin-resend-thread.md` | `SocialWebApple.SocialTierPolicy` |
| **Web** | `crates/plugins/web/{core,scrape,strategy,store,rest,llm,learn,collect,cli}` | `noko-web` | Official plugin + standalone CLI (macOS + Linux) | `impl-plans/active/p3-plugin-web-webhooky.md` | `SocialWebApple.WebPublicIpGuard` |
| **Webhooky** | `crates/plugins/webhooky/{core,stream,verify,cli}` | `noko-webhooky` | Official plugin (stream + verify actions) + standalone CLI (macOS + Linux) | `impl-plans/active/p3-plugin-web-webhooky.md` | `SocialWebApple.WebhookySecurity` |
| **S3** | `crates/plugins/s3/{core,config,credfile,sigv4,authz,pagetoken,protocol,backend-posix,backend-upstream,backend-smb,app,server,cli}` | `noko-s3` | Official plugin (`startup` + actions) + standalone CLI (macOS + Linux) | `impl-plans/active/p3-plugin-s3-anydoc.md` | `SocialWebApple.S3AnydocPolicy` |
| **Anydoc** | `crates/plugins/anydoc/{core,native,external,cli}` | `noko-anydoc` | Official plugin (`file-markdown-convert`) + standalone CLI (macOS + Linux) | `impl-plans/active/p3-plugin-s3-anydoc.md` | `SocialWebApple.S3AnydocPolicy` |
| **Apple (macOS)** | `crates/plugins/apple/{core,config,filestore,osa,writeretry,gql,schema,native,calendar,notes,mail,notifications,clock,phone,permissions,read,write,cli,cli-reader,cli-full,notifier-helper}` | `noko-apple`, `noko-apple-reader`; `libexec/NokoAppleNotifier.app` | **Standalone macOS CLI ONLY (`D16`)**; NOT a workflow plugin; non-macOS stubs compile cleanly | `impl-plans/active/p3-apple-macos.md` | `SocialWebApple.ApplePlatformGate` |

```mermaid
flowchart TD
    L0["Layer 0: crates/foundation/* (fsafe, flock, httpx, retry, sqlitex, procrun, kinko, redact, clock, cliargs, buildinfo)"]
    L1["Layer 1: crates/sdk/* (noko-tool-kit, noko-oauth, noko-acp)"]
    PLUGS["Layer 3: Official Plugins (crates/plugins/{x,instagram,meta-marketing,tiktok-business,resend,thread,web,webhooky,s3,anydoc})"]
    APPLE["Layer 3 (D16 Standalone Only): crates/plugins/apple (no noko-plugin.toml)"]
    BINS["Thin Binaries: bins/noko-* (tier-isolated Cargo packages)"]
    L5["Layer 5: noko-plugin & noko-events (zero compile-time dep on Layer 3)"]

    L1 --> L0
    PLUGS --> L1
    PLUGS --> L0
    APPLE --> L1
    APPLE --> L0
    BINS --> PLUGS
    BINS --> APPLE
    L5 -. "noko-plugin.toml subprocess (noko-procrun)" .-> BINS
```

### 1.2 Binding Cross-Cutting Invariants (D1-D21)

1. **D20 Strict Loose Coupling (External vs. Approved Intra-Plugin Edges)**:
   - **External workspace dependency boundary**: Every crate under `crates/plugins/<P>/*` may depend externally ONLY on Layer 0 (`crates/foundation/*`) and Layer 1 (`noko-tool-kit`, `noko-oauth`, `noko-acp`). It MUST NEVER depend on Layer 2 (`noko-ai-agents`), any OTHER plugin package `crates/plugins/<Q>/*` (`Q != P`), Layer 4 (`crates/core/*`), Layer 5 (`crates/services/*`), or Layer 6 (`crates/app/*`, `crates/desktop/*`).
   - **Approved intra-plugin dependency DAG (same plugin `<P>`)**: Within a single plugin `<P>`, workspace crates form an acyclic internal tier DAG: `<P>-core` (and shared non-privileged support crates such as `model`, `catalog`, `webhook`, `trustedhead`, `journal`) sit at the base; tier crates (`<P>-read`, `<P>-write`, `<P>-deleter`, `<P>-broker`, `<P>-cli*`) depend on `<P>-core` and permitted internal support crates of `<P>` only, never on forbidden sibling tier crates.
   - **Host isolation**: Conversely, `noko-plugin`, `noko-events`, and all Layer 4/5/6 crates have ZERO compile-time dependency on `crates/plugins/*`. All plugin invocation uses `noko-plugin.toml` subprocesses via `noko-procrun` / `noko-sandbox`.
   - Enforced automatically by `noko-archtest` over the full transitive `cargo metadata` closure (asserting both external Layer 0/1 confinement and zero reachable forbidden intra-plugin tier crates).
2. **Compile-Time Tier Isolation (No Feature-Unification Leakage)**:
   - Every tiered plugin (X, Instagram, Meta Marketing, TikTok Business, Resend, Thread, and standalone Apple) splits read, write, deleter, and broker code into separate Cargo library crates.
   - Each thin binary crate under `bins/noko-<P>-<tier>` depends ONLY on Layer 0/1 crates + `<P>`'s permitted internal tier crate(s) (for example, `bins/noko-x-reader` depends on `noko-plugin-x-{core,read,cli}` and forbids `noko-plugin-x-write`). `noko-archtest` verifies over the transitive dependency closure that zero forbidden tier crates, zero cross-plugin crates, and zero Layer 2/4/5/6 crates are reachable.
   - All six tiered plugins plus standalone Apple enforce **both** compile-time isolation AND runtime command-table/capability checks (upgrading upstream runtime-only Instagram and Thread to full compile-time isolation per D19/D20).
3. **D20 Dual Execution (`noko-plugin.toml` + Standalone CLI)**:
   - Every official plugin package (all 10 except Apple) ships a declarative `noko-plugin.toml` manifest with `id`, `name`, `version`, `min_noko_version`, `description`, `platforms = ["macos", "linux"]`, and `[[actions]]` (plus optional `[[startup]]` for `s3`).
   - Each `[[actions]]` entry pins a single tier `executable` (e.g., `noko-x-reader`), declares explicit single-token `workflow_ids` (canonical `noko/<name>` and supported legacy `riela/<name>` aliases), and declares minimal `host_scopes` (default `[]`). Workflow arguments, `--variables`, and `-- [args...]` are forwarded strictly as inputs and can never select a higher-tier executable.
   - Subprocesses receive `NOKO_BIN_PATH`, plugin-scoped `NOKO_SOCKET_PATH`/`NOKO_API_URL`, per-invocation `NOKO_PLUGIN_AUTH_TOKEN`, `NOKO_PLUGIN_ID`, `NOKO_PLUGIN_ROOT`, `NOKO_PLUGIN_CONFIG_DIR`, `NOKO_PLUGIN_STATE_DIR`, and `NOKO_PLUGIN_EVENT_JSON`.
4. **D12 & D14 Naming Discipline**:
   - All shipped binaries and Homebrew formulas use `noko-*` naming (`command.md` Section 5).
   - User-facing CLI names, `--help` usage text, error prose, logs, diagnostics, `noko-plugin.toml` descriptions, and Homebrew formula descriptions MUST NOT contain the word `"gateway"`.
   - Retained external environment variable names (e.g., `X_GW_*`, `INSTAGRAM_GATEWAY_CONFIG`, `META_ACCESS_TOKEN`, `TIKTOK_BUSINESS_GATEWAY_CONFIG`, `RESEND_API_KEY`, `THREADS_ACCESS_TOKEN`, `WEB_GATEWAY_CONFIG`, `APPLE_GATEWAY_*`) and on-disk compatibility directories/paths (e.g., `~/.config/instagram-gateway/config.toml`, `.s3-gateway-objects`) are confined strictly to internal `env.rs` / `compat.rs` lookup tables and never printed in D12 user-facing prose.
   - Where a canonical `NOKO_*` env variable and a legacy alias are both set to distinct non-empty values, `env.rs` fails closed with an invalid-configuration conflict error.
5. **Composition-Root Environment Isolation & Fail-Closed Test Guards**:
   - Zero library crates call `std::env::var`, `std::env::var_os`, or `std::env::vars`. Thin `bins/noko-*/src/main.rs` entrypoints snapshot the process environment once into an immutable `EnvMap` (`BTreeMap<String, String>`) and pass it explicitly per invocation.
   - Production wiring (`ProductionDeps` / `LiveDeps`) is invoked ONLY from `bins/noko-*/src/main.rs`. Default/empty test dependency structs fail closed (never hitting real networks, real `kinko`, real browsers, or live macOS frameworks). Live integration tests are gated behind `NOKO_TEST_LIVE_<AREA>=1` and disabled by default.
6. **Secret Redaction & Zeroization**:
   - All bearer tokens, OAuth secrets, API keys, PEM keys, HMAC secrets, and SigV4 secrets are stored in `secrecy::SecretString` / `Zeroizing<Vec<u8>>` with redacted `Debug`/`Display`.
   - Redaction runs over the FULL error/response text BEFORE any truncation, scrubbing exact active secret sentinels, URL-encoded secret forms, `Authorization` headers, sensitive query keys (`access_token`, `client_secret`, `appsecret_proof`, `apikey`, `code`, `signed_request`, `input_token`), and sensitive JSON fields.
7. **Rust-Native Code Hygiene (`D19`)**:
   - Every Rust source file stays strictly below 1,000 lines.
   - All 10 official plugin crates inherit workspace `[lints] workspace = true` (`unsafe_code = "forbid"`). Only `crates/plugins/apple` overrides `[lints.rust]` to `unsafe_code = "deny"` strictly for `#[cfg(target_os = "macos")]` item-scoped FFI/ObjC bridges (if used alongside Swift helpers per `D16`), with zero crate-level `#![allow(unsafe_code)]`.

### 1.3 Official Plugin Manifest & Workflow Identifier Registry (D20)

| Plugin `id` | `[[actions]]` Name | Pinned Executable | `workflow_ids` (Canonical + Legacy) | `host_scopes` |
|---|---|---|---|---|
| `x` | `read` | `noko-x-reader` | `["noko/x-read", "riela/x-gateway-read", "riela/x-gateway-reader"]` | `[]` |
| `x` | `collect` | `noko-x-reader` (`collect`) | `["noko/x-collect", "riela/x-collect"]` | `[]` |
| `x` | `digest` | `noko-x-reader` (`digest`) | `["noko/x-digest", "riela/x-digest"]` | `[]` |
| `x` | `write` | `noko-x-writer` | `["noko/x-write", "riela/x-gateway-write"]` | `[]` |
| `instagram` | `read` | `noko-instagram-reader` | `["noko/instagram-read", "riela/instagram-gateway-read"]` | `[]` |
| `instagram` | `write` | `noko-instagram-writer` | `["noko/instagram-write", "riela/instagram-gateway-write"]` | `[]` |
| `meta-marketing` | `read` | `noko-meta-marketing-reader` | `["noko/meta-marketing-read", "riela/meta-marketing-gateway-read"]` | `[]` |
| `meta-marketing` | `write` | `noko-meta-marketing-writer` | `["noko/meta-marketing-write", "riela/meta-marketing-gateway-write"]` | `[]` |
| `meta-marketing` | `delete` | `noko-meta-marketing-deleter` | `["noko/meta-marketing-delete", "riela/meta-marketing-gateway-delete"]` | `[]` |
| `tiktok-business` | `read` | `noko-tiktok-business-reader` | `["noko/tiktok-business-read", "riela/tiktok-business-gateway-read"]` | `[]` |
| `tiktok-business` | `write` | `noko-tiktok-business-writer` | `["noko/tiktok-business-write", "riela/tiktok-business-gateway-write"]` | `[]` |
| `resend` | `read` | `noko-resend-reader` | `["noko/resend-read", "riela/resend-gateway-read"]` | `[]` |
| `resend` | `write` | `noko-resend-writer` | `["noko/resend-write", "riela/resend-gateway-write"]` | `[]` |
| `thread` | `read` | `noko-thread-reader` | `["noko/thread-read", "riela/thread-gateway-read"]` | `[]` |
| `thread` | `write` | `noko-thread-writer` | `["noko/thread-write", "riela/thread-gateway-write"]` | `[]` |
| `web` | `collect` | `noko-web` (`collect`) | `["noko/web-collect", "riela/web-collect"]` | `[]` |
| `web` | `fetch` | `noko-web` (`fetch`) | `["noko/web-fetch"]` | `[]` |
| `web` | `rest` | `noko-web` (`rest`) | `["noko/web-rest"]` | `[]` |
| `web` | `strategy` | `noko-web` (`strategy`) | `["noko/web-strategy"]` | `[]` |
| `webhooky` | `stream` | `noko-webhooky` (`stream`) | `["noko/webhooky-stream"]` | `[]` (`noko-events` reads stdout JSONL; optional `events:emit:*` only for explicit one-shot emit) |
| `webhooky` | `verify` | `noko-webhooky` (`verify`) | `["noko/webhooky-verify"]` | `[]` (mandatory cross-invocation replay store under `NOKO_PLUGIN_STATE_DIR`) |
| `s3` | `serve` (`[[startup]]`) / `check` | `noko-s3` | `["noko/s3-check"]` | `[]` |
| `anydoc` | `workflow-convert` | `noko-anydoc` (`workflow-convert`) | `["noko/file-markdown-convert", "riela/file-markdown-convert"]` | `[]` |
| `apple` | **FORBIDDEN (`D16`)** | Standalone only: `noko-apple`, `noko-apple-reader` | Excluded (`noko/apple-*` and `riela/apple-gateway-*` fail closed) | N/A |

---

## 2. Social Official Plugins

### 2.1 X (`crates/plugins/x`, `bins/noko-x-{reader,writer}`)

**Upstream baseline**: `vemna/impl-plans/completed/p3-x-{core,operations,cli}.md`, `x-gateway` (`v0.1.27`, 47 source files), and `riela/Sources/RielaCLI/{ProductionNodeAdapter+XGatewaySDKAddon,ProductionNodeAdapter+XCollect,ProductionNodeAdapter+XDigest}.swift`.

- **Crate layout & compile-time isolation**:
  - `noko-plugin-x-core`: error/exit code table (`VALIDATION_ERROR` exit 2, `AUTH_MISSING` 3, `AUTH_INVALID`/`EXPIRED`/`REVOKED` 4, `PERMISSION_DENIED` 5, `RESOURCE_NOT_FOUND` 6, `CONFLICT` 7, `RATE_LIMITED` 8, `UPSTREAM_FAILURE`/`NETWORK_FAILURE` 9, `UNSUPPORTED`/`INTERNAL_ERROR` 10), provider diagnostics, textual GraphQL scanner (`gqlscan`: lexing, balanced literals, argument extraction, single-operation enforcement, directive/fragment-spread rejection), embedded public SDL (`schema.graphql`) + capability table, request encoders (`api.twitter.com`, `api.x.com`, `upload.twitter.com`), OAuth 1.0a signer (RFC 5849), OAuth 2.0 PKCE loopback login (`noko-oauth` + `noko-kinko`), `doctor`, `ResourceUsage`, `UserMemory` (`X_GW_USER_MEMORY_JSON[_n]`/`_PARTS`), shared response projectors, and `Executor` frame.
  - `noko-plugin-x-read`: all **82 Query operations** (timelines, `followingTimeline` bounded aggregate, posts, users, search, lists, DMs, reply hydration capped at 25 expansions, 38 OpenAPI parity queries, 2 file-download queries, extended/MCP parity queries), `stream` (`sample` `/2/tweets/sample/stream`, `filtered` `/2/tweets/search/stream`, bounds `max_events` 1..=1000 default 100, `duration` 1s..=86400s default 30s, reconnect backoff), plus the **three read-only workflow adapter engines** (`sdk_reader`, `collect`, `digest` detailed below).
  - `noko-plugin-x-write`: all **65 Mutation operations** (posts, social, lists, DMs, 33 OpenAPI parity mutations, 3 file-upload mutations, extended/MCP parity mutations, media attachment validation + chunked `INIT`/`APPEND`/`FINALIZE`/`STATUS` uploads for tweet/DM media, article draft/publish).
  - `noko-plugin-x-cli`: argument parser, global flags (`--json`, `--pretty`, `--trace-id`, `--timeout-ms`, `--retry`, `--retry-backoff`, `--retry-base-ms`, `--retry-max-ms`, `--media-root-dir`, auth flags), commands (`auth verify|scopes|oauth2`, `doctor`, `graphql query|schema`, `stream sample|filtered`, `collect`, `digest`, `sdk-query`, `capabilities list|get`, `health`, `version`).
  - `bins/noko-x-reader` depends on `noko-plugin-x-{core,read,cli}` (forbids `noko-plugin-x-write`). `bins/noko-x-writer` depends on `noko-plugin-x-{core,write,cli}` (forbids `noko-plugin-x-read`; rejects queries, `stream`, `collect`, `digest`, and `sdk-query` with `UNSUPPORTED`, exit 10).
- **Workflow Adapter Capabilities (100% Parity with `riela`, Owned by `noko-x-reader` Only)**:
  1. **Reader Workflow Adapters (`noko/x-read`, legacy `riela/x-gateway-read` and `riela/x-gateway-reader` -> `noko-x-reader sdk-query` / `graphql query`)**:
     - **Legacy `riela/x-gateway-read` (container-compat form, `ContainerGatewayAddonExecutor.swift`)**: Accepts `version: "1"` (or omitted) with EITHER structured JSON `config.operation` (+ `arguments`/`select`, enforcing `legacyDocumentByteLimit`) OR legacy `config.queryTemplate` (when `config.operation` is absent, requires non-empty `config.queryTemplate`, forbids `arguments`/`selection`/`select`, and renders template variables against workflow variables); supports `config.providerFailure` with values `"fail"` (default) and `"output"` (`XGatewayProviderFailureMode.parse`); unwraps `{ok: true, data}` so downstream digest nodes read the GraphQL envelope at `xGateway.data` alongside `xGateway.response` and `xGateway.runtime`.
     - **Legacy `riela/x-gateway-reader` (embedded SDK form, `ProductionNodeAdapter+XGatewaySDKAddon.swift`)**: Accepts `version: "1"` (or omitted) with structured `{ operation, arguments, select, postprocess, userCache, usageCache, usageScope }` and `config.providerFailure` (`"fail"` | `"output"`); enforces the strict reader credential env allowlist (runtime owns `X_GW_RETRY`, `X_GW_TIMEOUT_MS`, `X_GW_MEDIA_ROOT_DIR`); exchanges bounded `userCache` (`X_GW_USER_MEMORY_JSON[_n]`/`_PARTS`) and `usageCache` state inside `NOKO_PLUGIN_STATE_DIR` (via `noko-sqlitex`/`noko-fsafe`); emits the `xGateway` payload namespace (`processed` when `postprocess` is set, plus `extensions.{resourceUsage,userCacheStatus,usageCacheStatus}`); routes provider failures as structured output data when `config.providerFailure = "output"`.
     - **Canonical `noko/x-read`**: Accepts either structured operation or `queryTemplate` form with `config.providerFailure` (`"fail"` | `"output"`).
     - **Workflow retry ownership**: All workflow adapter reads (`noko/x-read`, `riela/x-gateway-read`, `riela/x-gateway-reader`, `noko/x-collect`) execute with **adapter-level HTTP retries pinned to `0`** (`--retry 0`, matching `XGatewayReaderSDK.arguments`) and per-request timeouts bounded by the remaining workflow step deadline so the workflow runner owns retries and never multiplies paid X API requests.
  2. **Collector (`noko/x-collect`, legacy `riela/x-collect` -> `noko-x-reader collect`)**: Preserves `ProductionNodeAdapter+XCollect.swift` (`version: "1"` or omitted): config keys strictly subset of `["options", "context", "userCache", "usageCache", "usageScope"]`, 8 MiB encoded config and output payload caps. Executes all X reads through the reader engine (`sdk_reader` with `--retry 0`, never linking `x-write`):
     - `options.mode == "lookup"`: `XLookupCollection` with output byte budget `8_000_000 - context_bytes - 64`.
     - Default (`options.mode == None`): `XAuthorCollector` verifying `accountMe` username == `options.expected` (failing closed with `policyBlocked` on mismatch), validating all imported cursors before the first paid search request, sharding handles across `XCollectionWindow`s, handling `fresh` head probes and `fresh_head_receipt` reuse, deterministic author daily-post sampling (`authorSampling`, `authorDailyPostThreshold`), 11s `searchEndLag` enforcement, 6 MiB post payload ceiling, emitting `{ posts, checkpoint, complete, failures, sampling?, context }` and `when: { always: true }`.
  3. **Digest (`noko/x-digest`, legacy `riela/x-digest` -> `noko-x-reader digest`)**: Preserves all 5 operations of `ProductionNodeAdapter+XDigest.swift` (`version: "1"` or omitted, `config.operation` required), strictly read-only on X APIs (local digest state persistence only, never linking `x-write`):
     - `read-state`: loads `previousState` from private file backend (confined by `noko-fsafe` to private runtime prefixes `.noko-data/`, `.riela-data/`, `.noko-artifact/`, `.riela-artifact/`, `.private/`, `tmp/`, `temp/`, `/tmp/`, `/var/tmp/`, `/var/folders/` or `NOKO_PLUGIN_STATE_DIR`) or local SQLite KV backend (`x-digest` under `NOKO_PLUGIN_STATE_DIR`), resolves `accountUsername` (**D21 `F5` fix**: `workflowInput.accountUsername` > `NOKO_X_DIGEST_ACCOUNT_USERNAME` > `RIELA_X_DIGEST_ACCOUNT_USERNAME` > `X_GW_ACCOUNT_USERNAME`; fails closed with `VALIDATION_ERROR` if unset — zero `@tacogips` default), clamps `maxPosts` to `5..=50`, emits `{ accountUsername, accountUsernameBare, lookbackMinutes, maxPosts, sinceId, windowStartIso, requestedAt, previousState, stateFile/stateBackend, status, addon, stepId }` and `when: { always: true }`.
     - `normalize-fetched-posts`: extracts `xGateway.data.data.followingTimeline.posts`, filters by `[windowStartIso, requestedAt]` and numeric `postId > sinceId`, enriches `postUrl`/`authorUrl`, sorts descending, caps to `maxPosts`, emits `selectedPosts`, `maxFetchedPostId`, `fetchWindow`, `pageInfo`.
     - `validate-summary-output`: validates `topicDigests` against `selectedPosts` by ID (dropping hallucinated IDs), computes `totalViewCount`/`postUserCount`/`userLinks`/`sourcePosts`, formats `replyText`, emits `shouldSendTelegram` and `when: { should_send_telegram }`.
     - `persist-state`: atomically writes `{ lastPostId, updatedAt, retainedTopicCount }` via `noko-fsafe` (file backend) or KV backend when `maxFetchedPostId` is non-empty, emits `persisted` and `when: { should_send_telegram }`.
     - `no-digest-output`: emits `status: "no_digest"`, `shouldSendTelegram: false`, `when: { always: true }`.
- **Retry & redirect safety**:
  - **Standalone CLI (`noko-x-reader`)**: Only `GET` is retried (`AutomaticRetryCount` returns `0` for `POST`/`PUT`/`PATCH`/`DELETE`), with bounded delay `min(base * 2^min(n, 10), max) * jitter` via `noko-retry` + `noko-clock` (`X_GW_RETRY`, default `2`).
  - **Workflow adapter invocations (`noko/x-read`, `riela/x-gateway-read`, `riela/x-gateway-reader`, `noko/x-collect`)**: Adapter-level retries are fixed to `0` (`--retry 0`); the workflow runner owns retry policy and step deadlines.
  - Authenticated requests use `noko-httpx` with `RefuseRedirects` so OAuth1/Bearer tokens never cross hosts.
- **D21 Remediations**:
  1. **CRLF streaming fix**: Upstream `XGatewayStreamExecutor.swift:190` split on Swift `Character("\n")`, failing to split X's `\r\n` frames until EOF. Rust splits bytes cleanly on `\r\n` and `\n`, emitting each complete NDJSON event immediately.
  2. **Pre-response stream transport failure**: Return explicit `NETWORK_FAILURE` (exit 9) instead of silently succeeding with zero events when a connection fails before receiving HTTP headers.
  3. **Path containment & upload size bounds**: Materialized media under `mediaRootDir/<post-id>/`, OpenAPI file downloads, and `x-digest` file state MUST use `noko-fsafe` (`openat(O_NOFOLLOW)`, root-pinned temp + atomic rename, rejecting symlink traversal). OpenAPI file uploads enforce a configurable byte ceiling (default 512 MiB matching X video max, rejecting oversized files before buffering).
  4. **Eliminate personal default `F5`**: No hardcoded `@tacogips` account default in `noko/x-digest` (`read-state`) or anywhere else; require explicit account configuration while preserving all 5 digest operations.
  5. **Rust identity & D12 text**: `version`, `health`, and `auth verify` report `runtime: "rust"` and `noko-x-reader`/`noko-x-writer` with zero `"gateway"` or `"Swift"` wording in user-facing text.

### 2.2 Instagram (`crates/plugins/instagram`, `bins/noko-instagram-{reader,writer}`)

**Upstream baseline**: `vemna/design-docs/specs/design-run13.md` §2, `p3-instagram.md`, `p3-instagram-amendments.md`, `instagram-gateway` (`e791368`).

- **Crate layout & compile-time isolation**:
  - `noko-plugin-instagram-core`: strict TOML subset parser (rejecting unknown keys, unknown tables, duplicate credential IDs; supports `default_credential`, `[[credentials]]`, `login_mode` alias, `provider = "meta-instagram"`), config discovery (`--config` > `INSTAGRAM_GATEWAY_CONFIG` > `$XDG_CONFIG_HOME/instagram-gateway/config.toml` > `$HOME/.config/instagram-gateway/config.toml`), `SecretRef` (`env:<NAME>`, `kinko:<NAME>`), redactor, Graph API `v26.0` client (`https://graph.facebook.com/v26.0` Facebook Login, `https://graph.instagram.com/v26.0` Instagram Login), error/exit-code mapping (0 ok, 3 config/credential, 4 auth/permission/confirmation, 5 transport/provider/decoding/unsupported), and envelopes (`{"ok":true,"data":...,"paging":...}` stdout; `{"ok":false,"error":{"code":...,"message":...}}` stderr).
  - `noko-plugin-instagram-read`: `ReaderService` (account, media, comments, insights, stories, oEmbed, hashtags, mentions, shopping, messaging reads).
  - `noko-plugin-instagram-write`: `WriterService` (publishing, resumable upload `rupload`, comment moderation, messaging send/templates/ice-breakers/persistent-menu, shopping mutations, `AuthorizeMessaging` total decision table).
  - `noko-plugin-instagram-webhook`: 1 MiB body limit, constant-time HMAC-SHA256 `sha256=<64 hex>`, challenge verification, `changes[]` and flat `field`/`value` decoding preserving unknown keys in `additional_fields`, subscription service.
  - `noko-plugin-instagram-cli`, `-cli-reader`, `-cli-writer`: shared scanner (`safeCursor` regex `^[A-Za-z0-9_=-]+$`), `config validate`, `doctor --offline`, and disjoint reader/writer command tables.
  - `bins/noko-instagram-reader` forbids `instagram-write` and `instagram-cli-writer`; `bins/noko-instagram-writer` forbids `instagram-read` and `instagram-cli-reader`. Profile selection also enforces `access_mode = "read"` vs `"write"`.
- **Safety & validation rules**:
  - **Empty retry-safe set**: Every request (reads, writes, `rupload`) executes at most once; `RefuseRedirects` on all requests; transport failures map to `TRANSPORT_FAILED` (exit 5).
  - **Resumable upload (`rupload`)**: Strict URI check — `https`, exact host `rupload.facebook.com`, no port, no query, no fragment, no userinfo; `Authorization: OAuth <token>`, `offset`, `file_size`, streamed body.
  - **Mutation confirmation & input caps**: State-changing commands require `--yes` (checked before config/network, failing with `CONFIRMATION_REQUIRED`, exit 4). JSON input files capped at 262,144 bytes with strict key allowlists for the 5 messaging/template schemas; count bounds enforced (product tags 1..=5, quick replies 1..=13, button template 1..=3, ice breakers 1..=4, persistent menu 1..=3).
- **D21 Remediations**:
  1. **Compile-time tier isolation**: Upgraded from upstream single-library runtime catalog to separate reader/writer crates verified by `noko-archtest`.
  2. **Fix `F11` (`story_insights` webhook field)**: Decode `story_insights` into its typed `InstagramWebhookField::StoryInsights` variant rather than silently dropping it to `Unknown`.
  3. **Fix `F11` (`literal:` inline secrets)**: Reject `literal:<value>` secrets in production TOML config files (`CONFIG_INVALID`, exit 3) so plaintext tokens are never stored in config files; require `env:<NAME>` or `kinko:<NAME>` (unit tests inject secrets via an explicit test resolver trait).

### 2.3 Meta Marketing (`crates/plugins/meta-marketing`, `bins/noko-meta-marketing-{reader,writer,deleter,trusted-head-broker}`)

**Upstream baseline**: `vemna/design-docs/specs/design-run13.md` §3, `p3-meta-marketing-{graph-reader,journal-broker,writer,amendments}.md`, `meta-marketing-gateway` (`b8479b1`).

- **Crate layout & 4-way compile-time isolation**:
  - `noko-plugin-meta-core`: `ApiVersion`, `GraphPath` (relative allowlisted segments only), `GraphQuery` (no reserved names), 4 MiB response cap, `ValidationError`, `Sanitize`, `Digest` (lowercase hex SHA-256), `SecureLocalFile` over `noko-fsafe` (1 MiB cap, `O_NOFOLLOW`, owner/mode check, atomic replace + dir fsync).
  - `noko-plugin-meta-catalog`: compile-time / build-script projection from `meta-capabilities.json` into per-tier static tables so runtime binaries embed ONLY their own surface and never link the full catalog generator.
  - `noko-plugin-meta-read` + `cli-reader` -> `bins/noko-meta-marketing-reader` (forbids `write`, `deleter`, `journal`, `trustedhead`).
  - `noko-plugin-meta-deleter` + `cli-deleter` -> `bins/noko-meta-marketing-deleter` (forbids `read`, `write`, `journal`, `trustedhead`).
  - `noko-plugin-meta-trustedhead` (wire protocol schema 1: `readHead`/`compareAndSetHead`, 4-byte BE length-prefixed frames 1..=8192 bytes, `LOCAL_PEERCRED` on macOS / `SO_PEERCRED` on Linux / fail-closed elsewhere) + `broker` + `cli-broker` -> `bins/noko-meta-marketing-trusted-head-broker` (forbids `core`, `read`, `write`, `deleter`, `journal`). **Never registered as a workflow plugin action** (must run under a dedicated OS UID distinct from the writer).
  - `noko-plugin-meta-journal`: schema v3 `DurableMutationJournal` (SHA-256 length-prefixed record names/identities, hash-chained events, `.namespace`/`.retired`/`.lock`, `prepare`, `transition`, `reconcile`, `compact`, `rotate_namespace`, checkpoint fault injection) + `BrokeredJournal` synchronizing local heads with the broker via one-step CAS.
  - `noko-plugin-meta-write` + `cli-writer` -> `bins/noko-meta-marketing-writer` (forbids `read`, `deleter`).
- **Broker OS permission contract**:
  - Private `--state-dir`: broker-owned (`broker_uid == geteuid()`), exact `0700` (`mode & 0o077 == 0`, no symlink), holding `.head` (`0600`) and `.head.lock`. `--socket` MUST NOT reside inside `--state-dir`.
  - Socket parent directory: broker-owned, dedicated broker-writer group, exact `0750` (`mode & 0o027 == 0`, no symlink, no group-write, no world bits).
  - Unix socket (`--socket`): pre-existing path refused; created `0660` (`mode & 0o007 == 0`); `writer_uid != broker_uid`. Both server and client verify peer UID via kernel credentials (`LOCAL_PEERCRED`/`SO_PEERCRED`). Denial stderr line: `{"ok":false,"error":"broker configuration or request denied"}` (exit 2).
- **Spend safety, journal pipeline, and transport rules**:
  - **MutationPolicy & SpendSafety**: Token-level duplicate-key JSON validator rejects duplicate keys at any depth; denied/high-impact/spend/serving term sets classify every request; any denied term forces risk `.denied`. `SpendSafety` V1 authorizes spend ONLY for `verifiedNonBillableTest` with `0` liability cents.
  - **Plan -> Confirm -> Apply -> Reconcile**: Plan schema v5 (900s expiry, pipe-joined SHA-256 digests). `Apply` transitions `prepared -> inFlight` before sending at most ONE physical HTTP POST. `2xx -> succeeded` (terminal); `4xx` with `descriptor.permits_safe_retry -> failedSafeToRetry` (never auto-retried); any `3xx` or transport ambiguity -> `outcomeUnknown` (exit 70), resolved exclusively via `Reconcile` (`verifiedEffect` / `verifiedNoEffect`).
  - **Paused builders & streaming upload**: Object builders always enforce `status=PAUSED`. Multipart upload streams in 64 KiB chunks with per-chunk `fstat` file-identity verification; public transport upload is denied (`ErrPolicyDenied`).
  - **Reader (GET only) 7-priority retry table** (`MaxAttempts = 3`, bounded delay/elapsed caps): (1) `CauseTimeout` at any stage -> retryable; (2) `Offline()` at any stage -> retryable; (3) `StageConnect + ConnectionRefused` -> retryable; (4) `CauseReset` at `RequestWriting+` -> retryable; (5) remaining `StageDNS` -> terminal; (6) remaining `StageTLS` -> terminal; (7) all other failures -> terminal. HTTP `429` and `5xx` retry under budget; `Collect` enforces max pages/items/bytes; `CursorFromNext` verifies pinned host/version.
- **D21 Remediations**:
  1. **Fix `F2` (`graph post --apply true` bypass)**: Production `cli-writer` fails closed with `policyDenied` (exit 6) BEFORE resolving `META_ACCESS_TOKEN` or touching HTTP transport unless executing through the verified Plan->Confirm->Apply journal + SpendSafety pipeline. Offline `graph post --plan-out` remains fully supported.
  2. **Terminal 3xx mutation safety**: `RefuseRedirects` on BOTH Writer POST and Deleter DELETE transports, refusing even same-host `307`/`308` redirects (body-bearing or bodyless).
  3. **Deterministic overlapping retry classification**: Evaluate `CauseTimeout` and `Offline()` strictly before terminal `StageDNS`/`StageTLS`.
  4. **Deployable distinct-UID socket contract**: Separate `0700` state dir from `0750` socket dir and `0660` socket with dual-end peer UID checks.

### 2.4 TikTok Business (`crates/plugins/tiktok-business`, `bins/noko-tiktok-business-{reader,writer}`)

**Upstream baseline**: `vemna/design-docs/specs/design-run13.md` §4, `p3-tiktok-business.md`, `p3-tiktok-business-amendments.md`, `tiktok-business-gateway` (`4637011`).

- **Crate layout & compile-time isolation**:
  - `noko-plugin-tiktok-core`: typed errors/exit codes (exit 2 `invalidArgument`/`invalidConfiguration`/`unauthorizedOperation`, exit 3 `missingCredential`, exit 4 `transportFailure`/`responseTooLarge`/`invalidResponse`/`providerFailure`), redactor (scrubbing both raw and URL-escaped credential sentinels), strict duplicate-key JSON scanner (`verify_no_duplicate_keys`, `require_object_keys`), reader catalog, schema v1 profile loader (`--config` > `TIKTOK_BUSINESS_GATEWAY_CONFIG` > `$HOME/.config/tiktok-business-gateway/profiles.json`), `noko-fsafe` secure file read (`O_NOFOLLOW`, owner == euid, `mode & 0o022 == 0`, 65,536-byte report request cap, before/after `fstat` TOCTOU check), hardened HTTP transport (origin pinned to `https://business-api.tiktok.com/open_api/v1.3/`, no env proxies, no cookies, `RefuseRedirects`, 8 MiB streaming cap, 30s per-request / 45s total deadlines; loopback HTTP test-only), and API executor returning `(data, request_id)` directly.
  - `noko-plugin-tiktok-read` + `cli-reader` -> `bins/noko-tiktok-business-reader` (forbids `tiktok-write`, `tiktok-cli-writer`): 6 GET operations (`advertisers.list`, `advertisers.get`, `campaigns.list`, `adgroups.list`, `ads.list`, `reports.integrated`), pagination bounds, report date-range validator (end date <= today via injected `Clock`, inclusive range <= 31 days).
  - `noko-plugin-tiktok-write` + `cli-writer` -> `bins/noko-tiktok-business-writer` (forbids `tiktok-read`, `tiktok-cli-reader`): 3 POST operations (`campaigns.status.update`, `adgroups.status.update`, `ads.status.update`), check order `capability -> operation allowlist -> advertiser allowlist -> resource family (MANUAL only) -> credential resolution -> transport`, single resource per call, `--confirm-status == --status`, `allow_partial_success = false` for ad groups.
- **Deterministic 7-priority retry classification** (`MaxAttempts = 3`, backoff `200ms * 2^(attempt-1)`):
  1. Bad/unsupported URL (`StageNone`) -> PreDispatch Permanent (no read/write retry).
  2. **`CauseTimeout` at ANY stage (including `StageDNS`, `StageConnect`)** -> Unknown Transient (**NO write retry**, read retry OK).
  3. `Offline()` -> PreDispatch Transient (read + write retry).
  4. `StageDNS` (excluding `CauseTimeout`) -> PreDispatch Transient (read + write retry).
  5. `StageConnect + ConnectionRefused` -> PreDispatch Transient (read + write retry).
  6. `CauseReset` at `RequestWriting+` -> Unknown Transient (**NO write retry**, read retry OK).
  7. All other failures (`StageTLS` included) -> Unknown Permanent (no read/write retry).
  HTTP 408/429/5xx retry ONLY in `SafeRead` mode; `Write` mode never retries after any HTTP response or any `Unknown`-phase failure; provider throttle codes never retry.
- **D21 Remediations**:
  1. **Native redacted `request_id` propagation**: Core executor returns redacted `request_id` directly on both success and error envelopes (eliminating the `vemna` RUN-13 transport-adapter workaround).
  2. **Strict timeout precedence**: Guarantees `(StageDNS, CauseTimeout)` and `(StageConnect, CauseTimeout)` execute strictly 1 attempt in `Write` mode.
  3. **URL-escaped secret scrubbing**: Redacts both verbatim and percent-encoded invocation credentials across all reader and writer error envelopes.

---

## 3. Messaging Official Plugins

### 3.1 Resend (`crates/plugins/resend`, `bins/noko-resend-{reader,writer}`)

**Upstream baseline**: `vemna/design-docs/specs/notes.md` RUN-12 §3, `p3-resend-{core,models,cli,amendments}.md`, `resend-gateway` (`8caf414`).

- **Crate layout & compile-time isolation**:
  - `noko-plugin-resend-core`: typed errors/exit codes, dual-sentinel secret scrubber (`re_*` tokens + active key), operation descriptors, HTTP transport (split normal vs protected-write HTTP/1.1-only transport), retry policy, request executor, credential resolver (`explicit` > `RESEND_API_KEY` / `--api-key-env` > `noko-kinko` unless `--no-kinko`), `RESEND_BASE_URL`, and Svix/Resend webhook signature verifier (`hmac` + `sha2` constant-time, `svix-*` and `webhook-*` headers, 300s timestamp tolerance, multi-signature `v1,<b64>` matching).
  - `noko-plugin-resend-model`: strongly-typed `serde` request/response structs with explicit `#[serde(rename_all = "snake_case")]` preserving user-supplied map keys (`headers`, `variables`, `properties`, automation config) verbatim; verbatim `serde_json::RawValue` CLI stdout passthrough.
  - `noko-plugin-resend-read`: 43 read commands (`domains`, `emails`, `audiences`, `contacts`, `broadcasts`, `api-keys`, `webhooks`, `templates`, `segments`, `topics`, etc.).
  - `noko-plugin-resend-write`: 55 write commands (sending, batch sending, multipart CSV contact import, local email/batch validation, `--idempotency-key`, CRUD mutations).
  - `noko-plugin-resend-cli`, `-cli-reader`, `-cli-writer`: shared argv parser, command registry (longest word prefix match + up to 8 suggestions), `doctor` (zero HTTP calls, never prints keys), `commands`, `--version`/`version`, `--help`/`help [group]`.
  - `bins/noko-resend-reader` (43 read commands) forbids `resend-write` and `resend-cli-writer`. `bins/noko-resend-writer` (98 commands = 43 read + 55 write) forbids `resend-cli-reader`.
- **Single-dispatch write safety & redirect policy**:
  - `allows_retry(method, has_idempotency_key)` is `true` ONLY for `GET` or `(POST | PATCH | PUT)` carrying a caller-supplied `Idempotency-Key` (retrying strictly against the original operation URL, `MaxAttempts = 3`). Keyless `POST`/`PATCH`/`PUT` and ALL `DELETE` requests NEVER retry.
  - **Mutation redirect refusal**: ALL automatic redirects are refused (`RefuseRedirects`) for every mutating method (`DELETE`, `POST`, `PATCH`, `PUT` — keyed or keyless, bodyless or body-bearing). Protected non-retryable writes (`DELETE` and keyless `POST`/`PATCH`/`PUT`) execute over an **HTTP/1.1-only transport with keep-alive pooling disabled and non-replayable bodies** so neither HTTP/1 pooled retry nor HTTP/2 `REFUSED_STREAM` replay can duplicate a write.
  - **Authenticated `GET` redirect policy**: Max 10 hops, reject URL userinfo, refuse ALL HTTPS->HTTP downgrades (even same-host), and enforce full-origin comparison `(scheme, lowercase_host, effective_port)` stripping `Authorization`, `Proxy-Authorization`, `Cookie`, and `Referer` on any cross-origin hop.
- **D21 Remediations**:
  1. **Eliminate blind `DELETE` replay**: Fixes upstream `ResendRetryPolicy.swift` defect that retried `DELETE` after dispatched transport failures.
  2. **Prevent HTTP/1 keep-alive & HTTP/2 `REFUSED_STREAM` mutation replay** and **HTTPS->HTTP downgrade credential disclosure**.
  3. **Fix user map key corruption**: Standard `serde` structs replace Swift `convertToSnakeCase` so user-supplied email headers/template variables are never mangled.
  4. **Dual-sentinel credential policy (inline disposition for `OQ-RUN12-3`)**: Input auth keys (`RESEND_API_KEY`/kinko) NEVER appear in stdout, stderr, error envelopes, `details`, or `doctor`. Newly issued `token` (`api-keys create`) and `signing_secret` (`webhooks create`) are redacted in `Debug`/`Display`/stderr/errors and emitted ONLY on successful verbatim JSON stdout (because Resend returns them once at creation), with an opt-in `--redact-issued` flag for log-sensitive callers and independent dual-sentinel tests.

### 3.2 Thread (`crates/plugins/thread`, `bins/noko-thread-{reader,writer}`)

**Upstream baseline**: `vemna/design-docs/specs/notes.md` RUN-12 §4, `p3-thread.md`, `p3-thread-amendments.md`, `thread-gateway` (`3cacc5f`).

- **Crate layout & compile-time isolation**:
  - `noko-plugin-thread-core`: Meta Threads API `v1.0` (`https://graph.threads.com`) request/transport/client, errors, `PageQuery` (rejects `before` + `after`, limit `0..=100`), `ParseFields` (subset of allowed field enums in input order), scopes, lenient response models (`biography`/`threads_biography`, `profile_picture_url`/`threads_profile_picture_url`, `Location.id` string/int, `MediaReference` string/object), `CreatePostRequest` form encoder, spoiler/text-styling range parsers (`offset:length[:style+style]`), webhook challenge/parser, web intent URL builders.
  - `noko-plugin-thread-read` + `cli-reader` -> `bins/noko-thread-reader` (forbids `thread-write`, `thread-cli-writer`): all 19 reader GET endpoints, `token-debug`, and local commands (`scopes`, `auth-url`, `intent-post`, `intent-follow`, `webhook-verify`, `webhook-parse`).
  - `noko-plugin-thread-write` + `cli-writer` -> `bins/noko-thread-writer` (forbids `thread-read`, `thread-cli-reader`): `create`, `publish`, `repost`, `delete`, `hide-reply`, `unhide-reply`, `approve-reply`, `ignore-reply`, `oauth-exchange`, `token-long-lived`, `token-refresh`, `app-token`, and shared `scopes`.
  - Retained env bindings (`env.rs` only): `THREADS_ACCESS_TOKEN`, `THREADS_APP_ACCESS_TOKEN`, `THREADS_APP_ID`, `THREADS_APP_SECRET`, `THREADS_REDIRECT_URI`, `THREADS_AUTH_CODE`, `THREADS_INPUT_TOKEN`, `THREADS_WEBHOOK_VERIFY_TOKEN`.
- **D21 Remediations**:
  1. **Compile-time tier isolation**: Upgraded from upstream single-library runtime catalog to disjoint reader/writer crates verified by `noko-archtest` (sharing only `scopes` in `thread-cli`).
  2. **Refuse redirects on authenticated Threads calls**: Fixes upstream `URLSession.shared` vulnerability where `access_token` query parameters leaked across followed cross-host redirects.
  3. **Scrub error bodies & drop Swift enum dumps**: Clean idiomatic Rust error messages on stderr (exit 1) that scrub `access_token`, `client_secret`, `input_token`, and active credentials before formatting. Empty retry-safe set (max 1 attempt for all calls). Explicit stdout token emission restricted strictly to the 4 token-exchange commands.

---

## 4. Web and Event Relay Official Plugins

### 4.1 Web (`crates/plugins/web`, `bins/noko-web`) and Shared Public-Web SSRF Guard

**Upstream baseline**: `command.md` §5.1, `vemna/design-docs/specs/notes.md` RUN-12 §2, `p3-web.md`, `p3-web-amendments.md`, `p6-sandbox-publicweb.md`, `p7-cli4-web-collect.md`, `riela/Sources/RielaCLI/{PublicWebHTTP,PublicWebReader,ProductionNodeAdapter+WebCollect}.swift`, `web-gateway` (`ead787c`).

- **Crate layout**:
  - `noko-plugin-web-core`: errors/exit codes (0..6; `ExitInvalidInput = 2`), `FetchOutput`, `NormalizeSourceURL` (idempotent), `serde_json::Number`-preserving dynamic values, JSON Schema subset validator, config loader (`--config` > `WEB_GATEWAY_CONFIG` > `~/.config/web-gateway/config.json`, `config init` writes `0600` in `0700` dir via `noko-fsafe`, refusing overwrite without `--force`), and **SSRF Public-IP Guard + Guarded Egress Proxy** (aligned with `noko-httpx` connect-time IP validator and `WebPublicIpGuard.lean`).
  - `noko-plugin-web-scrape`: 6 scraping backends (`http`, `firecrawl`, `zenrows`, `kitesurf`, `playwright`, `agent-browser`) behind `ScrapeBackend` + `noko-procrun`, subject to the connector-level SSRF egress policy below.
  - `noko-plugin-web-strategy`: strategy model, 4 extractors (`rss` via `quick-xml`/`feed-rs` rejecting XML DTDs/entities, `css` via `scraper`, `json` via dotted/indexed JSONPath, `llm`), item normalizer (HTML text strip, multi-format date -> RFC 3339, relative URL resolution, deduplication, deterministic newest-first sort), and bounded `Executor`.
  - `noko-plugin-web-store`: persistent SQLite strategy & revision store over `noko-sqlitex` (WAL, `foreign_keys = ON`, `WEB_GATEWAY_DB` / `~/.local/share/web-gateway/web-gateway.sqlite3`, versioned rules and success/failure counters).
  - `noko-plugin-web-rest`: `rest` passthrough client (`none|bearer|basic|api-key` auth, arbitrary HTTP method token, repeatable query/header params, literal/file body, 16 MiB body cap).
  - `noko-plugin-web-llm`: 3 LLM client modes — `acp` (communicating with `noko-ai-agents` as a subprocess over `noko-procrun` + `noko-acp` stdio transport, preserving **D20 loose coupling** with zero compile-time dependency on `noko-ai-agents`), `command` (argv subprocess via `noko-procrun`, default `["noko-ai-agents"]`), and `http` — plus total `ExtractJSONPayload`.
  - `noko-plugin-web-learn`: multi-round strategy learner with `<link rel="alternate">` RSS/Atom autodiscovery.
  - `noko-plugin-web-collect`: dedicated public-Web collector adapter implementing `noko/web-collect` / legacy `riela/web-collect` (`ProductionNodeAdapter+WebCollect.swift`, `WebCollector`, feeds, index pages, HackerNews, and `compact-state`).
  - `noko-plugin-web-cli` + `bins/noko-web`: standalone commands `config init|show`, `fetch <url>` (`--count`, `--learn-if-missing`, `--relearn-on-failure`, `--max-attempts`, `--pretty`), `rest`, `strategy list|show|learn|update|delete`, plus dedicated workflow collector subcommand `collect`.
- **Dedicated Workflow Collector Contract (`noko/web-collect`, legacy `riela/web-collect` -> `noko-web collect`)**:
  - **Input validation**: Accepts `version: "1"` (or omitted); config keys strictly subset of `["options", "context", "action"]`; `options` must be a JSON object; encoded config `<= 8_000_000` bytes; `action` defaults to `"collect"` and accepts only `"collect" | "compact-state"` (any other value fails with `invalidInput`).
  - **`action = "compact-state"`**: Requires `options.kind == "index"` (rejects non-index kinds such as feed or HackerNews with `invalidInput`); makes zero network requests; returns `{ "kind": "web-collection-state", "state": collector.initial_state(), "context": config.context ?? null }` (encoded `<= 8_000_000` bytes) and `when: { "always": true }`.
  - **`action = "collect"`**: Validates `encoded(initial_state) + metadata_reserve + minimum_record_budget <= output_byte_budget` (`8_000_000 - context_bytes - 64`), enforces deadline `min(step_deadline - 2s, now + 120s)`, routes EVERY network request (direct HTTP and guarded browser fallback) strictly through the **Public-Web SSRF Guard** below (HTTPS-only, `blocked_hosts <= 20`, max 3 redirects, 2 MiB default / 8 MiB max response bytes), and returns `{ "kind": "web-collection", "records": ..., "state": ..., "scan": ..., "acquisition_complete": ..., "has_progress": ..., "status": "completed" | "partial_failed", "context": config.context ?? null }` (encoded `<= 8_000_000` bytes, oversized rejected) and `when: { "always": true }`.
- **Public-Web SSRF IP Guard Contract (Enforced at Every Actual Connector)**:
  - **Blocked IPv4 ranges**: `0.0.0.0/8`, `10.0.0.0/8`, `100.64.0.0/10` (CGNAT), `127.0.0.0/8` (loopback), `169.254.0.0/16` (link-local / cloud metadata), `172.16.0.0/12`, `192.0.0.0/24` (except `192.0.0.9` and `192.0.0.10`), `192.0.2.0/24`, `192.88.99.0/24`, `192.168.0.0/16`, `198.18.0.0/15`, `198.51.100.0/24`, `203.0.113.0/24`, `224.0.0.0/4`, `240.0.0.0/4`.
  - **Blocked IPv6 ranges**: everything outside `2000::/3`, PLUS `2001::/23`, `2001:db8::/32`, `2002::/16`, `3fff::/20`. **IPv4-mapped IPv6 (`::ffff:0:0/96`)** MUST be unwrapped to IPv4 and checked against the IPv4 blocklist.
  - **Direct Rust HTTP connectors (`http` backend, `rest`, `collect` HTTP)**: Resolve host with bounded wait; require `1 <= addrs.len() <= 128` and EVERY returned IP public; pin the first validated IP at dial time while retaining the hostname for TLS SNI and certificate verification; re-verify connected peer IP after connect to eliminate DNS-rebinding TOCTOU; re-run scheme, no-userinfo, blocked-host, and all-addresses-public DNS + pinning checks on EVERY redirect hop (max 3 hops in strict `collect`/`noko-publicweb` mode, max 10 hops in `noko-web fetch` mode).
  - **Delegated local browser backends (`playwright`, `agent-browser`)**: In **workflow plugin mode** (`NOKO_PLUGIN_ID` present, including `noko/web-collect` browser fallback and `noko/web-fetch`), local browser children MUST NOT resolve or dial workflow URLs directly. `noko-web` MUST either route ALL browser traffic (initial navigation, every redirect hop, AND every subresource request such as XHR/fetch/images/scripts/iframes) through an ephemeral **SSRF-guarded local proxy owned by `noko-web`** whose upstream dialer runs the exact same public-IP + IP-pinning guard (with browser direct/fallback egress disabled and sandboxed from direct non-proxy connections), OR **fail closed before launching the browser child** (`SsrfPolicyError::UnguardableBackend`) whenever guarded proxy enforcement is unavailable.
  - **Delegated hosted third-party scraper backends (`firecrawl`, `zenrows`, `kitesurf`)**: Because remote third-party scraper APIs resolve destinations and follow redirects/subresources on remote infrastructure where `noko` cannot enforce its public-IP destination guard, **workflow plugin mode unconditionally rejects hosted scraper backends fail-closed before dispatch (`SsrfPolicyError::UnguardableDelegatedBackend`)** — no flag or operator attestation can admit an unguarded hosted scraper in workflow mode.
  - **Workflow vs. Standalone boundary**: The SSRF public-IP guard is enabled by default for all `noko-web` commands. **Workflow plugin invocations (`NOKO_PLUGIN_ID` present)** admit ONLY backends that enforce the public-IP guard at every actual destination (`directHttp` and `localBrowser` with guarded proxy) and unconditionally reject `--allow-private-network` and hosted scrapers before dialing or launching any backend. **Standalone interactive CLI invocations (`NOKO_PLUGIN_ID` absent)** retain full hosted scraper support (`firecrawl`, `zenrows`, `kitesurf`, where `noko-web` enforces `http`/`https` scheme, no userinfo, API-endpoint redirect refusal, and credential scrubbing, while remote provider-side egress is user-accepted outside workflow mode) and allow explicit `--allow-private-network` opt-in for direct local targets.
- **Distinct `rest` vs `fetch` Transport Security**:
  - `rest`: strictly single wire dispatch — zero retries, `RefuseRedirects`, HTTP/1.1-only with keep-alive disabled and non-replayable request bodies, 16 MiB response cap, auth headers never overwrite case-insensitively matching user headers, auth secrets scrubbed from errors.
  - `fetch`: read-only scrape retries bounded by `max_attempts` + at most one re-learn; strips `Referer`, `Authorization`, `Proxy-Authorization`, `X-API-Key`, custom auth headers, and `Cookie` on cross-origin redirects (and strips `Referer` whenever the prior URL had query params or credentials); API-keyed backends (`zenrows`, `firecrawl`, `kitesurf`, standalone CLI only) **refuse ALL cross-origin redirects** and reject any `Location` echoing the credential sentinel.
- **D21 Remediations**:
  1. **Connector-level default-ON SSRF IP guard**: Fixes upstream `web-gateway` unrestricted loopback/link-local fetching across direct HTTP, guarded browser proxy (initial + redirects + subresources), and fail-closed rejection of unguardable delegated backends in workflow mode, while preserving standalone-only `--allow-private-network`.
  2. **Dedicated `noko/web-collect` (`riela/web-collect`) binding**: Preserves `collect` and index-only `compact-state` (`web-collection-state`) contracts cleanly separated from standalone `fetch`/`rest`/`strategy`.
  3. **No HTTP/1 or HTTP/2 replay on `rest`**, **Referer/API-key redirect isolation on `fetch`**, and **XML DTD/entity rejection on RSS/Atom parsing**.
  4. **D20 loose coupling for `acp` LLM mode**: Uses `noko-acp` over `noko-procrun` to `noko-ai-agents` instead of linking `noko-ai-agents` in-process.
  5. **Deterministic `rest` HTTP error status contract**: Resolves the `p3-web-amendments.md` 401 vs 422 parity ambiguity — `noko-web rest` outputs the structured response (status + headers + body) with exit 0 by default for any received HTTP status, and exits non-zero (`ExitHttpStatus = 5`) ONLY when `--fail-on-http-error` is passed (and always exits non-zero on transport/validation/redirect-refusal failures).
  6. **Exit code 2 for CLI usage errors** (dropping Swift `ArgumentParser` exit 64) and **`serde_json::Number` integer precision** (dropping float64 narrowing).

### 4.2 Webhooky (`crates/plugins/webhooky`, `bins/noko-webhooky`)

**Upstream baseline**: `architecture.md` §3.4 & §3.6, `command.md` §4.10 & §5, `vemna/impl-plans/active/p3-webhooky.md`, `run12-webhooky-blocked.md`, `riela/Sources/RielaCLI/EventLiveServe+Webhooky.swift`.

- **Native Rust Official Plugin (`D19`, `D20`, `D21`)**:
  - Eliminates the `vemna` `OQ-RUN12-1` Go module pin blocker completely by implementing the `web-hooky` WebSocket fetch client directly in Rust using `tokio-tungstenite` + `rustls` (zero Go/Swift client dependencies, zero C shims).
- **Crate layout**:
  - `noko-plugin-webhooky-core`: `Config` (`base_url`, `api_key`, `api_secret` in `SecretString`, `timeout` default 30s, extra headers, `user_agent = "noko-webhooky/<version>"`), `StreamOptions` (`reconnect`, `initial_backoff` 500ms, `max_backoff` 30s, `query_credentials`, `max_records`), `Record { t: i64, fetched: bool, payload: serde_json::RawValue }`, `WebhookyError` + `is_terminal`, bounded `backoff(attempt, initial, max) = min(initial * 2^min(attempt - 1, 20), max)`.
  - `noko-plugin-webhooky-stream`: WebSocket `/_ws/{fetchUuid}` client with 8 MiB frame read cap, `Authorization: Bearer <key>:<secret>` header default (caller headers never override `authorization`) or optional query credentials, `ready` frame callback, unknown frame ignoring, close code `1008` -> `ErrStreamClosedByServer` (terminal even with `reconnect = true`), normal close `1000`/`1001` -> `Ok(())` when `reconnect = false` or backoff reconnect when `reconnect = true`, `CancellationToken` clean shutdown.
  - `noko-plugin-webhooky-verify`: inbound webhook HMAC + replay security engine (modeled in `WebhookySecurity.lean`, kept explicitly distinct from `noko-events` relay-stream deduplication):
    - **Fixed Per-Source Signature Profile & Unambiguous Signed Message Framing**: Every configured Webhooky verification source pins **exactly one trusted `SignatureProfile`** in host/source config (a single source never accepts both ID-present and ID-absent formats, preventing cross-format byte overlap):
      1. `SignatureProfile::SvixV1` (ID-present profile): `delivery_id` is REQUIRED, non-empty, ASCII `[A-Za-z0-9_-]+` (forbidding `.` and whitespace); `timestamp` is rendered as canonical ASCII digits `[0-9]+` (forbidding `.`); signing bytes are `"{delivery_id}.{timestamp}.{raw_body}"` (injective over `(delivery_id, timestamp, raw_body)` because neither prefix field can contain `.`).
      2. `SignatureProfile::TimestampBodyV1` (ID-absent profile): `delivery_id` MUST be absent (`None`); `timestamp` is canonical ASCII digits `[0-9]+`; signing bytes are `"{timestamp}.{raw_body}"` (injective over `(timestamp, raw_body)` because `timestamp` contains no `.`).
      `expected_mac = HMAC-SHA256(secret, encode_signed_message(profile, msg))`; candidate `"v1"` signatures are compared in constant time (`subtle::ConstantTimeEq`). Because `encode_signed_message(profile, msg)` is injective per pinned `SignatureProfile`, mutating `raw_body`, `timestamp`, or `delivery_id` changes the canonical signing bytes over which HMAC-SHA256 is recomputed: verification rejects the request unless a candidate `"v1"` tag matches the recomputed HMAC-SHA256 (or fails an earlier framing/skew check), and any verification failure leaves the replay store unchanged.
    - **Verification Check Order & Timestamp Skew Check**: (1) Validate message fields against the source's pinned `SignatureProfile` (`.invalidMessageFraming`); (2) enforce `|now - msg.timestamp| <= max_skew_secs` (default `300s`, rejecting stale past and far-future timestamps with `.timestampOutOfSkew`); (3) verify constant-time `"v1"` HMAC match against `encode_signed_message(profile, msg)` (`.invalidSignature`).
    - **Verifier-Derived Replay Identity**: The verifier NEVER trusts a caller-supplied replay key; after authentication succeeds, it deterministically derives `replay_key(source_id, profile, msg)` from the trusted `source_id` and authenticated message: `(source_id, "id:" ++ msg.delivery_id)` under `SvixV1`, or `(source_id, "hash:" ++ sha256(encode_signed_message(profile, msg)))` under `TimestampBodyV1`. Because each source pins one injective profile, repeating the same authenticated delivery always produces the exact same replay identity.
    - **Mandatory Cross-Invocation Shared Replay Store (Workflow `verify`)**: For every workflow action invocation (`noko/webhooky-verify`, `NOKO_PLUGIN_ID` present), `verify` MUST atomically check and durably insert `(source_id, replay_id, expires_at)` into a shared persistent replay store under `NOKO_PLUGIN_STATE_DIR/replay.sqlite3` (via `noko-sqlitex` WAL + `BEGIN IMMEDIATE` transaction, or `noko-flock` exclusive lock + atomic state) BEFORE returning success.
    - **Retention & Fail-Closed Saturation**: Every accepted entry is retained for `retention_secs >= 2 * max_skew_secs` (default `600s` for `300s` skew) so NO live accepted entry can be evicted while its signature remains within the valid timestamp acceptance window. Only expired entries (`expires_at < now`) may be pruned. If the replay store is unavailable/corrupt OR live unexpired entries reach capacity (`live_count >= max_entries` after pruning expired entries), `verify` **fails closed** (`ReplayStoreUnavailable` / `ReplayCacheSaturated`, exit 5) without evicting live entries and without accepting the delivery.
    - **Standalone Signature-Only Mode**: Standalone CLI callers (`NOKO_PLUGIN_ID` absent) use the persistent replay store by default (`--replay-store <path>`), and may opt into signature-only dry-run verification ONLY by passing `--no-replay-check`; **`--no-replay-check` is unconditionally rejected fail-closed when `NOKO_PLUGIN_ID` is present**.
  - `noko-plugin-webhooky-cli` + `bins/noko-webhooky`: subcommands `stream` (reads config/env via `EnvMap`, streams JSONL `{ "t", "fetched", "payload" }` on stdout to `noko-events` or standalone callers; exit 0 clean finish/cancel, exit 2 usage/config error, exit 4 auth/1008 terminal revocation, exit 5 transport error), `verify` (verifies authenticated HMAC + timestamp skew + mandatory shared atomic replay store in workflow mode), `dedupe-key` (computes canonical `<source_id>:<sha256>` key), `--version`, `--help`.
- **`noko-events` Supervision Boundary (`D20`, Distinct from Inbound `verify`)**:
  - `noko-events` (`noko events serve`) supervises `noko-webhooky stream` via `noko-plugin`'s `noko-procrun` runner (zero Layer 5 compile-time dependency on `crates/plugins/webhooky`), restarts cleanly on runtime-environment generation changes, stops retrying when `noko-webhooky` exits with terminal code `4` (1008 revoked), applies host-owned fetched-record filtering (`record.fetched && !source.include_fetched` dropped), host-owned relay-stream deduplication (`<source_id>:<sha256(canonical_payload, t)>`), `--read-only` dry-run receipts, and workflow dispatch.
- **D21 Remediations**:
  1. **Unblocks `OQ-RUN12-1`** via pure-Rust WebSocket implementation.
  2. **Eliminates float64 integer narrowing** in `riela`'s `webhookyJSONValue` (`EventLiveServe+Webhooky.swift:326`) by keeping `payload` as verbatim `serde_json::RawValue` / arbitrary-precision JSON numbers.
  3. **Fixes terminal 1008 infinite retry loop**: `noko-webhooky` exits with dedicated terminal status `4` on close code `1008` so `noko-events` halts reconnecting revoked credentials instead of retrying every 5 seconds indefinitely.
  4. **Adds formally proved authenticated HMAC + timestamp skew + mandatory cross-invocation atomic replay verification** (`WebhookySecurity.lean`) with fail-closed saturation and live-entry retention across the full acceptance window.

---

## 5. Storage and Document Official Plugins

### 5.1 S3 (`crates/plugins/s3`, `bins/noko-s3`)

**Upstream baseline**: `vemna/impl-plans/completed/p3-s3-core.md`, `active/p3-s3-{backends,server}.md`, `active/w0-s3-closure.md`, `s3-gateway` (42 source files).

- **Crate layout**:
  - `noko-plugin-s3-core`: domain enums (`BackendKind`: `posix|s3|samba`, `AddressingStyle`: `path|virtualHost`, `Operation`, `Capability`, `ChecksumAlgorithm`: `sha256|crc32c`, `LayoutPolicy`: `managedPrivateLayout|sharedLocalDirectory`, `DurabilityMode`: `relaxed|data|strict`), validated newtypes (`BucketName`, `ObjectKey`, `PrincipalId`, `VersionToken`, `EntityTag`), `ObjectMetadata`, `ByteRange`, `ReadConditions`, `WriteConditions`, `ChunkReader`, `crc32c`, `Backend` async trait, and 14-variant `BackendError`.
  - `noko-plugin-s3-config`: JSON config model & validation (`listener`, `limits`, `addressingStyles`, `virtualHostSuffixes`, `acceptedSigV4Regions` default `["us-east-1"]`, `health`, `telemetry`, `credentials`, `authorization`, `backend`), `FsInspector` over `noko-fsafe` (`O_NOFOLLOW`, owner/mode/same-fs checks).
  - `noko-plugin-s3-credfile`: 0600 owner-only file providers (`version: 1`; inbound `records[]` secret >= 16 bytes, upstream `active`, pagination `activeKeyID` + 32-byte AES-256-GCM keys; zero credential env vars; redacted `Debug`/`Display`).
  - `noko-plugin-s3-sigv4`: single shared S3 canonicalizer + inbound verifier (header & presigned) + upstream signer. Operates directly on raw `RawPath`/`RawQuery` (single S3 URI encoding, never re-normalized), enforces `UNSIGNED-PAYLOAD` or 64-lowercase-hex (`STREAMING-*` -> `InvalidPayloadPolicy`), `MaximumClockSkew = 900s`, `MaximumPresignedLifetime = 604_800s`, constant-time signature verify.
  - `noko-plugin-s3-authz`: default-deny `AuthorizationPolicy` (caps: 10,000 principals, 100,000 grants; operation + bucket + optional key prefix; LIST prefix containment).
  - `noko-plugin-s3-pagetoken`: AES-256-GCM pagination tokens (`base64url(keyID).base64url(nonce(12) || ct || tag(16))`, canonical unpadded base64url, 16 KiB max length, 900s lifetime, bound to `(backend, principal, operation, bucket, grantPrefix, requestedPrefix, delimiter)`).
  - `noko-plugin-s3-protocol`: path/virtual-host addressing resolver, operation router, S3 XML response/error encoder (`quick-xml`).
  - `noko-plugin-s3-backend-posix`: fd-pinned `noko-fsafe` `Mapper` (`sharedLocalDirectory` and `managedPrivateLayout`; reserved compatibility dirs `.s3-gateway-objects`, `.s3-gateway-staging`, `.s3-gateway-commits`, `.s3-gateway-<uuid>.tmp`; modes `0750`/`0700`/`0600`), `FileIdentity` (`dev:ino:size:sec:nsec`), sidecar metadata & commit records, `RecoverPendingCommits` (default cap 10,000), `FaultInjector` (3 crash points), `strict`/`data`/`relaxed` fsync durability ordering with observable sync trace hooks, per-key write serialization.
  - `noko-plugin-s3-backend-upstream`: pinned TLS 1.2+ HTTP client (`rustls`, optional custom CA, `RefuseRedirects`, bounded headers, streaming body), `0600` staging file in `0700` dir for SHA-256/length computation (always removed on exit), bounded ListObjectsV2 `quick-xml` parser rejecting DTD/entity declarations under `MaximumXMLBytes`.
  - `noko-plugin-s3-backend-smb`: cross-platform Rust SMB2/3 client behind a testable `Share` trait (macOS + Linux).
  - `noko-plugin-s3-app`, `-server`, `-cli` + `bins/noko-s3`: transport-neutral `Application::handle` pipeline (`health -> route -> sigv4 -> authorize -> headers -> service -> encode`), single in-flight readiness probe gate, serialized JSONL telemetry (never logging bucket/key/principal/headers), bounded HTTP/1.1 `hyper`/`axum` server (TLS 1.2+ or loopback-only `DevelopmentPlaintext`, `MaximumHeaderBytes`, header count cap `max(1, min(1024, max_header/2))`, `MaximumObjectBytes` pre-check & streaming cap, `MaximumChunkBytes`, `MaximumInFlightBytes`, `MaximumConcurrentRequests`, `CancellationToken` + `JoinSet` graceful drain), CLI `noko-s3 --help | --version | serve --config <path> | check --config <path>`.
- **D21 Remediations**:
  1. **Observable fsync durability trace hooks**: Closes `w0-s3-closure.md`'s instrumentation blocker by exposing explicit file-sync and directory-sync trace callbacks on the `noko-fsafe` / POSIX seam so `strict`, `data`, and `relaxed` sync order is unit-tested deterministically.
  2. **Structured shutdown & backend close ordering**: Fixes `server.TestStopClosesTheBackend` listener-close race via `CancellationToken` -> stop accept -> drain in-flight `JoinSet` -> close backend handles.
  3. **D12 user-facing prose**: Retains on-disk `.s3-gateway-*` compatibility names and `/.well-known/s3-gateway/` health paths as internal constants while all CLI help, usage, errors, and Homebrew metadata say `noko-s3` without `"gateway"`.

### 5.2 Anydoc (`crates/plugins/anydoc`, `bins/noko-anydoc`)

**Upstream baseline**: `vemna/design-docs/specs/design-run13.md` §5, `p3-anydoc.md`, `riela/Sources/RielaCLI/ProductionNodeAdapter+FileMarkdownAddon.swift`, `anydoc-swift` (`44b13d2`, Rust crate `anydoc = 0.1.6`).

- **Native Rust Architecture & Operator-Controlled Converter Authority (`D19`, `D20`, `D21`)**:
  - Because the upstream converter engine (`firecrawl/anydoc`) IS a pure-Rust crate, `noko` links it directly in `crates/plugins/anydoc` on **both macOS and Linux** — eliminating Swift `AnydocKit`, C FFI, `wazero`, `.wasm` blobs, and the macOS-only restriction!
  - **Converter selection authority**:
    - **Workflow plugin mode (`noko/file-markdown-convert`, legacy `riela/file-markdown-convert`, `NOKO_PLUGIN_ID` present)**: Pinned strictly to the in-process native Rust `anydoc` backend by default. An external helper is selectable ONLY via trusted operator host configuration (`NOKO_ANYDOC_BIN` in the host's trusted environment, never `PATH`). Rendered `addon.inputs.path` and `addon.inputs.paths` are accepted strictly as **document path data** (never interpreted as CLI flags or executable paths). At the converter-selection boundary, non-empty `addon.env`, `config.binaryPath`, and any workflow-supplied converter executable override (`--anydoc-bin` passthrough or workflow-variable/input converter override keys) are **rejected fail-closed before opening any file or spawning any process** so workflow inputs can never select a subprocess that receives document bytes.
    - **Standalone CLI mode (`NOKO_PLUGIN_ID` absent)**: Defaults to the native Rust `anydoc` backend; explicit `--anydoc-bin` or `NOKO_ANYDOC_BIN` (never searching `PATH`) selects the optional `external` exec backend, which verifies `--version` matches `<v> (anydoc <v>)` before first use, writes ONLY the pre-validated bounded input bytes into a private `0600` temp file inside a `0700` `noko-fsafe` container, invokes `<bin> convert <tempfile> --json [--format <format>]` via `noko-procrun` with process-group kill on cancellation, and removes the temp file on every exit path.
- **Crate layout**:
  - `noko-plugin-anydoc-core`: exact 12 `Format` variants (`doc`, `docx`, `odt`, `pdf`, `ppt`, `pptx`, `rtf`, `epub`, `excel`, `ods`, `odp`, `csv`), case-insensitive `format_from_extension` alias table (`docm -> docx`, `pptm/ppsx/ppsm -> pptx`, `pps/pot -> ppt`, `xlsx/xlsm/xlsb/xls/excel -> excel`), resolution order (`explicit > detect_format > extension`), exact `ErrorKind` variants (`unsupported`, `malformed`, `encrypted`, `resourceLimit`, `missingPart`, `io`, `invalidArgument`, `panic`, `internal`, `unknown`, plus `policyBlocked` for path/root rejections), `Engine` trait (operating on `&[u8]` validated bytes only, never raw paths), `Converter`, UTF-8 scalar-boundary safe `truncate_markdown(text, max_bytes)`, root-bound fd reader over `noko-fsafe`, and `FileMarkdownRequest` workflow adapter.
  - `noko-plugin-anydoc-native`: in-process `anydoc` crate wrapper running conversion on validated `&[u8]` inside a panic-catching worker (`catch_unwind` + bounded execution) mapping panics/abuse traps to `ErrorKind::Panic` / `ErrorKind::ResourceLimit`.
  - `noko-plugin-anydoc-external`: optional operator-configured `NOKO_ANYDOC_BIN` exec backend over `noko-procrun` + `noko-fsafe` staging ONLY the pre-validated `&[u8]` bytes.
  - `noko-plugin-anydoc-cli` + `bins/noko-anydoc`:
    - **Standalone CLI subcommands** (standalone JSON stdout): `convert <path...> [--format <fmt>] [--json] [--max-input-bytes N] [--max-markdown-bytes N] [--max-documents N] [--allowed-root <dir>...] [--continue-on-error] [--anydoc-bin <path>]`, `detect <path>`, `formats`, `--version`, `--help`.
    - **Dedicated Workflow Action (`workflow-convert`, pinned for `noko/file-markdown-convert` and legacy `riela/file-markdown-convert`)**: Preserves the exact `ProductionNodeAdapter+FileMarkdownAddon.swift` request, nested payload, and routing contract:
      - Accepts `version == None` (omitted) OR `version == Some("1")` (any other version fails closed with `policyBlocked`), rendered document inputs `inputs.path` (string) and/or `inputs.paths` (non-empty string array, deduplicated preserving order; absent/null/empty ignored; requires at least one path; rejects count `> maxDocuments`), and `config.{format, maxInputBytes, maxMarkdownBytes, maxDocuments, allowedRoots, continueOnError}`.
      - Fails closed on non-empty `addon.env`, on `config.binaryPath`, or on any workflow-supplied `--anydoc-bin` executable override.
      - Emits the exact nested workflow payload (distinct from standalone CLI stdout): top-level `{ status: "ok", addon, stepId, markdown, documentCount, convertedCount, failedCount, replyText, fileMarkdown: { documents: [...], documentCount, convertedCount, failedCount, markdown, converter: { mode: "in-process" | "operator-exec", library: "noko-anydoc", version } } }` (with `markdown` joined by `\n\n---\n\n`), where each entry of `fileMarkdown.documents` is either `{ status: "ok", path, requestedPath, fileName, format, inputByteCount, markdown, markdownByteCount, truncated }` or (under `continueOnError: true`) `{ status: "failed", path, requestedPath, fileName, inputByteCount, error: { kind, message } }` (failing the step on first error when `continueOnError: false`), alongside workflow routing signals `when: { always: true, has_markdown: !markdown.isEmpty, has_failures: failedCount > 0 }`.
- **Strict Root Acquisition, Root-Relative Walk & Bounded Read via Foundation `noko-fsafe` (Modeled in `S3AnydocPolicy.lean`)**:
  - `max_input_bytes`: default `25_000_000`, ceiling `256_000_000`.
  - `max_markdown_bytes`: default `1_000_000`, ceiling `8_000_000` (UTF-8 scalar-boundary safe truncation).
  - `max_documents`: default `10`, ceiling `50`.
  - **Root authorization & Foundation `noko-fsafe` contract (`impl-plans/active/p0-foundation-fs-flock.md`)**:
    1. Reject NUL bytes in every root and requested path.
    2. **Effective authorized roots**:
       - When `allowed_roots` is non-empty (workflow or standalone): each configured root is resolved against `workingDirectory` and MUST be acquired strictly (walking every ancestor component with no symlinks) via **`noko-fsafe::Root::open(root_path, /* strict_no_symlink = */ true, hooks)`** (and in workflow mode remains bounded by host `noko-sandbox` readable roots).
       - When `allowed_roots` is omitted or empty in **workflow mode**: **intentional D21 hardening** — default containment pins the workflow's host-assigned `workingDirectory` via `noko-fsafe::Root::open(working_dir, true, hooks)` so omitted `allowedRoots` can never read arbitrary host files outside the workspace (workflows requiring external directories must declare explicit `config.allowedRoots` authorized by host/sandbox policy).
       - When `allowed_roots` is omitted or empty in **standalone CLI mode**: pin the target file's parent directory via `noko-fsafe::Root::open(parent_dir, true, hooks)` and read the leaf name.
    3. **Bounded nonblocking root-relative read**: Derive a strict root-relative path via `noko-fsafe::split_rel` (rejecting empty, `.`, `..`, NUL, or paths outside every pinned `Root`) and read directly via Foundation's **`Root::read_file(&rel, max_input_bytes)`**. `Root::read_file` performs a component-by-component `openat(O_NOFOLLOW)` relative walk beneath the pinned root fd, opens the leaf with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` (explicitly rejecting symlinks as `PolicyBlocked` and rejecting FIFOs/special files immediately without blocking), verifies regular file (`S_ISREG`), and enforces `max_input_bytes` across BOTH initial `fstat` size AND the bounded read stream (rejecting concurrent file growth past `max_input_bytes` with `FsafeError::TooLarge` -> `ErrorKind::ResourceLimit`).
    4. Pass ONLY those validated bounded bytes to `noko-plugin-anydoc-native` (`&[u8]`) OR stage those exact validated bytes into a private `0600` temp file inside a `0700` `noko-fsafe::Container` in `noko-plugin-anydoc-external`. Neither backend ever opens the user-supplied pathname directly.
  - **Required OS-level race test (`impl-plans/active/p3-plugin-s3-anydoc.md`)**: Using `noko-fsafe::FaultHooks`, test (a) normal in-root file conversion, (b) **strict root acquisition race** (replacing an ancestor component of an authorized root with a symlink during `Root::open(..., true, hooks)` -> rejected before any file walk), (c) swapping an intermediate/leaf component to a symlink or FIFO mid-walk (`O_NOFOLLOW | O_NONBLOCK` -> fails closed without blocking, zero bytes passed to either backend), and (d) concurrent file growth past `max_input_bytes` during `Root::read_file` (`ResourceLimit`, zero bytes passed to either backend).
- **D21 Remediations**:
  1. **Eliminates `Q-RUN13-03` wazero/WASM blocker & macOS-only limitation**: Native Rust crate works identically on macOS and Linux.
  2. **Fixes root-acquisition, walk TOCTOU, FIFO-blocking, and growth-past-cap windows in `FileMarkdownAddon.swift:399-426`**: Replaces canonicalize-then-open with Foundation `noko-fsafe::Root::open(..., strict_no_symlink = true, hooks)` + `Root::read_file(&rel, max_input_bytes)` (`O_NOFOLLOW | O_NONBLOCK`), passing identical validated bytes to both backends, and confines empty workflow `allowedRoots` to `workingDirectory`.
  3. **Fixes unkillable FFI deadline leak (`withAnydocDeadline`)**: Because `noko-plugin` executes `noko-anydoc` as a bounded `noko-procrun` subprocess, step deadlines kill the entire process group deterministically with zero orphaned converter threads.
  4. **Preserves workflow nested `fileMarkdown` envelope & operator-only converter authority**: Workflow inputs provide document path data only and can never override the converter binary.

---

## 6. Standalone macOS Apple CLI (`crates/plugins/apple`, `bins/noko-apple`, `bins/noko-apple-reader`) — D16

**Upstream baseline**: `decisions.md` `D16`, `command.md` §5 & §5.2, `vemna/impl-plans/active/p3-apple-{core,graphql,native-calendar,notes-mail,notifications-clock,phone,cli,amendments}.md`, `apple-gateway` (`a57de9d`, v0.1.19, 103 source files, 318 test cases).

### 6.1 D16 Standalone-Only Boundary & Platform Gate

1. **Standalone CLI only — NOT a workflow plugin**:
   - `crates/plugins/apple` MUST NOT contain a `noko-plugin.toml` manifest (`noko-release-units` rejects `noko-apple` if it ships one; `standalone_only = true` in `packaging/homebrew/units.toml`, target `darwin-arm64`).
   - `noko-plugin` unconditionally fails closed on any workflow node referencing `noko/apple-*` or `riela/apple-gateway-*` (`ApplePlatformGate.lean`).
   - Hidden audio child commands (`__phone-audio-player`, `__phone-audio-listener`) are dispatched ONLY inside `bins/noko-apple` (full role) — NEVER in `bins/noko-apple-reader` and NEVER in `bins/noko`.
2. **Cross-platform compilation (`#[cfg(target_os = "macos")]` + Linux stubs)**:
   - All pure-Rust crates (`core`, `config`, `filestore`, `osa`, `writeretry`, `gql`, `schema`, domain models/parsers/mappers, `read`, `write`, `cli`) compile and run unit tests on BOTH macOS and Linux.
   - macOS framework capabilities (EventKit, UserNotifications, Contacts, Accessibility, AppKit, CoreAudio/AVFAudio) live behind consumer-side traits in `crates/plugins/apple/native`. On `#[cfg(target_os = "macos")]`, per **D16**, implementations invoke either small macOS Swift helper executables (via `noko-procrun`, zero `unsafe` in Rust) or narrow `objc2`/CoreFoundation bridges (under crate-boundary `unsafe_code = "deny"` with item-scoped `#[allow(unsafe_code)]` and `// SAFETY:` comments). On `#[cfg(not(target_os = "macos"))]`, stub implementations return typed `AppleError::PlatformUnavailable` so `cargo build --workspace` and `cargo nextest run` pass cleanly on Linux.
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

## 7. Lean 4 Formal Specification Design (`formal/NokoSpec/Plugins/SocialWebApple/`)

### 7.1 Module Layout and Wave 3 Conflict-Free Wiring

> **CRITICAL CROSS-WAVE BOUNDARY**: `formal/NokoSpec/Plugins.lean` is owned by Wave 3 and MUST NOT be created or modified in Wave 4. Wave 4 creates `formal/NokoSpec/Plugins/SocialWebApple.lean` (re-exporting the 5 modules below) and adds a single `import NokoSpec.Plugins.SocialWebApple` line to `formal/NokoSpec.lean`.

- Toolchain: Lean `4.36.0`, `lake build` with `-DwarningAsError=true`, zero external Lean dependencies (core + `Std` only).
- Hygiene: ZERO `sorry`, ZERO `admit` tactic (and avoid naming any function or identifier `admit`), zero custom `axiom`s, zero warnings, total computable decision cores, substantive universal theorems.

### 7.2 Module Specifications and Required Substantive Theorems

#### 1. `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`
- **Imports**: `NokoSpec.Common.WriteRetry`, `NokoSpec.Protocol.GatewayKitTier`
- **Models**:
  - `SocialCrateGraph`: Explicit workspace crate descriptors (`CrateNode { id, layer : WorkspaceLayer, pluginId : Option String, directDeps : List String }`, where `WorkspaceLayer := foundation | sdk | aiAgents | plugin | core | services | app | desktop | bin`), transitive dependency reachability (`reachableDeps`), D20 external-boundary predicate (accepting external edges ONLY to `foundation`/`sdk` and approved intra-plugin edges where `dep.pluginId = some p`, while rejecting cross-plugin `dep.pluginId = some q ≠ p`, `aiAgents`, `core`, `services`, `app`, `desktop`), and per-binary forbidden transitive tier crate lists for X, Instagram, Meta Marketing (4 binaries), TikTok Business, Resend, and Thread.
  - `MetaSpendPolicy`: `AccountMode` (`verifiedNonBillableTest | billable | unverified`), `RiskLevel` (`low | highImpact | spend | denied`), `TermKind`, `classifyRisk`, `authorizeSpend`, `MetaJournalState` (`prepared | inFlight | succeeded | outcomeUnknown | failedSafeToRetry`), `ReconcileVerdict` (`verifiedEffect | verifiedNoEffect | pending | unavailable`), `applyTransition`, `reconcile`, and `applyDirectF2` (fail-closed `policyDenied`).
  - `SocialWriteRetry`: `ResendMethod` (`get | post | patch | put | delete`), `resendAllowsRetry`, `resendFollowsRedirect`, `TikTokStage`, `TikTokCause`, `TikTokMode` (`safeRead | write`), `classifyTikTok`, `tiktokAllowsRetry`, and `ConfirmGate` (Instagram `--yes`, TikTok `--confirm-status == --status`, Meta `--confirm-account == adAccount`).
- **Required Substantive Theorems**:
  1. `social_plugin_d20_loose_coupling_with_intraplugin`: Legal intra-plugin edges (e.g., `x-read -> x-core`, `noko-x-reader -> {x-core, x-read, x-cli}`) are accepted by `validPluginGraph`, while EVERY cross-plugin edge (`p ≠ q`), Layer 2/4/5/6 host/runtime edge, and forbidden transitive tier edge (`noko-x-reader ->* x-write`, `noko-instagram-reader ->* instagram-write`, etc.) is rejected.
  2. `meta_four_tier_isolation`: Meta reader/deleter/writer/broker satisfy exact pairwise transitive forbidden crate separation.
  3. `meta_denied_term_never_below_denied`: Any request containing a denied policy term classifies as `.denied`.
  4. `meta_spend_only_verified_zero_liability`: `authorizeSpend mode liability = .authorized ↔ mode = .verifiedNonBillableTest ∧ liability = 0`.
  5. `meta_succeeded_is_terminal` & `meta_unknown_only_exits_via_verified_reconcile`: `succeeded` never transitions; `outcomeUnknown` remains `outcomeUnknown` under `pending`/`unavailable` and exits only under `verifiedEffect`/`verifiedNoEffect`.
  6. `meta_f2_direct_apply_always_denied`: `applyDirectF2` unconditionally returns `.policyDenied` without touching credentials or transport.
  7. `resend_delete_and_keyless_never_retry`: `resendAllowsRetry .delete k = false` for all `k`, and keyless `post`/`patch`/`put` never retry.
  8. `resend_mutations_never_redirect`: Every mutating `ResendMethod` (`post`, `patch`, `put`, `delete`) returns `resendFollowsRedirect = false`.
  9. `tiktok_timeout_never_retries_write`: For EVERY `TikTokStage` (including `.dns` and `.connect`), `CauseTimeout` classifies as `.unknown` and `tiktokAllowsRetry .write` returns `false`.
  10. `confirm_gates_fail_closed`: Unconfirmed Instagram/TikTok/Meta mutations are unconditionally rejected.

#### 2. `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean`
- **Imports**: `NokoSpec.Common.ListLemmas`
- **Models**:
  - `IPv4` (4 `UInt8` octets) & `isPublicIPv4 : IPv4 → Bool` implementing the exact 15 CIDR blocklist ranges (including the `192.0.0.9` / `192.0.0.10` exception).
  - `IPv6` (8 `UInt16` hextets), `isIPv4Mapped : IPv6 → Bool`, `extractMappedIPv4 : IPv6 → IPv4`, `isPublicIPv6 : IPv6 → Bool`, unified `IpAddr` (`v4 | v6`) and `isPublicIp : IpAddr → Bool`.
  - `checkAllAddrs : List IpAddr → Except GuardError IpAddr` (non-empty, `len <= 128`, every IP public, pins head).
  - `BackendKind` (`directHttp | localBrowser (guardedProxy : Bool) | hostedScraper`), `ExecContext` (`workflowPlugin | standaloneCli (allowPrivate : Bool)`), `RedirectHop`, `SubresourceRequest`, `WebMode` (`strictPublicWeb | fetchHttp | fetchApiKeyed | rest`), `evalHop`, `evalRedirectChain`, `evalBackendRequest`, `stripCrossOriginHeaders`.
- **Required Substantive Theorems**:
  1. `ipv4_private_loopback_linklocal_cgnat_blocked`: Universal theorems proving `10.x`, `127.x`, `169.254.x`, `100.64..127.x`, `172.16..31.x`, `192.168.x`, `0.x`, `224..255.x` all yield `isPublicIPv4 = false`.
  2. `ipv4_mapped_ipv6_matches_ipv4`: For every `v4 : IPv4`, `isPublicIp (.v6 (mkIPv4Mapped v4)) = isPublicIPv4 v4` (closing IPv4-mapped IPv6 SSRF bypasses).
  3. `ipv6_loopback_ula_linklocal_doc_blocked`: `::1`, `fc00::/7`, `fe80::/10`, `2001:db8::/32`, `2002::/16`, `3fff::/20` all yield `isPublicIPv6 = false`.
  4. `checkAllAddrs_sound`: Whenever `checkAllAddrs addrs = .ok pinned`, `pinned ∈ addrs`, `addrs.length <= 128`, `isPublicIp pinned = true`, and `∀ a ∈ addrs, isPublicIp a = true`.
  5. `checkAllAddrs_rejects_any_nonpublic`: If any `a ∈ addrs` has `isPublicIp a = false`, `checkAllAddrs addrs = .error .nonPublic`.
  6. `redirect_chain_revalidates_every_hop`: Every accepted redirect chain satisfies `hops.length <= maxHops`, no HTTPS->HTTP downgrade, no userinfo, and every hop passes `checkAllAddrs`.
  7. `workflow_rejects_unguarded_delegated_backend`: In `ExecContext.workflowPlugin`, BOTH `localBrowser false` AND `hostedScraper` unconditionally return `.error .unguardableBackend` before any connection.
  8. `workflow_enforces_guard_on_every_destination`: Quantified universally over ALL `backend : BackendKind`, whenever `evalBackendRequest .workflowPlugin backend ... = .ok ...`, `backend` is `.directHttp` or `.localBrowser true` AND every destination (initial URL, every redirect hop, AND every browser subresource request) satisfies `checkAllAddrs` with zero private-network override.
  9. `cross_origin_strips_sensitive_headers` & `api_keyed_refuses_cross_origin`: Cross-origin hops never retain `Authorization`/`Proxy-Authorization`/`Cookie`/`X-API-Key`/`Referer`; `fetchApiKeyed` refuses all cross-origin redirects; `rest` refuses all redirects regardless of status/origin.

#### 3. `formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean`
- **Imports**: `NokoSpec.Common.AssocMap`
- **Models**:
  - `SignatureProfile` (`svixV1 | timestampBodyV1`), `SignedMessage { deliveryId : Option String, timestamp : Nat, body : String }`, `validFraming : SignatureProfile → SignedMessage → Bool` (`svixV1` requires non-empty dot-free `deliveryId`; `timestampBodyV1` requires `deliveryId = none`), injective `encodeSignedMessage : SignatureProfile → SignedMessage → String`, and parameterized pure MAC oracle `macFn : String → String → String` over the encoded signing bytes.
  - `deriveReplayId : SignatureProfile → SignedMessage → String` (computes `"id:" ++ id` under `svixV1`, or `"hash:" ++ bodyHash(encodeSignedMessage profile msg)` under `timestampBodyV1`, derived strictly inside the verifier from the authenticated message — never supplied independently by callers).
  - `HmacVerificationInput { profile : SignatureProfile, secret : String, msg : SignedMessage, candidateSigs : List (String × String), now, maxSkew : Int }` and `verifyHmacRequest macFn inp` enforcing exact check order: (1) `validFraming` -> `.invalidMessageFraming`, (2) `|now - msg.timestamp| <= maxSkew` -> `.timestampOutOfSkew`, (3) `("v1", macFn secret (encodeSignedMessage profile msg)) ∈ candidateSigs` -> `.invalidSignature`.
  - `ReplayEntry { sourceId, replayId : String, expiresAt : Int }`, `ReplayStore { maxCapacity : Nat, entries : List ReplayEntry }`, `pruneExpired now store`, and atomic `verifyAndRecordWorkflow macFn retentionSecs inp store sourceId` (running `verifyHmacRequest`, checking `retentionSecs >= 2 * maxSkew`, deriving `replayId := deriveReplayId inp.profile inp.msg`, pruning strictly expired entries `expiresAt < now`, rejecting duplicate `(sourceId, replayId)`, failing closed with `.replayCacheSaturated` when `live.length >= maxCapacity` without evicting live entries, and atomically inserting `(sourceId, replayId, now + retentionSecs)`).
  - `RelayRecord { t : Int, fetched : Bool, payloadHash : String }`, `SourceConfig { sourceId : String, includeFetched : Bool }`, `ingestRelayRecord` (explicitly separate from inbound `verifyAndRecordWorkflow`).
  - `CloseOutcome` (`policyRevoked1008 | normalClose1000 | goingAway1001 | transportError | malformedFrame | canceled`), `isTerminal`, `streamNextAction`, `reconnectBackoff (attempt initialMs maxMs : Nat) : Nat`.
- **Required Substantive Theorems**:
  1. `encode_signed_message_injective`: For any fixed `profile` and valid messages `m1, m2`, `encodeSignedMessage profile m1 = encodeSignedMessage profile m2 → m1 = m2` (no cross-tuple framing collision within a source policy).
  2. `verify_check_order_and_mac_binding` & `verify_failure_preserves_replay_store`: `verifyHmacRequest macFn inp = .ok ()` iff `validFraming inp.profile inp.msg = true`, `|now - inp.msg.timestamp| <= inp.maxSkew`, AND `("v1", macFn inp.secret (encodeSignedMessage inp.profile inp.msg)) ∈ inp.candidateSigs`. Exact failure order without adding any MAC-injectivity axiom: (a) `validFraming inp.profile inp.msg = false` yields `verifyHmacRequest macFn inp = .error .invalidMessageFraming` before skew/MAC checks; (b) `validFraming inp.profile inp.msg = true` and `|now - inp.msg.timestamp| > inp.maxSkew` yields `verifyHmacRequest macFn inp = .error .timestampOutOfSkew` before the MAC check; (c) `validFraming inp.profile inp.msg = true`, `|now - inp.msg.timestamp| <= inp.maxSkew`, and `("v1", macFn inp.secret (encodeSignedMessage inp.profile inp.msg)) ∉ inp.candidateSigs` yields `verifyHmacRequest macFn inp = .error .invalidSignature`. Separately at the workflow boundary (`verify_failure_preserves_replay_store`), whenever `verifyHmacRequest macFn inp = .error e` (for any `e ∈ {.invalidMessageFraming, .timestampOutOfSkew, .invalidSignature}`), `verifyAndRecordWorkflow macFn retentionSecs inp store sourceId` fails immediately with `.error e` before any prune or insert, leaving `ReplayStore` unchanged under the workflow state-transition step.
  3. `prune_never_drops_unexpired`: For every entry `e ∈ store.entries`, if `e.expiresAt >= now` then `e ∈ (pruneExpired now store).entries`.
  4. `workflow_verify_rejects_repeat_within_window`: If `verifyAndRecordWorkflow` accepts authenticated `(sourceId, profile, msg)` at time `now` yielding `store'`, then ANY subsequent workflow invocation with the same authenticated `(sourceId, profile, msg)` at `now'` with `now <= now' <= now + retentionSecs` and within skew (`|now' - msg.timestamp| <= maxSkew`) returns `.error .replayDetected` (even across distinct action processes sharing `ReplayStore`), and repeating the same authenticated delivery always derives the identical replay identity.
  5. `workflow_verify_fails_closed_when_saturated`: When all entries in `store` are live (`expiresAt >= now`), `store.entries.length >= store.maxCapacity`, and `(sourceId, deriveReplayId profile msg)` is absent, a valid authenticated request returns `.error .replayCacheSaturated` without evicting any live entry.
  6. `fetched_record_dropped_unless_included`: When `record.fetched = true` and `cfg.includeFetched = false`, `ingestRelayRecord` returns `.droppedFetched`.
  7. `close_1008_always_terminal` & `normal_close_no_reconnect_stops_cleanly`: `isTerminal .policyRevoked1008 = true`, `streamNextAction .policyRevoked1008 true = .stopTerminal`; `streamNextAction .normalClose1000 false = .stopClean` and `streamNextAction .goingAway1001 false = .stopClean`.
  8. `backoff_bounded_and_monotone`: For all `attempt`, `reconnectBackoff attempt initial max <= max` and `a1 <= a2 → reconnectBackoff a1 initial max <= reconnectBackoff a2 initial max`.

#### 4. `formal/NokoSpec/Plugins/SocialWebApple/S3AnydocPolicy.lean`
- **Imports**: `NokoSpec.Foundation.Fsafe`, `NokoSpec.Common.ListLemmas`
- **Models**:
  - **S3**: `validS3ObjectKey` (via `Fsafe.validRel`), `PayloadPolicy` (`unsignedPayload | sha256Hex64 | streaming | other`), `verifySigV4Policy` (skew `<= 900`, presigned `<= 604800`, accepted region, non-streaming payload), `S3Grant`, `authorizeS3` (default deny, exact op+bucket+prefix), `PageTokenScope`, `verifyPageTokenScope` (all 7 fields + `now <= expiresAt`).
  - **Anydoc**: `AnydocFormat` (exact 12 formats), `parseFormat`, `formatFromExtension` (case-insensitive alias table), `resolveFormat` (explicit > content > extension), `AnydocLimits` (input ceiling `256_000_000`, markdown ceiling `8_000_000`, doc ceiling `50`), `RootWalkCheck` (strict root acquisition `rootAncestorSymlink : Bool` modeling `Root::open(..., strict_no_symlink = true, ...)`, authorized root components `rootComps`, relative path `relPath` validated by `Fsafe.validRel`, explicit no-follow symlink rejection `encounteredSymlink : Bool`), `BoundedReadCheck` (`isRegularFile : Bool`, `isSpecialOrFifo : Bool`, `statSize : Nat`, `streamBytes : Nat`, `maxInputBytes : Nat`, modeling Foundation `Root::read_file` with `O_NONBLOCK` and enforcing both `statSize <= maxInputBytes` AND `streamBytes <= maxInputBytes` to reject concurrent growth during read), `ConverterSelection` (`ExecMode := workflowPlugin | standaloneCli`, `selectConverter mode operatorBin workflowOverride` rejecting any workflow override and pinning workflow mode to native or operator-trusted config), and `truncatedLen`.
- **Required Substantive Theorems**:
  1. `s3_valid_key_contained_in_bucket`: If `validS3ObjectKey k = true`, `Fsafe.resolve bucketRoot (Fsafe.split k)` has `bucketRoot` as a prefix (no traversal escape).
  2. `s3_streaming_payload_always_rejected` & `s3_skew_and_presigned_bounds`: `streaming` payload policy is always rejected; `|skew| > 900` or `presignedTtl > 604800` is always rejected.
  3. `s3_authz_default_deny`: Empty grant list denies every `(principal, op, bucket, key)`.
  4. `s3_pagetoken_scope_exact`: `verifyPageTokenScope` accepts iff all 7 scope fields match AND `now <= expiresAt`.
  5. `anydoc_extension_aliases_sound`: Exact alias theorems (`"xlsx" -> .excel`, `"docm" -> .docx`, `"ppsx" -> .pptx`, `"pot" -> .ppt`, etc.) and `resolveFormat` explicit-beats-content-beats-extension precedence.
  6. `anydoc_strict_root_and_walk_containment`: Any accepted root-bound document walk satisfies `rootAncestorSymlink = false` (strict root acquisition), `Fsafe.validRel relPath = true`, `encounteredSymlink = false`, and `Fsafe.resolve rootComps (Fsafe.split relPath)` has `rootComps` as a prefix (never escaping the pinned root).
  7. `anydoc_bounded_read_rejects_special_growth_and_oversize`: Any non-regular file, FIFO/special file (`isSpecialOrFifo = true`), `statSize > maxInputBytes`, `streamBytes > maxInputBytes` (concurrent growth during read), `maxInputBytes > 256_000_000`, or `docCount > maxDocuments` is rejected with zero bytes passed to any converter; `truncatedLen rawLen maxBytes <= min rawLen maxBytes`.
  8. `anydoc_workflow_converter_operator_controlled`: In `ExecMode.workflowPlugin`, any non-`none` `workflowOverride` (such as `config.binaryPath` or workflow `--anydoc-bin`) is unconditionally rejected (`.error .policyBlocked`), and accepted workflow conversions select only `.native` or the operator-supplied binary.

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

## 8. Upstream Defect Remediation Ledger (D21) & Inline Clarifications

Per Wave 4 constraints, no external Q&A files (`design-docs/qa/*` or `design-docs/user-qa/*`) are created. All upstream defect remediations and previously open `vemna` clarifications are resolved inline here and feed directly into the final `design-docs/specs/design-verification-cutover.md` audit:

| ID | Upstream Source / Ref | Upstream Defect or Ambiguity | Binding `noko` Remediation / Disposition |
|---|---|---|---|
| **W4-D21-01** | `x-gateway` `XGatewayStreamExecutor.swift:190` | Split stream lines on Swift `Character("\n")`, failing to split `\r\n` frames until EOF; pre-response transport errors exited silently with 0 events. | Byte-level `\r\n` and `\n` splitting; explicit `NETWORK_FAILURE` (exit 9) on pre-response stream failures. |
| **W4-D21-02** | `x-gateway` / `p3-x-operations.md` & `qa-upstream-findings.md` `F5` & `ProductionNodeAdapter+X{GatewaySDKAddon,Collect,Digest}.swift` | Media downloads followed symlinks (`0644`); file uploads read unbounded files; x-digest baked personal `@tacogips` default (`F5`). | `noko-fsafe` root-pinned `O_NOFOLLOW` downloads/digest state, bounded upload size cap (default 512 MiB), no hardcoded personal account default while preserving all 5 `noko/x-digest`, `noko/x-collect`, and `riela/x-gateway-reader` read-only capabilities inside `noko-x-reader`. |
| **W4-D21-03** | `instagram-gateway` / `F11` (`Q-RUN13-04`) | Runtime-only tiering; `story_insights` webhook decoded as `unknown`; TOML accepted `literal:<value>` plaintext secrets. | Compile-time reader/writer crate isolation; typed `StoryInsights` decode; reject `literal:` secrets in production configs (require `env:`/`kinko:`). |
| **W4-D21-04** | `meta-marketing-gateway` / `F2` (`Q-RUN13-01`, `Q-RUN13-02`) | `graph post --apply true` bypassed Plan/Journal/SpendSafety; Writer/Deleter could follow same-host 307/308; broker needed deployable distinct-UID socket contract; retry overlap on DNS/TLS timeout. | Fail-closed `policyDenied` (exit 6) before credential/HTTP on unjournaled direct apply; `RefuseRedirects` on all mutations; `0700` state-dir + `0750` socket-dir + `0660` socket with dual-end peer-UID check; strict 7-priority GET retry table. |
| **W4-D21-05** | `tiktok-business-gateway` / `p3-tiktok-business-amendments.md` | `(StageDNS, CauseTimeout)` overlap risked write retry; writer success `request_id` lacked direct core return; URL-escaped credential leaks. | `CauseTimeout` at any stage precedes `StageDNS`/`StageConnect` (`Unknown`, never write-retried); core executor returns redacted `request_id`; redact verbatim + URL-encoded credentials. |
| **W4-D21-06** | `resend-gateway` / `p3-resend-core.md` & `OQ-RUN12-3` | Blind `DELETE` retry on dispatched failures; bodyless `DELETE` same-host `307`/`308` + HTTP/2 replay; `GET` HTTPS->HTTP downgrade; `convertToSnakeCase` corrupted user maps; creation stdout ambiguity. | Never retry `DELETE` or keyless writes; `RefuseRedirects` on all mutations + HTTP/1.1 no-keepalive non-replay transport; refuse HTTPS->HTTP `GET` downgrades & strip cross-origin auth; `serde` preserves user maps; dual-sentinel rule permits verbatim stdout ONLY on `api-keys create`/`webhooks create` (with `--redact-issued` option). |
| **W4-D21-07** | `thread-gateway` / `p3-thread-amendments.md` | Runtime-only tiering; `URLSession.shared` followed redirects leaking `access_token` query parameter; unredacted error bodies & Swift `String(describing:)` dumps. | Compile-time reader/writer crate isolation; `RefuseRedirects` on all authenticated calls; scrub `access_token`/`client_secret`/`input_token` in clean Rust stderr errors. |
| **W4-D21-08** | `web-gateway` / `p3-web-amendments.md`, `OQ-RUN12-2`, `ProductionNodeAdapter+WebCollect.swift` | Unrestricted loopback/link-local SSRF (including delegated browser/hosted backends); `rest` HTTP/1 & HTTP/2 replay risk; `fetch` Referer/ZenRows `apikey` cross-origin redirect leak; float64 narrowing; exit 64 split; 401 vs 422 `rest` status ambiguity. | Connector-level default-ON SSRF public-IP guard across direct HTTP and guarded local browser proxy (navigation + redirects + subresources), with unconditional fail-closed workflow rejection of unguardable browsers and hosted scrapers (standalone-only hosted scrapers and `--allow-private-network` rejected in workflow mode); dedicated `noko/web-collect` (`collect` + index-only `compact-state`) binding; `rest` HTTP/1.1 no-replay + `RefuseRedirects` + explicit `--fail-on-http-error`; `fetch` cross-origin header/Referer strip and API-keyed redirect block; `serde_json::Number`; exit 2 usage; `acp` LLM mode over `noko-acp` subprocess (D20). |
| **W4-D21-09** | `web-hooky` / `run12-webhooky-blocked.md` (`OQ-RUN12-1`) & `EventLiveServe+Webhooky.swift` | Blocked on Go module pins; `webhookyJSONValue` narrowed ints >= 2^53; `events serve` retried terminal close `1008` every 5s forever; needed cross-invocation replay protection for inbound webhook verification. | Native Rust `tokio-tungstenite` + `rustls` official plugin (`noko-webhooky`); verbatim `serde_json::RawValue` payloads; exit 4 terminal signal on close `1008`; formally proved injective per-source `SignatureProfile` HMAC + skew + verifier-derived replay identity + mandatory shared atomic cross-invocation replay store (fail-closed on saturation/unavailability, retention `>= 2 * max_skew`). |
| **W4-D21-10** | `s3-gateway` / `w0-s3-closure.md` | Missing `fsafe` sync trace hooks blocked `strict` durability test; listener-close race in `TestStopClosesTheBackend`. | Expose file/dir fsync trace hooks on `noko-fsafe` POSIX seam; structured `CancellationToken` + `JoinSet` drain before backend close. |
| **W4-D21-11** | `anydoc-swift` / `p3-anydoc.md` (`Q-RUN13-03`) & `FileMarkdownAddon.swift` | Blocked on `wazero`/WASM and macOS-only; root/pathname-to-open TOCTOU, FIFO blocking, concurrent growth past size cap, unrestricted omitted `allowedRoots`, unkillable FFI thread on deadline. | Direct native Rust `anydoc` crate on **macOS + Linux** (operator-only `NOKO_ANYDOC_BIN` fallback, rejecting workflow overrides); Foundation `noko-fsafe::Root::open(..., strict_no_symlink = true, hooks)` + `Root::read_file(&rel, max_input_bytes)` (`O_NOFOLLOW | O_NONBLOCK`) passed identically to both backends (empty workflow `allowedRoots` confined to `workingDirectory`); full nested `fileMarkdown` workflow payload + `when` signals; subprocess process-group kill on deadline via `noko-plugin` + `noko-procrun`. |
| **W4-D21-12** | `apple-gateway` / `p3-apple-amendments.md` | Missing `NSMicrophoneUsageDescription` in `AppleGatewayInfo.plist`; broken `riela __phone-audio-player` host-routing bug; ad-hoc signing TCC reset note. | Include `NSMicrophoneUsageDescription` in `NokoAppleInfo.plist.tmpl` (`com.tacogips.noko-apple`); D16 standalone-only architecture keeps `__phone-audio-*` strictly inside `noko-apple` (never in `noko`); release formula signing caveats documented. |

---

## 9. Verification Contract

### 9.1 Wave 4 Formal Verification Gate (Immediate)

Every Wave 4 Lean 4 file (`formal/NokoSpec/Plugins/SocialWebApple/{SocialTierPolicy,WebPublicIpGuard,WebhookySecurity,S3AnydocPolicy,ApplePlatformGate}.lean`, `formal/NokoSpec/Plugins/SocialWebApple.lean`, and the import line in `formal/NokoSpec.lean`) MUST pass:

```bash
cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean
```

- Zero warnings under `-DwarningAsError=true`.
- Zero `sorry` and zero `admit` tactic usage (and zero identifier naming collisions with `admit`).
- Zero edits outside allowed Wave 4 writable paths; `formal/NokoSpec/Plugins.lean` MUST NOT exist in Wave 4.

### 9.2 Downstream Phase 3 Rust Implementation Gates (Governed by the 6 `impl-plans/active/p3-*.md` Plans)

Once Phase 3 Rust implementation begins (after the global `D17`/`D21` planning gate passes):
- `CARGO_TERM_QUIET=true cargo build --workspace --locked` on macOS (`darwin-arm64`) and Linux (`x86_64-unknown-linux-gnu`), proving non-macOS Apple stubs compile cleanly.
- `CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings`.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace` (all offline unit/integration/redaction/SSRF/HMAC/retry/tier-isolation tests; zero live calls unless `NOKO_TEST_LIVE_<AREA>=1`).
- `noko-archtest` asserting D20 loose coupling, compile-time tier isolation across all 20 Wave 4 binaries (18 official plugin binaries across 10 official plugins + 2 standalone macOS Apple binaries, plus `libexec/NokoAppleNotifier.app`), zero ambient `std::env`, `unsafe_code` lint compliance, and D12 zero `"gateway"` user-facing prose.
- `noko-formal-harness` (`NOKO_FORMAL_ORACLE=1`) differential tests against all 5 `NokoSpec.Plugins.SocialWebApple.*` modules.
