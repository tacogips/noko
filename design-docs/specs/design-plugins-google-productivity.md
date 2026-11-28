# Google and Productivity Official Plugins Design

This document specifies the Rust-native architecture, `noko-plugin.toml` dual-execution contracts, compile-time tier isolation, upstream defect remediations, Phase 3 implementation plan partitioning, and Lean 4 formal specifications for all **10 Google and Productivity official plugins** in **noko**:

1. **Gmail** (`crates/plugins/gmail`, 5 binaries)
2. **Google Analytics** (`crates/plugins/google-analytics`, 3 binaries)
3. **Google Documents (Docs, Sheets, Drive)** (`crates/plugins/google-documents`, 6 binaries)
4. **Google Calendar** (`crates/plugins/google-calendar`, 2 binaries)
5. **Google Marketing** (`crates/plugins/google-marketing`, 4 binaries)
6. **Google Service** (`crates/plugins/google-service`, 5 binaries)
7. **Google Document OCR** (`crates/plugins/google-document-ocr`, 4 binaries: 3 tier-isolated + 1 full standalone)
8. **Notion** (`crates/plugins/notion`, 2 binaries)
9. **Wrike** (`crates/plugins/wrike`, 3 binaries)
10. **YouTube** (`crates/plugins/youtube`, 2 binaries: 1 read/collect tier-isolated + 1 full standalone)

**Totals**: **10 official plugin workspace packages**, **10 archive units**, **36 independently installable standalone/plugin CLI binaries** (32 baseline binaries plus 4 compile-time-isolated OCR/YouTube tier executables pending protected-baseline reconciliation `W3-AMEND-01` in §8), **36 Homebrew formulas**, **5 Phase 3 Rust implementation plans**, and **7 Lean 4 formal specification and proof modules** wired through `NokoSpec.Plugins`.

**Binding Baselines**: [decisions.md](decisions.md) (`D1`-`D21`), [architecture.md](architecture.md) (§1.2, §2, §3.1-§3.4, §3.6, §3.8, §5, §7), [command.md](command.md) (§4.3, §4.4, §5, §6), [dependencies.md](dependencies.md), and [design-lean-verification.md](design-lean-verification.md).

**Read-Only Reference Baselines Audited**:
- `/Users/taco/gits/tacogips/vemna` (`design-docs/specs/design-run09.md`, `design-run10.md`, `design-run11.md`, `design-docs/references/riela-source/gateways-{a,b,c}.md`, `design-docs/user-qa/qa-upstream-findings.md`, `impl-plans/{active,completed}/p3-*.md`, `impl-plans/completed/p1-googleauth-*.md`, `internal/googleauth/`, and `internal/gateways/{gmail,googleanalytics,googledocuments,googlecalendar,googlemarketing,googleservice,googledocumentocr,notion,wrike,youtube}/`).
- `/Users/taco/gits/tacogips/riela` (`Sources/RielaAddons/RielaAddons.swift`, `Sources/RielaCLI/ProductionNodeAdapter+{LocalGatewaySupport,GmailCollect,GmailDigest,GmailGatewayCLIAddons,GoogleAnalyticsGatewayAddons,GoogleDocumentsGatewayAddons,GoogleServiceGatewayAddons,NotionGatewayAddons,NotionPublishBlocks,WrikeGatewayAddons,YouTubeCollect,YouTubeGatewayAddons}.swift`, `NotionGatewayFailureClassification.swift`, and `SpecialistWrikeGatewayAdapter.swift`).

---

## 1. Cross-Plugin Architectural Contract (D12, D14, D15, D19, D20, D21)

### 1.1 Loose Coupling and Dual Execution (`D20`)

Every one of the 10 plugins is a loosely-coupled Layer 3 package under `crates/plugins/<name>/` shipping a declarative `noko-plugin.toml` manifest alongside thin executable packages under `bins/noko-<tool>[-<tier>]/`:

```mermaid
flowchart LR
    HOST["noko CLI / noko-runner / noko-plugin (Layer 5)"]
    MANIFEST["crates/plugins/<name>/noko-plugin.toml"]
    BIN["bins/noko-<tool>[-<tier>] (Standalone CLI & Plugin Executable)"]
    TIER["crates/plugins/<name>/{core,read,write,...} (Layer 3)"]
    SDK["Layer 1 SDK (noko-tool-kit, noko-google-auth, noko-oauth)"]
    FOUND["Layer 0 Foundation (noko-fsafe, noko-flock, noko-httpx, noko-retry, noko-procrun, noko-kinko, noko-clock, noko-redact, noko-cliargs, noko-buildinfo)"]

    HOST -- "reads manifest" --> MANIFEST
    HOST -- "spawns bounded subprocess (argv + NOKO_PLUGIN_* env)" --> BIN
    BIN --> TIER
    TIER --> SDK
    TIER --> FOUND
    SDK --> FOUND
```

1. **Zero core coupling**: Crates under `crates/plugins/*` may depend ONLY on Layer 0 (`crates/foundation/*`) and Layer 1 (`noko-tool-kit`, `noko-google-auth`, `noko-oauth`). They MUST NEVER depend on `crates/core/*`, `crates/services/*`, `crates/app/*`, or `crates/desktop/*`. Conversely, `noko-plugin` and all Layer 4-6 crates have ZERO compile-time dependency on `crates/plugins/*`. Enforced by `noko-archtest` via `cargo metadata`.
2. **Dual execution**:
   - **Plugin mode**: `noko plugin action <plugin_id> <action>`, `noko node run noko/<workflow_id>` (or supported legacy `riela/<legacy_id>`), and workflow plugin nodes resolve the identifier deterministically across enabled `noko-plugin.toml` manifests to a unique `(plugin_id, action, pinned_executable)` triple and invoke the pinned tier binary as a bounded `noko-procrun` / `noko-sandbox` subprocess with plugin root cwd (`NOKO_PLUGIN_ROOT`) and host-injected `NOKO_BIN_PATH`, `NOKO_SOCKET_PATH`/`NOKO_API_URL`, per-invocation `NOKO_PLUGIN_AUTH_TOKEN`, `NOKO_PLUGIN_ID`, `NOKO_PLUGIN_ROOT`, `NOKO_PLUGIN_CONFIG_DIR`, `NOKO_PLUGIN_STATE_DIR`, `NOKO_PLUGIN_EVENT_JSON`, plus reserved host-owned workflow file-context roots (`NOKO_WORKFLOW_WORKING_DIR`, `NOKO_ARTIFACT_DIR`, and optional `NOKO_PLUGIN_ALLOWED_READ_ROOTS`, never overridable by workflow `addon.env`, `config`, or `arguments`).
   - **Standalone CLI mode**: Every `bins/noko-<tool>[-<tier>]` binary executes independently on macOS (`darwin-arm64`, `darwin-x64`) and Linux (`linux-arm64`, `linux-x64`) with zero dependency on a running `noko` daemon and installs individually via Homebrew (`brew install tacogips/tap/noko-<tool>[-<tier>]`).
3. **Manifest action pinning and default-deny host scopes**: Every `[[actions]]` entry in `noko-plugin.toml` pins exactly one tier `executable`, declares explicit single-token `workflow_ids` (canonical `noko/<name>` and legacy `riela/<name>` aliases), sets `host_scopes = []` unless an action explicitly needs a scoped host call (such as `kv:read`/`kv:write` for `gmail-digest` state), and forwards workflow arguments strictly as inputs to the pinned executable. Workflow variables or `-- [args...]` can NEVER re-target a higher-tier binary or escalate `host_scopes`.
4. **Thin composition roots and zero ambient env**: No library crate under `crates/plugins/*` calls `std::env::var`, `std::env::vars`, or reads global wall clocks/filesystems directly. Each `bins/noko-*/src/main.rs` constructs an explicit `EnvMap`, `SystemClock`, `fsafe::Root`, `httpx::Client`, `oauth::SystemOpener`, and `kinko::Client` / `gcloud` runner and delegates immediately to its tier CLI entrypoint. Zero-default library constructors fail closed (no live HTTP, no browser opener, no subprocess execution).

### 1.2 Compile-Time Tier Isolation Strategy (`D19`)

Because Cargo unifies feature flags across workspace members under `cargo build --workspace` (`dependencies.md` §1.3), feature flags alone inside a single shared library crate cannot prevent a reader binary from linking writer/admin code during workspace builds. Therefore, `noko` enforces **two-layer compile-time tier isolation**:

1. **Workspace-safe structural crate separation (authoritative invariant)**: Every tiered plugin splits into a tier-free `core` crate (`noko-plugin-<domain>-core`), disjoint or strictly layered tier crates (`...-read`, `...-write`/`-draft`/`-send`/`-mailbox`/`-ingest`/`-remove`/`-admin`), a tier-free CLI core crate (`...-cli`), and one thin binary package per tier under `bins/noko-<domain>-<tier>/`. Lower-tier binary `Cargo.toml` manifests depend ONLY on `core` + their permitted tier crate(s) and never list higher-tier crates.
2. **Optional Cargo feature gates for single-crate/SDK consumers**: Where a facade or test harness re-exports optional tiers from a meta-crate (e.g., `tier-read`, `tier-write`, `tier-admin`), features remain additive and are NEVER relied upon by `bins/noko-*` for tier isolation.
3. **Runtime full-catalog authorization (names-only)**: The `core` crate embeds a static names-only catalog of known higher-tier operations (zero write implementation code) so lower-tier binaries fail closed with deterministic domain denial codes (`CAPABILITY_DENIED`, `FORBIDDEN_COMMAND`, `WRITE_DISABLED`, `FORBIDDEN_CAPABILITY`) and zero credential or provider requests when invoked with a higher-tier operation.
4. **Automated graph enforcement (`noko-archtest` + `noko-release-units`)**: `noko-archtest` parses `cargo metadata` and asserts that every binary package in `bins/noko-*` has zero transitive dependency on its forbidden tier crates or test-support crates, and `noko-release-units` validates that every `noko-plugin.toml` action executable resolves to a shipped binary in `packaging/homebrew/units.toml`.

### 1.3 Naming, User-Facing Surface (`D12`, `D14`), and Credential Compatibility

- **Zero `"gateway"` in user-facing surfaces (`D12`)**: All CLI binary names (`noko-*`), `--help`/usage output, authored error/diagnostic prose, SDL header comments (`# noko-<tool>-<tier> schema`), plugin descriptions, and Homebrew formula descriptions omit the word `"gateway"`.
- **Internal/legacy compatibility bindings (non-user-facing)**: Existing user credentials, config paths, external env vars (`GMAIL_GATEWAY_*`, `GOOGLE_ANALYTICS_GATEWAY_*`, `GOOGLE_DOCUMENTS_GATEWAY_*`, `GOOGLE_{DOCS,SHEETS,DRIVE}_GATEWAY_*`, `GOOGLE_CALENDAR_GATEWAY_*`, `CALENDAR_GATEWAY_*`, `GOOGLE_MARKETING_GATEWAY_*`, `GOOGLE_SERVICE_GATEWAY_*`, `GOOGLE_DOCUMENT_OCR_GATEWAY_*`, `NOTION_API_KEY`, `NOTION_GATEWAY_SERVER_TOKEN`, `WRIKE_GATEWAY_*`, `YOUTUBE_GATEWAY_*`), legacy XDG state/config directory names, legacy `riela/*` workflow IDs, and internal SDK wire provider IDs remain accepted at the env/storage/workflow adapter boundary so existing user credentials and workflow bundles work seamlessly without reconfiguration. `NOKO_*` env overrides are accepted first where defined, falling back to the legacy external env names.
- **No `unsafe` code (`architecture.md` §1.2)**: All 10 Google and Productivity plugin crates inherit workspace `[lints.rust] unsafe_code = "forbid"`. All POSIX symlink/hardlink/mode/lock guarantees flow exclusively through audited Layer 0 `noko-fsafe`, `noko-flock`, and `noko-procrun`.
- **Live-test gate standardization**: Every plugin's live integration test is off by default and gated exclusively on `NOKO_TEST_LIVE_UNIT` (`1`, `all`, or `<plugin-slug>`), executed only through `kinko exec`.

### 1.4 Cross-Plugin Inventory and `noko-plugin.toml` Manifest Matrix

| Plugin Package (`crates/plugins/<name>`) | Archive Unit | Standalone Binaries (`bins/`) | Manifest Actions -> Pinned Executable | Canonical `noko/*` Workflow IDs (and Legacy `riela/*` Aliases) |
|---|---|---|---|---|
| `gmail` | `noko-gmail` | `noko-gmail-reader`, `noko-gmail-draft`, `noko-gmail-sender`, `noko-gmail-threads`, `noko-gmail-message-box` | `read` -> `noko-gmail-reader`; `draft` -> `noko-gmail-draft`; `send` -> `noko-gmail-sender`; `threads` -> `noko-gmail-threads`; `message-box` -> `noko-gmail-message-box`; `collect` -> `noko-gmail-reader`; `digest` -> `noko-gmail-reader` | `noko/gmail-read` (`riela/gmail-gateway-read`, `riela/gmail-gateway-reader`), `noko/gmail-draft` (`riela/gmail-gateway-draft`), `noko/gmail-send` (`riela/gmail-gateway-sender`), `noko/gmail-threads`, `noko/gmail-message-box`, `noko/gmail-collect` (`riela/gmail-collect`), `noko/gmail-digest` (`riela/gmail-digest`) |
| `google-analytics` | `noko-google-analytics` | `noko-google-analytics-reader`, `noko-google-analytics-writer`, `noko-google-analytics-admin` | `read` -> `noko-google-analytics-reader`; `write` -> `noko-google-analytics-writer`; `admin` -> `noko-google-analytics-admin` | `noko/google-analytics-read` (`riela/google-analytics-gateway-read`), `noko/google-analytics-write` (`riela/google-analytics-gateway-write`), `noko/google-analytics-admin` (`riela/google-analytics-gateway-admin`) |
| `google-documents` | `noko-google-documents` | `noko-google-docs-reader`, `noko-google-docs-writer`, `noko-google-sheet-reader`, `noko-google-sheet-writer`, `noko-google-drive-reader`, `noko-google-drive-writer` | `docs-read` -> `noko-google-docs-reader`; `docs-write` -> `noko-google-docs-writer`; `sheet-read` -> `noko-google-sheet-reader`; `sheet-write` -> `noko-google-sheet-writer`; `drive-read` -> `noko-google-drive-reader`; `drive-write` -> `noko-google-drive-writer` | `noko/google-docs-read` (`riela/google-docs-gateway-read`), `noko/google-docs-write` (`riela/google-docs-gateway-write`), `noko/google-sheet-read` (`riela/google-sheet-gateway-read`), `noko/google-sheet-write` (`riela/google-sheet-gateway-write`), `noko/google-drive-read` (`riela/google-drive-gateway-read`), `noko/google-drive-write` (`riela/google-drive-gateway-write`) |
| `google-calendar` | `noko-google-calendar` | `noko-google-calendar-reader`, `noko-google-calendar-writer` | `read` -> `noko-google-calendar-reader`; `write` -> `noko-google-calendar-writer` | `noko/google-calendar-read`, `noko/google-calendar-write` |
| `google-marketing` | `noko-google-marketing` | `noko-google-marketing-reader`, `noko-google-marketing-writer`, `noko-google-marketing-deleter`, `noko-google-marketing-admin` | `read` -> `noko-google-marketing-reader`; `write` -> `noko-google-marketing-writer`; `delete` -> `noko-google-marketing-deleter`; `admin` -> `noko-google-marketing-admin` | `noko/google-marketing-read`, `noko/google-marketing-write`, `noko/google-marketing-delete`, `noko/google-marketing-admin` |
| `google-service` | `noko-google-service` | `noko-google-service-reader`, `noko-google-service-writer`, `noko-google-service-deleter`, `noko-google-service-admin`, `noko-google-service-auth` | `read` -> `noko-google-service-reader`; `write` -> `noko-google-service-writer`; `delete` -> `noko-google-service-deleter`; `admin` -> `noko-google-service-admin`; `auth` -> `noko-google-service-auth` | `noko/google-service-read` (`riela/google-service-gateway-read`), `noko/google-service-write` (`riela/google-service-gateway-write`), `noko/google-service-delete`, `noko/google-service-admin`, `noko/google-service-auth` |
| `google-document-ocr` | `noko-google-document-ocr` | `noko-google-document-ocr-reader`, `noko-google-document-ocr-writer`, `noko-google-document-ocr-deleter`, `noko-google-document-ocr` (full standalone CLI; see `W3-AMEND-01` §8) | `read` -> `noko-google-document-ocr-reader`; `write` -> `noko-google-document-ocr-writer`; `delete` -> `noko-google-document-ocr-deleter` | `noko/google-document-ocr-read`, `noko/google-document-ocr-write`, `noko/google-document-ocr-delete` |
| `notion` | `noko-notion` | `noko-notion-reader`, `noko-notion-writer` | `read` -> `noko-notion-reader`; `write` -> `noko-notion-writer` (includes legacy `publishPage` & `uploadLocalFile` interception before GraphQL); `publish-blocks` -> `noko-notion-writer` | `noko/notion-read` (`riela/notion-gateway-read`), `noko/notion-write` (`riela/notion-gateway-write`, dispatching `publishPage` & `uploadLocalFile` + GraphQL), `noko/notion-publish-blocks` |
| `wrike` | `noko-wrike` | `noko-wrike-reader`, `noko-wrike-writer`, `noko-wrike-admin` | `read` -> `noko-wrike-reader`; `write` -> `noko-wrike-writer`; `admin` -> `noko-wrike-admin` | `noko/wrike-read` (`riela/wrike-gateway-read`), `noko/wrike-write` (`riela/wrike-gateway-write`), `noko/wrike-admin` (`riela/wrike-gateway-admin`) |
| `youtube` | `noko-youtube` | `noko-youtube-reader`, `noko-youtube` (full standalone CLI; see `W3-AMEND-01` §8) | `read` -> `noko-youtube-reader`; `collect` -> `noko-youtube-reader`; `write` -> `noko-youtube` | `noko/youtube-read` (`riela/youtube-gateway-read`), `noko/youtube-collect` (`riela/youtube-collect`), `noko/youtube-write` |

> **Deprecated Alias Exclusions (`D14`, `D15`)**: Deprecated upstream alias binaries (`google-documents`, `google-marketing` reader alias) and template greeting scaffolds (`AppCommand` greeting) are NOT built.

---

## 2. Shared Google Auth and Plugin SDK Boundaries

All Google plugins share Layer 1 `noko-google-auth`, `noko-oauth`, and `noko-tool-kit` without circular dependencies:

1. **`noko-google-auth` (`crates/sdk/noko-google-auth`)**:
   - Owns the 9-product `GoogleProduct` table (`calendar`, `gmail`, `docs`, `sheets`, `drive`, `analytics`, `marketing`, `ocr`, `service`), role scope matrices, Marketing `--product` sub-product validation (`google-ads`, `adsense`, `admob`, `analytics-data`, `search-console`), private `0700`/`0600` provider directory storage built on `noko-fsafe`, OAuth client registration (`clients register`), loopback callback settings/server, `gcloud` argv-only runner (`noko-procrun`, 8,192-byte stdout cap, 30s token/revoke timeout, configurable login timeout 1..600s), `Logout` cleanup, and `Bootstrap::prepare` / `Invocation::complete`.
   - **Preflight-before-bootstrap invariant (D21-04)**: Hosted CLI composition for Gmail and Google Analytics MUST run credential-free command dispatch (`help`, `version`, `graphql schema`, `graphql search`) and full local GraphQL preflight (parse, tier authorization, static budget, file-backed query/variables single-read producing an immutable `PreparedGraphQL`) **before** invoking `noko-google-auth` bootstrap, so `gcloud` never masks local validation/tier/budget errors and request files are never reopened.
   - **Shared `FileCredentialStore` / `OAuthCredentialVault` and `RS256` signer**: To avoid cross-plugin coupling between Layer 3 plugins (`gmail`, `google-document-ocr`, `google-service`), `noko-google-auth` provides the portable `noko-fsafe`-backed `FileCredentialStore`, `OAuthCredentialVault`, `LoopbackAuthorizer`, `BrowserLogin`, `OAuthClient` (including `invalid_grant` + `invalid_rapt` -> `AUTH_REQUIRED` mapping per D21-08), and pure-Rust in-process `Rs256Signer` (`rsa` + `pkcs8` + `sha2` + `zeroize`, zero `openssl` subprocess). Thus `crates/plugins/gmail`, `crates/plugins/google-document-ocr`, and `crates/plugins/google-service` depend on Layer 1 `noko-google-auth` and never depend on each other!
2. **`noko-tool-kit` (`crates/sdk/noko-tool-kit`)**:
   - Owns shared schema catalog types, deterministic SDL rendering, bounded schema search, GraphQL document/argv builders, `EnvMap` composition helpers, `LiveWriter` for pre-wait OAuth URL emission (`--open-browser false` / `--no-browser`), and typed response envelopes.

---

## 3. Google Plugins Design Specifications

### 3.1 Gmail (`crates/plugins/gmail`)

- **Crate layout**:
  - `noko-plugin-gmail-core`: 24 error codes, 7 exit codes (`0..=6`), `GmailMode` (`Reader | Draft | Sender | Threads | MessageBox`), `AccessMode` (`Read | ReadSend | ReadModify | Full`), TOML subset config loader (`NokoSpec.Common.TomlSubset` rules, env alias folding & conflict rejection), `PinStrict` journaled token-file transactions & home-relative lifecycle lock (`<HOME>/.local/state/gmail-gateway/auth-locks/<id>-<mode>.lock` over `noko-fsafe` + `noko-flock` enforcing `0700` dir and same-fd `0600` regular owner-held lock), single HTTP choke point (`Client`), dedicated HTTP/1-only non-pooled mutation transport (`pool_max_idle_per_host(0)`, `RefuseRedirects`, non-rewindable body), `AttemptBudget` (`1000`), `BoundedGet` (`https://gmail.googleapis.com` origin-only), auth resolver/coordinator, names-only `FullCatalog` (15 queries, 24 mutations, 27 objects, 17 inputs, 9 enums, `DateTime` scalar), hydration planner & static budget checker (`> 1000` -> `RESOURCE_LIMIT` exit 2).
  - `noko-plugin-gmail-read`: Read provider (`SearchThreads`, `GetThread`, `GetMessage`, `GetMessageBodyFiles`, `GetAttachment`, `GetAttachmentPayload`, `ListLabels`, `GetProfile`), message file materialization (`mgf_...` download keys, UTF-8-safe `<= 200B` filenames, atomic `0600` writes), read service facade, 13 read GraphQL resolvers, plus higher-order read-only workflow engines **`collect`** (`noko/gmail-collect`: mailbox + `message-bodies` collector with 8 MiB payload budget and retry backlog) and **`digest`** (`noko/gmail-digest`: `read-state`, `normalize-new-mail`, `inspect-attachments`, `validate-summary-output`, `persist-state`, `no-mail-output`).
  - `noko-plugin-gmail-outbound`: `OutboundMail`, RFC 5322 / MIME builder (RFC 2047 45-byte chunks, 76-col base64, 25 MiB cap), reply/forward header planning (shared only by `draft` and `send`).
  - `noko-plugin-gmail-draft`: 2 draft queries + 5 draft mutations (`GET/POST/PUT/DELETE /drafts`, create/update/delete/reply-draft/forward-draft).
  - `noko-plugin-gmail-send`: 4 send mutations (`sendMessage`, `replyMessage`, `forwardMessage`, `sendDraft`).
  - `noko-plugin-gmail-mailbox`: 13 threads-tier mailbox/label mutations (11 REST endpoints).
  - `noko-plugin-gmail-ingest`: 2 message-box ingest mutations (`importMessage`, `insertMessage`).
  - `noko-plugin-gmail-cli`: Tier-free CLI parser, `doctor`, `config validate`, `auth`, `cache prune`, `file download`, hosted preflight (`PreparedGraphQL`) + `TierResolverFactory` seam.
- **Tier isolation matrix (enforced by `noko-archtest`)**:
  - `noko-gmail-reader`: links `core`, `read`, `cli`; forbids `outbound`, `draft`, `send`, `mailbox`, `ingest`.
  - `noko-gmail-draft`: links `core`, `read`, `outbound`, `draft`, `cli`; forbids `send`, `mailbox`, `ingest`.
  - `noko-gmail-sender`: links `core`, `read`, `outbound`, `draft`, `send`, `cli`; forbids `mailbox`, `ingest`.
  - `noko-gmail-threads`: links `core`, `read`, `mailbox`, `cli`; forbids `outbound`, `draft`, `send`, `ingest`.
  - `noko-gmail-message-box`: links `core`, `read`, `ingest`, `cli`; forbids `outbound`, `draft`, `send`, `mailbox`.
- **Key behavioral invariants**:
  - **Preflight precedence**: parse/validate (exit 2) -> tier authorization (`CAPABILITY_DENIED`, exit 5; wins over static budget whenever any root field is unauthorized) -> static budget (`> 1000`, `RESOURCE_LIMIT`, exit 2) -> request-local concurrency-safe exit-code reconciliation (`0..=6`).
  - **Write-retry safety (positive-evidence disjoint rule, `D21-01`)**: `mutationRetryDecision` evaluates strictly in precedence order:
    1. **Definitive HTTP response (`resp = Some(status)`)**: HTTP `429`, or HTTP `403` whose body (`<= 64 KiB`) contains `1..=16` `error.errors[].reason` entries all in `{rateLimitExceeded, userRateLimitExceeded}`, retries up to `MaxRetries` with delay `max(min(initial * 2^i, 60s), retryAfter)` iff `Retry-After <= 60s` (`Retry-After > 60s` stops immediately without retry). HTTP `5xx` is terminal `MUTATION_OUTCOME_UNKNOWN` (exit 5, zero retries). Any other `3xx`/`4xx` (redirects refused via `RefuseRedirects`) is a terminal rejection (`PROVIDER_API_ERROR`, exit 6, zero retries).
    2. **Transport failure (`resp = None`) — Mandatory positive no-dispatch evidence**: First verify `Foundation.Httpx.Failure.notDispatched == true` (positively established pre-handoff failure with `observerAttached == true`, `everHandedOver == false`, `preHandoffFailureObserved == true`, `bytesWritten == false`). Whenever `notDispatched == false` — including any connection hand-over, pooled reuse, or DNS fallback label lacking observer evidence — return terminal `MUTATION_OUTCOME_UNKNOWN` (exit 5, zero retries).
    3. **Terminal cause precedence (disjoint from pre-connection allowlist)**: Even when `notDispatched == true`, `CauseCanceled`, `CauseTimeout`, and `CauseReset` at **ANY** stage (explicitly including `(StageDNS, CauseReset)`, `(StageDNS, CauseTimeout)`, `(StageDNS, CauseCanceled)`, and `StageConnect`) NEVER retry and return terminal `MUTATION_OUTCOME_UNKNOWN` (exit 5; pre-admission cancellation prior to any attempt returns `CANCELLED` exit 5 without transport dispatch).
    4. **Pre-connection allowlist (`WriteFailedBeforeConnection`)**: Only when `notDispatched == true` AND `cause ∉ {CauseCanceled, CauseTimeout, CauseReset}`, allow bounded retry up to `MaxRetries` strictly on `(StageDNS, {CauseNoSuchHost, CauseDNSTemporary, CauseNetworkUnreachable, CauseOther})` or `(StageConnect, {CauseConnectionRefused, CauseNetworkUnreachable})`. Every other `(stage, cause)` — including `StageNone`, `StageTLS`, `StageRequestWriting`, `StageRequestWritten`, `StageResponse`, or non-refused/non-unreachable `StageConnect` — returns terminal `MUTATION_OUTCOME_UNKNOWN` (exit 5, zero retries). Dispatched mutations run detached from GraphQL cancellation with an absolute `min(requestTimeout, 30s)` response deadline.
  - **Token-file transactions**: 6-crash-point journaled `RenameExclusive` replacement/revocation with idempotent recovery and `expectedIdentity{dev, ino}` verification.

### 3.2 Google Analytics (`crates/plugins/google-analytics`)

- **Crate layout**:
  - `noko-plugin-ganalytics-core`: 11 error codes, 7 exit codes (`0, 2, 3, 4, 5, 6, 70`), `SecretValue` (`zeroize`, redacted `Display`/`Debug`/`Serialize`), 3 tiers (`reader < writer < admin`), 12 OAuth scopes / 13 requirements, 5 Google API services (`analyticsadmin.v1beta`, `analyticsadmin.v1alpha`, `analyticsdata.v1beta`, `analyticsdata.v1alpha`, `tagmanager.v2`), names-only `KnownTier` registry (110 writer mutations, 59 admin mutations, 8 admin queries), resource-name pattern validator (length `<= 1024`, segment `<= 128`, rejects `.`/`..`), strict GraphQL subset parser (`<= 64 KiB`, nesting `<= 16`, depth `<= 8`, `<= 10` query roots, `1` mutation root, strict variables), argument coercer/planner/executor/projector, hardened profile & token storage (`noko-fsafe` `PinStrict` + `RequireSingleLink` on all private read/replace/delete), per-path refresh mutex, SDK facade.
  - `noko-plugin-ganalytics-read`: 119 reader query capability definitions & GA/GTM shapes (depends only on `core`).
  - `noko-plugin-ganalytics-write`: 110 writer mutation definitions & input shapes (depends on `core`, `read`).
  - `noko-plugin-ganalytics-admin`: 8 admin queries + 59 admin delete/manage mutations (every delete carries `Confirm(targetPathArg)` verbatim echo requirement; depends on `core`, `read`, `write`).
  - `noko-plugin-ganalytics-cli`: Tier-free CLI parser (rejects all 19 forbidden flags), local GraphQL preflight (`PreparedGraphQL`) ahead of `noko-google-auth`, hosted runner.
- **Tier isolation matrix**:
  - `noko-google-analytics-reader` forbids `write`, `admin`.
  - `noko-google-analytics-writer` forbids `admin`.
  - `noko-google-analytics-admin` links all three (`296` cumulative root fields: 127 queries, 169 mutations).
- **Key behavioral invariants**:
  - **Normalized profile uniqueness (D21-03)**: Rejects both literal and env-normalized (`NormalizeEnvComponent`) profile ID collisions before any env lookup or file I/O.
  - **Host & redirect guard**: Production API hosts (`analyticsadmin.googleapis.com`, `analyticsdata.googleapis.com`, `tagmanager.googleapis.com`) isolated from OAuth hosts (`accounts.google.com`, `oauth2.googleapis.com`). Non-GET refuses ALL redirects (`RefuseRedirects`); GET allows same-host HTTPS allowlisted redirects only (`resend_body = false`).
  - **Write-retry, 401 refresh, and positive-evidence outcome classification (`D21-01`, `D21-03`)**:
    - **Empty non-GET retry-safe set**: Non-GET requests (`POST`, `PUT`, `PATCH`, `DELETE`) never automatically retry on any transport failure, `429`, or `5xx`.
    - **Single uncounted `401` refresh**: On a definitive HTTP `401` rejection, if `!didRefresh` and a refreshed credential is obtained, perform at most one re-send without consuming a retry attempt; a second `401` (`didRefresh == true`) fails terminally with `AUTHENTICATION_FAILED` (exit 3, `outcomeUnknown: false`).
    - **Response-completion-aware non-GET failure outcomes (fixing upstream `errormap.go:58` AND distinguishing HTTP status presence from completed response consumption)**: Because `Foundation.Httpx.classify` maps any present `status` (including `some 200`) to `Outcome.rejected`, `analyticsMapFailure` evaluates over three explicit inputs — `(dispatchOutcome : Foundation.Httpx.Outcome, httpStatus : Option Nat, responseState : ResponseCompletion)` where `ResponseCompletion` is `complete | incompleteSinkIO | incompleteCancelled | incompleteBodyIO`:
      1. *Proven pre-dispatch failure* (`httpStatus == None` AND `dispatchOutcome == NotDispatched`, covering pre-admission cancellation, positively observed pre-handoff DNS/connect/TLS failure with `everHandedOver == false`, or pre-send local validation/input-file failure before transport admission): `outcomeUnknown: false` (`TRANSPORT_FAILED` exit 5, or `FILE_OPERATION_FAILED` exit 6 for pre-send local I/O), zero resends.
      2. *Definitive non-2xx HTTP response* (`httpStatus == Some(s)` with `!(200..300).contains(&s)`): `400`/`401`(after refresh)/`403`/`404`/`409`/`422` -> `outcomeUnknown: false`, zero resends; `429` (`RATE_LIMITED`), `5xx` (`UPSTREAM_UNAVAILABLE`), and any unexpected non-2xx status -> `outcomeUnknown: true`, zero resends.
      3. *Possible or confirmed dispatch without a definitive completed result* — EITHER (a) `httpStatus == None` AND `dispatchOutcome != NotDispatched` (post-handoff transport failure, post-handoff cancellation, or unobserved dispatch), **OR** (b) `httpStatus == Some(s)` with `200 <= s < 300` AND `responseState != complete` (explicitly covering **HTTP `200`/2xx headers followed by response-sink `localIO` failure, body-read failure, or cancellation**): MUST set **`outcomeUnknown: true`** with recovery guidance (`"The request was not automatically retried. Confirm the current state in the Google Analytics or Tag Manager console before retrying."`) and **zero resends** (preserving error code `FILE_OPERATION_FAILED` exit 6 for `incompleteSinkIO` and `TRANSPORT_FAILED` exit 5 for `incompleteCancelled` / `incompleteBodyIO` / no-status transport failure).
    - **GET requests**: `outcomeUnknown` is always `false`; bounded retry (max 3 attempts, 30s elapsed cap, 0.5s base / 8s cap, 20% jitter) applies only to `429`, `5xx`, `timedOut`, and `connectivity`, plus the single uncounted `401` refresh.

### 3.3 Google Documents: Docs, Sheets, and Drive (`crates/plugins/google-documents`)

- **Crate layout**:
  - `noko-plugin-gdocs-core`: `DocProduct` (`Docs | Sheets | Drive`), `DocRole` (`Reader | Writer`), single least-privilege OAuth scope per `(product, role)` (`documents.readonly`/`documents`, `spreadsheets.readonly`/`spreadsheets`, `drive.readonly`/`drive.file`), 14 error codes & exits (`0, 2, 3, 4, 5`), names-only command/flag catalog (`FORBIDDEN_COMMAND` exit 2), 40 Docs & 69 Sheets `batchUpdate` discriminators, bounded JSON validator (nesting `<= 128`, nodes `<= 16384`), `RefuseRedirects` transport with `Dispatch` tracker, `noko-fsafe` `PinStrict` + `RequireSingleLink` token store with one-time legacy migration, inline-only SDK execution policy (timeout 30s clamped `0.01..=600s`, concurrency `1..=64`, queue `<= 256`, response cap 8 MiB clamped `1..=64 MiB`, deny-all default `FileAccessPolicy`, staged output publication with UUID v4 cleanup recovery).
  - `noko-plugin-gdocs-read`: Docs read (1), Sheets read (7, including read-side `POST` data-filter/metadata queries), Drive read (18, including `--page-all` 1..=100 default 10, bounded downloads & exports with `--max-bytes`/`--overwrite`).
  - `noko-plugin-gdocs-write`: Docs write (2), Sheets write (10), Drive write (19, including resumable uploads, exact-id confirmation, `STALE_REMOTE_STATE` precondition, `--acknowledge-broad-access`).
  - `noko-plugin-gdocs-cli`: Tier-free CLI parser, dry-run, `auth`, `config validate`, `doctor`, `noko-google-auth` integration.
- **Tier isolation matrix**:
  - `noko-google-{docs,sheet,drive}-reader` link `core`, `read`, `cli`; forbid `write`.
  - `noko-google-{docs,sheet,drive}-writer` link `core`, `write`, `cli`; forbid `read` (disjoint read/write binaries per upstream contract).
- **Key behavioral invariants**:
  - **Empty write retry-safe set**: Any post-dispatch transport error, deadline, or cancellation on a mutating op returns `OUTCOME_UNKNOWN` (exit 5).
  - **Drive resumable upload safety (`D21-05`)**: `256 KiB` chunks, `64 MiB` total cap, approved HTTPS upload hosts (`www.googleapis.com` or `upload.googleapis.com`, no port/userinfo/fragment), `RefuseRedirects`. Final `2xx` is accepted only when `end == total` (early `2xx` with `end < total` -> terminal `OUTCOME_UNKNOWN`, exit 5). For HTTP `308 Resume Incomplete` on an approved session:
    1. Any updated `Location` header MUST pass the approved HTTPS upload-host validator before continuing (invalid `Location` -> terminal `PROVIDER_ERROR`, exit 5, zero resend).
    2. Derive the **next uncommitted offset** (`next_offset`) from the `Range` header: an absent `Range` header is valid **only** when `offset == 0` (documented Google Drive zero-byte acknowledgement -> `next_offset = 0`; absent `Range` at `offset > 0` -> terminal `PROVIDER_ERROR`, zero resend); a present `Range` header MUST strictly match `bytes=0-<last_byte>` with `0 <= last_byte < total - 1`, yielding `next_offset = last_byte + 1` (malformed header or `last_byte >= total - 1` -> terminal `PROVIDER_ERROR`, zero resend).
    3. Validate `next_offset` against `[offset, end]`:
       - **Regression (`next_offset < offset`)** or **overshoot (`next_offset > end` or `next_offset >= total`)** -> terminal `PROVIDER_ERROR` (exit 5), zero resend.
       - **Forward progress (`offset < next_offset <= end`, `next_offset < total`)** -> advance `offset := next_offset`, reset `stalled_count := 0`, and send the next uncommitted chunk.
       - **Valid zero-progress continuation (`next_offset == offset`, e.g., absent `Range` at `offset == 0` or `Range: bytes=0-(offset-1)` at `offset > 0`)** -> if `stalled_count < 3`, increment `stalled_count := stalled_count + 1` and resend uncommitted bytes starting at `offset`; if `stalled_count >= 3`, fail terminally with `PROVIDER_ERROR` (exit 5), zero further resends.
    4. **Terminal no-resend cases**: HTTP `5xx`, any `3xx` other than `308`, early `2xx`, and any post-dispatch transport error, timeout, or cancellation return terminal `OUTCOME_UNKNOWN` (exit 5) with **zero chunk resends**. HTTP `4xx` returns terminal `PROVIDER_ERROR` (exit 5) with zero resends.

### 3.4 Google Calendar (`crates/plugins/google-calendar`)

- **Crate layout**:
  - `noko-plugin-gcal-core`: 12 error codes, 7 exit codes (`0..=6`), `CalendarMode` (`Reader | Writer`), TOML subset config (`[storage]`, `[write_retry]`, `[[credentials]]`, `[[accounts]]`, `[[calendars]]` alias; env overrides `GOOGLE_CALENDAR_GATEWAY_*` and legacy `CALENDAR_GATEWAY_*`), `noko-fsafe` `PinStrict` + `RequireSingleLink` token store + one-time migration, validators (event search, freeBusy, recurrence/reminders), Calendar v3 models/cursors, `WriteRetryPolicy`, GraphQL text scanner (single root field, no aliases/fragments/directives/variables/introspection).
  - `noko-plugin-gcal-read`: Read provider (`calendarList`, `events list/get`, typed `freeBusy`, read-level raw `calendarAPI`), read service, cache prune (`0700` confined to cache root).
  - `noko-plugin-gcal-write`: Write provider (event `create`/`update`/`delete` with UUID v4 conference request IDs, write-level raw `calendarAPI`), dry-run `MutationPreview`, `event create|update|delete` CLI handlers.
  - `noko-plugin-gcal-cli`: Shared CLI parser, bounded `fsafe` input loaders, hosted `noko-google-auth` runner.
- **Tier isolation matrix**:
  - `noko-google-calendar-reader` links `core`, `read`, `cli`; forbids `write`.
  - `noko-google-calendar-writer` links `core`, `read`, `write`, `cli`.
- **Key behavioral invariants**:
  - **Method-first raw `calendarAPI` classification (D21-06)**: Every non-`GET` method (`POST`, `PUT`, `PATCH`, `DELETE`) is unconditionally `TokenUseWrite` even if `access = "read"` or targeting `/freeBusy` or `*/watch`; `GET` is `TokenUseRead` for `"auto"`/`"read"` and `TokenUseWrite` for `"write"`. Reader mode rejects all write-level raw calls with `WRITE_DISABLED` (0 provider calls). Typed GraphQL `freeBusy` query remains reader-allowed with `calendar.freebusy` scope.
  - **Strictly disjoint positive-evidence write-retry classifier (`D21-01`, `D21-06`)**: Reads are single-shot. Mutations refuse redirects (`RefuseRedirects`) and evaluate strictly in precedence order:
    1. *Definitive HTTP response (`resp = Some(status)`)*: HTTP `429` or all-rate-limit `403` (`1..=16` entries, body `<= 64 KiB`) retries up to `MaxRetries` (`0..=5`, default `3`) iff `Retry-After <= 60s` (`> 60s` stops immediately); HTTP `5xx` -> terminal `MUTATION_OUTCOME_UNKNOWN` (exit 5, zero retries); other `3xx`/`4xx` -> terminal rejection (`401`/`403` auth, `404` `EVENT_NOT_FOUND`, `410` `SYNC_TOKEN_EXPIRED`, else `PROVIDER_API_ERROR` exit 6, zero retries).
    2. *Transport failure (`resp = None`) — Mandatory positive no-dispatch evidence*: Require `Foundation.Httpx.Failure.notDispatched == true` (`observerAttached == true`, `everHandedOver == false`, `preHandoffFailureObserved == true`, `bytesWritten == false`). Whenever `notDispatched == false` — including an unobserved DNS fallback labeled `CauseOther` (`observerAttached == false`) or any connection hand-over — return terminal `MUTATION_OUTCOME_UNKNOWN` (exit 5, zero retries).
    3. *Terminal cause precedence*: Even when `notDispatched == true`, `CauseTimeout`, `CauseCanceled`, and `CauseReset` at **ANY** stage (explicitly including `StageDNS` and `StageConnect`) return terminal `MUTATION_OUTCOME_UNKNOWN` (exit 5, zero retries).
    4. *Pre-connection allowlist (`calWriteRetry`)*: Only when `notDispatched == true` AND `cause ∉ {CauseTimeout, CauseCanceled, CauseReset}`, allow bounded retry up to `MaxRetries` strictly on `(StageDNS, {CauseNoSuchHost, CauseDNSTemporary, CauseNetworkUnreachable, CauseOther})` or `(StageConnect, {CauseConnectionRefused, CauseNetworkUnreachable})`. Every other `(stage, cause)` (including `StageNone`, `StageTLS`, `StageRequestWriting`, `StageRequestWritten`, `StageResponse`) returns terminal `MUTATION_OUTCOME_UNKNOWN` (exit 5, zero retries).

### 3.5 Google Marketing (`crates/plugins/google-marketing`)

- **Crate layout**:
  - `noko-plugin-gmarketing-core`: `MarketingMode` (`Reader | Writer | Deleter | Admin`), 8 error codes, `Product` enum (`GoogleAds | AdSense | AdMob | AnalyticsData | SearchConsole`), strict profile config (rejecting unknown keys, duplicate IDs, token-path == config-path collision, Google Ads developer-token check), `noko-fsafe` `PinStrict` + `RequireSingleLink` token store + per-path refresh lock, single-shot `RefuseRedirects` REST client (empty retry-safe set), full catalog descriptor table (implemented, planned, excluded rows including `trends.api`).
  - `noko-plugin-gmarketing-read`: Read-only clients for all 5 platforms — Google Ads v25 reads (`accessible-customers`, `search`, agency GAQL, keyword ideas), AdSense v2 & AdMob v1/v1beta report/list readers, Analytics Data v1beta (`metadata`, `runReport`, `checkCompatibility`), and Search Console Webmasters v3 & URL Inspection v1 (with strict single-object no-duplicate-key JSON scanner).
  - `noko-plugin-gmarketing-write`: Google Ads atomic `googleAds:mutate` Search campaign builder (`500,000,000` micros budget cap; `plan|validate|apply`) and AdMob native ad-unit `plan`-only builder (sharing only `core` value types; zero dependency on `read`).
  - `noko-plugin-gmarketing-remove`: Google Ads `{collection}:mutate` removal builder across 6 collections with customer-bound resource-name validation (`plan|validate|apply`).
  - `noko-plugin-gmarketing-admin`: Google Ads manager-link (`invite -> lookup -> accept`, `plan|validate|apply`) and `createCustomerClient` (`plan|apply`).
  - `noko-plugin-gmarketing-cli`: Shared flag parser (`--no-browser` only valueless flag), `catalog`, `auth login|status|logout` (`--product` forwarded to `noko-google-auth`), `TierHandler` trait.
- **Tier isolation matrix (strictly disjoint specialized binaries)**:
  - `noko-google-marketing-reader`: links `core`, `read`, `cli`; forbids `write`, `remove`, `admin`.
  - `noko-google-marketing-writer`: links `core`, `write`, `cli`; forbids `read`, `remove`, `admin`.
  - `noko-google-marketing-deleter`: links `core`, `remove`, `cli`; forbids `read`, `write`, `admin`.
  - `noko-google-marketing-admin`: links `core`, `admin`, `cli`; forbids `read`, `write`, `remove`.
- **Key behavioral invariants**:
  - **Plan / Validate / Apply gates**: `plan` issues zero network calls; `validate` sends `validateOnly: true`; `apply` requires exact confirmation flags (`--confirm-customer-id`, `--confirm-resource-name`, `--confirm-manager-customer-id`, `--confirm-client-customer-id`); `admob adunits create-native` supports `plan` only.
  - **Single-shot & non-repeating multi-step apply**: Empty retry-safe set across all REST/OAuth calls (`RefuseRedirects`); multi-step `manager-links link apply` never repeats an earlier completed step on failure of step 2 or 3.

### 3.6 Google Service (`crates/plugins/google-service`)

- **Crate layout**:
  - `noko-plugin-gservice-core`: 14 error codes & exit statuses (`0..=6`), recursive token/key redactor, strict lossless JSON value codec (rejecting duplicate keys, invalid numbers, lone surrogates, nesting `> 4096`), 31 resource/input validators (Service Usage, IAM, Projects, API Keys, Billing, Quotas, 17 OAuth scope aliases, 5 service aliases), shared call plumbing (`RefuseRedirects`, empty retry-safe set, multi-token `Scrubber`, read-only operation polling with injected `Clock` checking deadline before and after every sleep), service-account & external credential loaders (reusing `noko-google-auth`'s in-process `Rs256Signer` and `FileCredentialStore`/`Vault`).
  - `noko-plugin-gservice-read`: `services list|get`, `operations get`, `iam permissions test` (canonical `/v3/<project>:testIamPermissions` per D21-08), `api-keys list|get`, `billing accounts list|get`, `billing projects get`, `quotas limits|usage|overrides list`.
  - `noko-plugin-gservice-write`: `projects create` (forbidding `--billing-account`, directing to `noko-google-service-admin`), `services enable|disable|batch-enable`, `api-keys create|restrict|get-key-string`, `quotas overrides create|update`.
  - `noko-plugin-gservice-remove`: `projects delete|undelete`, `api-keys delete|undelete`, `quotas overrides delete`.
  - `noko-plugin-gservice-admin`: `billing projects link|unlink plan|apply` (HMAC-SHA-256 signed plan with `>= 32`-byte key, 60..3600s TTL, live billing fingerprint drift check, `noko-fsafe` `0700`/`0600` exclusive `consumed-<planId>` single-use replay store consumed strictly BEFORE `PUT /v1/<project>/billingInfo`).
  - `noko-plugin-gservice-cli`: Shared command frame, 5-step credential selection chain, `auth`/`oauth` command set, quota parser.
- **Tier isolation matrix**:
  - `noko-google-service-auth`: links `core`, `cli`; forbids `read`, `write`, `remove`, `admin`.
  - `noko-google-service-reader`: links `core`, `read`, `cli`; forbids `write`, `remove`, `admin`.
  - `noko-google-service-writer`: links `core`, `write`, `cli`; forbids `remove`, `admin`.
  - `noko-google-service-deleter`: links `core`, `remove`, `cli`; forbids `write`, `admin`.
  - `noko-google-service-admin`: links `core`, `read`, `admin`, `cli`; forbids `write`, `remove`.
- **Key behavioral invariants (including D21-08 fixes)**:
  - Single-attempt mutations (zero retry, `RefuseRedirects`), operation polling uses GET only with `sleep = min(interval, remaining)` and deadline check before and after sleep.
  - `APIKeysClient` maps `429`/`RESOURCE_EXHAUSTED` -> `RATE_LIMITED` and `5xx` -> `PROVIDER_ERROR` (fixing upstream catch-all `FAILED_PRECONDITION`).
  - `OAuthClient` maps `invalid_grant` + `error_subtype == "invalid_rapt"` -> `AUTH_REQUIRED` with `{ oauthError, oauthErrorSubtype, reauthenticationRequired: true, automaticRetry: false }` (fixing upstream F6).
  - Billing admin `apply` consumes the `consumed-<planId>` marker exclusively BEFORE issuing the upstream billing update and never consumes on any prior validation/signature/expiry/fingerprint failure.

### 3.7 Google Document OCR (`crates/plugins/google-document-ocr`)

- **Crate layout (compile-time tier-isolated)**:
  - `noko-plugin-gocr-core`: Embedded Google Document AI discovery JSON (`v1`: 42 methods, `v1beta3`: 48 methods; 90 methods total verified by SHA-256), `OcrCapability` classifier (`DELETE` or `*.batchDeleteDocuments` -> `Deleter`; `GET` or `*.listDocuments` -> `Reader`; else -> `Writer`), path-template expander & parameter validator (`locations/<x>` consistency with `--location`, host `documentai.googleapis.com` for `global` else `<location>-documentai.googleapis.com`), raw-JSON-preserving envelope, single-attempt `RefuseRedirects` transport, diagnostic sanitizer (`<= 1 MiB`, depth `<= 32`, 12 sensitive keys, live token/`Bearer`/PEM scrubbing), error/exit codes (`0..=6`). Zero write/delete execution helpers.
  - `noko-plugin-gocr-auth`: 5-source external credential selector (`ACCESS_TOKEN`, `TOKEN_STORE_JSON`, `TOKEN_STORE_PATH`, `SERVICE_ACCOUNT_JSON`, `SERVICE_ACCOUNT_PATH` with per-credential prefix shadowing and conflict error), `noko-fsafe` `PinStrict` + `RequireSingleLink` storage, service-account JWT provider (`exp = iat + 3600`, 60s margin) over `noko-google-auth`'s in-process `Rs256Signer`, interactive `auth login|logout|status|revoke` over `noko-google-auth`.
  - `noko-plugin-gocr-read`: Read-only method execution (`GET` / `*.listDocuments`), `AllPages` reader-only pagination (query-token & body-token, `<= 10_000` pages, initial page token rejected, repeated token error), and `WaitForOperation` read-only poller (`sleep = min(interval, remaining)`, per-request timeout `min(120s, remaining)`, operation name stability check). Depends ONLY on `core`, `auth`.
  - `noko-plugin-gocr-write`: Write method execution, `DocumentBody` textual `rawDocument` splice (refusing existing top-level `rawDocument`/`inlineDocument`/`gcsDocument`), `ProcessDocument`, and `CallAndWait` (submits once, then polls via `read::WaitForOperation`). Depends on `core`, `auth`, `read`; forbids `delete`.
  - `noko-plugin-gocr-delete`: `DELETE` and `*.batchDeleteDocuments` execution. Depends on `core`, `auth`, `read`; forbids `write` and is never linked by `read` or `write`.
  - `noko-plugin-gocr-cli`: Tier-free CLI parser (`methods`, `discovery`, `auth ...`, `reader|writer|deleter METHOD`), envelopes, hosted `noko-google-auth` runner, and `OcrTierDispatcher` trait. Imports NONE of `read`, `write`, `delete`.
- **Tier isolation matrix (enforced by `noko-archtest`, reconciled via `W3-AMEND-01` §8)**:
  - `noko-google-document-ocr-reader`: links `core`, `auth`, `read`, `cli`; **forbids `write`, `delete`** (pinned by `noko-plugin.toml` action `read` / `noko/google-document-ocr-read`).
  - `noko-google-document-ocr-writer`: links `core`, `auth`, `read`, `write`, `cli`; **forbids `delete`** (pinned by `noko-plugin.toml` action `write` / `noko/google-document-ocr-write`).
  - `noko-google-document-ocr-deleter`: links `core`, `auth`, `read`, `delete`, `cli`; **forbids `write`** (pinned by `noko-plugin.toml` action `delete` / `noko/google-document-ocr-delete`).
  - `noko-google-document-ocr`: full standalone CLI preserving `command.md` line 395 `reader|writer|deleter METHOD` CLI ergonomics (links `core`, `auth`, `read`, `write`, `delete`, `cli`); NEVER pinned by any restricted lower-tier plugin action.
- **D21-09 Remediation**: In-process RS256 signing (zero `openssl` subprocess, zero temp key files) AND explicit `outcomeUnknown: true` field on `writer`/`deleter` transport or `5xx` error envelopes so automated callers recognize uncertain mutation state.

---

## 4. Productivity Plugins Design Specifications

### 4.1 Notion (`crates/plugins/notion`)

- **Crate layout**:
  - `noko-plugin-notion-core`: `NotionRole` (`Reader | Writer`), full names-only catalog (10 queries, 13 mutations, `isDestructive` on `archivePage` and `deleteBlock`), `NotionVersion = "2026-03-11"`, `BaseURL = "https://api.notion.com/v1/"`, `MaxJSONBody = 500_000`, `MaxTransferBytes = 20 MiB`, `MaxInputBytes = 32 MiB`, `RefuseRedirects` transport with `noko-httpx` dispatch tracker (`DefaultMaxBodyBytes = 16 MiB`, cap `20 MiB`, `Retry-After` integer `0..=86400`), `SafeFilename` (D21-10 scalar check rejecting `/`, `\`, NUL, control bytes), `ImageContentType` magic-number verifier, `TrustedFileURL` HTTPS host/path allowlist, structured error diagnostics + single canonical `[notionDiagnostics ...]` suffix, `NotionFailureClassifier` (mirroring `riela`'s `NotionGatewayFailureClassifier` semantics with corrected `notDispatched`/`rejected`/`unknown` outcomes).
  - `noko-plugin-notion-read`: 10 read query request builders/resolvers, `DownloadBlockImage`, `DownloadBlockFile` (bytes metadata + `sha256` hex), `FindChildPage` (bounded 100 pages x 100 blocks scan).
  - `noko-plugin-notion-write`: 13 write mutation request builders/resolvers, `CreateFileUpload`/`SendFileUpload`, `CreateAttachmentUpload`/`SendAttachmentUpload` (verifying `file_upload` UUID & status), `EnsurePagePath` (1..=10 titles, each `<= 2000` chars, content on new leaf only), and **`PublishBlocks`** (`noko/notion-publish-blocks`: block type inference, `local_file` -> `file_upload` upload with graceful fallback paragraph when missing/disabled, UTF-16 `<= 2000`-unit `rich_text` splitting, 100-item batching, deferred nested children).
  - `noko-plugin-notion-cli`: Three front ends over one catalog — resource/command CLI (`{ok, data}`), `graphql` (`{data, errors, extensions}`), and hardened loopback `serve [--port 8787]` (`127.0.0.1` `tokio::net::TcpListener`, strict HTTP/1.1 `POST /graphql`, `Content-Length` required, `Transfer-Encoding` rejected, headers `<= 16 KiB`, duplicate headers rejected, `Host` must be `127.0.0.1:`/`localhost:`, `Origin` rejected `403`, optional bearer `NOTION_GATEWAY_SERVER_TOKEN` -> `401`, `Connection: close`, `Cache-Control: no-store`, max 16 connections, 120s timeout).
- **Tier isolation matrix**:
  - `noko-notion-reader` links `core`, `read`, `cli`; forbids `write`.
  - `noko-notion-writer` links `core`, `read`, `write`, `cli`.
- **Legacy Writer Workflow Dispatch (`publishPage` and `uploadLocalFile`, `D20`/`D21`)**:
  - Both canonical `noko/notion-write` and legacy version-1 `riela/notion-gateway-write` resolve via `noko-plugin.toml` to `(plugin_id = "notion", action = "write", executable = "noko-notion-writer")` (`noko/notion-publish-blocks` aliases the `publishPage` route on `noko-notion-writer`; `noko-notion-reader` never links `write` and denies both operations with `CAPABILITY_DENIED`).
  - Before generic GraphQL handling, `noko-notion-writer`'s workflow action adapter intercepts version-1 `config.operation == "uploadLocalFile"` and `config.operation == "publishPage"`. Both forbid mixing with `queryTemplate`, `variablesTemplate`, `selection`, `select`, `command`, or `argsTemplate` (`policy_blocked`, exit 2).
  - **Host-authorized file-root boundary across the subprocess seam (governs BOTH direct `uploadLocalFile` and nested `publishPage` uploads)**:
    - *Trusted root delivery while subprocess cwd stays `NOKO_PLUGIN_ROOT`*: `noko-plugin` (Layer 5) keeps subprocess working directory pinned to `NOKO_PLUGIN_ROOT` (plugin root cwd) and injects the host-authorized roots via reserved host-owned environment variables that workflow `addon.env`, `config`, and `arguments` can NEVER override: `NOKO_WORKFLOW_WORKING_DIR` (canonical absolute path of the workflow working directory), `NOKO_ARTIFACT_DIR` (`command.md` §6.2; canonical absolute path of the run's artifact root when configured), and optional `NOKO_PLUGIN_ALLOWED_READ_ROOTS` (additional canonical absolute read roots explicitly granted by the host/sandbox policy, e.g., `noko-sandbox --read-path` mounts; default empty `[]`). In standalone operator CLI invocations outside `noko-plugin`, the operator's `--working-dir` (or process cwd) and explicit CLI `--allow-read-root` flags supply the trusted roots.
    - *Authoritative root set*: `host_authorized_roots = {NOKO_WORKFLOW_WORKING_DIR} ∪ {NOKO_ARTIFACT_DIR (if set)} ∪ NOKO_PLUGIN_ALLOWED_READ_ROOTS`. In workflow-action mode, missing or non-absolute `NOKO_WORKFLOW_WORKING_DIR` fails closed (`policy_blocked`) — never falling back to `NOKO_PLUGIN_ROOT` cwd.
    - *Relative path resolution*: Every relative upload path (`arguments.path` in `uploadLocalFile`, or `local_file.path` in `publishPage`) resolves strictly against **`NOKO_WORKFLOW_WORKING_DIR`** (never against `NOKO_PLUGIN_ROOT` cwd).
    - *Constraining workflow-requested `config.localFileRoots` (never widening `host_authorized_roots`)*: When `config.localFileRoots` is omitted or empty, effective permitted roots equal `{NOKO_WORKFLOW_WORKING_DIR} ∪ {NOKO_ARTIFACT_DIR (if set)}`. When `config.localFileRoots` is supplied (validated array of non-empty paths, each resolved relative to `NOKO_WORKFLOW_WORKING_DIR` and canonicalized via `noko-fsafe`), **every** requested root MUST be contained within at least one directory in `host_authorized_roots` (`∀ r ∈ requested, ∃ h ∈ host_authorized_roots, canonical(r) ⊆ canonical(h)`), yielding effective permitted roots `{NOKO_WORKFLOW_WORKING_DIR} ∪ {NOKO_ARTIFACT_DIR (if set)} ∪ canonical(requested) ⊆ host_authorized_roots`. Any `config.localFileRoots` entry outside `host_authorized_roots` (or escaping via symlink) is rejected immediately (`policy_blocked`) before any local file read or provider upload — workflow config can never widen host-granted file access.
    - *Target file enforcement*: The resolved target path MUST lie strictly inside the effective authorized roots (verified via `noko-fsafe` symlink-resolved containment) and be a non-empty regular file `<= 20 MiB` (`20 * 1024 * 1024` bytes); out-of-root paths, escaping symlinks, directories, empty files, or files `> 20 MiB` fail closed (`policy_blocked`) with zero local read leakage and zero provider calls.
  - **`uploadLocalFile` contract**:
    - *Inputs*: Allowed `arguments` keys (all strings; unknown keys rejected): `path` (required non-empty), optional `filename` (default basename), `contentType` (default magic-number/extension detection), `kind` (`"image"` | `"file"`, default `"image"` iff `contentType` starts with `"image/"` else `"file"`; `"image"` requires `image/*`), and `caption`.
    - *File validation*: Enforces the host-authorized file-root boundary and `<= 20 MiB` non-empty regular-file check above before any network call.
    - *Execution & payload*: Invokes `createFileUpload`+`sendFileUpload` (`image`) or `createAttachmentUpload`+`sendAttachmentUpload` (`file`) and emits `{ status: "ok", addon, stepId, data: { uploadLocalFile: sentField }, requestId, replyText, block, notionGateway: { runtime: { mode: "subprocess", tier: "writer" }, requestId, fileUploadId, filename, contentType, sizeBytes, status, block } }` with `when: { success: true }`. (Internal wire namespace key `notionGateway` preserves existing workflow selectors; user-facing `replyText` omits `"gateway"`.)
  - **`publishPage` contract**:
    - *Inputs*: Rejects `markdown` and unknown keys; allowed `arguments` keys are `parentId`, `pageId`, `path` (array of non-empty title strings when `pageId` is absent), `title`, `children` (required JSON array of native Notion blocks), and `position`. Requires non-empty `pageId` (append mode) OR non-empty `parentId` + `title` (create mode). Config flags: `allowLocalFileAttachments` (default `false`; when `false`, `file` blocks with `local_file` are not uploaded and become fallback paragraphs recording `"local file attachments are disabled"`) and `localFileRoots` (constrained strictly to `host_authorized_roots` as above; an unauthorized `localFileRoots` entry fails `publishPage` with `policy_blocked` before any upload or page write).
    - *Local uploads, normalization, depth deferral & batching*: Collects unique `local_file` paths across `children` (including single-key untyped blocks, resolving relative paths against `NOKO_WORKFLOW_WORKING_DIR`); uploads up to **3 concurrently** under the identical host-authorized file-root + `<= 20 MiB` regular-file rules (deterministic sorted result order); replaces succeeded uploads with `file_upload` `{ id }` and failed/disabled uploads with fallback paragraphs recorded in `failedUploads`. Splits `rich_text` nodes exceeding **2,000 UTF-16 code units** and caps `rich_text` arrays at **100 items** (overflowing to sibling blocks without duplicating `children`). `notionBlockChunks` enforces all three simultaneous per-request caps: **`<= 100` top-level blocks**, **`<= 900` total nested blocks**, and **`<= 399,488` UTF-8 bytes** of compact JSON. `stripDeepNotionChildren` defers children at **depth >= 3**, `table` rows > 100, oversized `column` children, nested `column_list` (`childDepth >= 2`), nested `table` (`childDepth >= 3`), and subtrees exceeding `> 900` blocks or `> 399,488` bytes into a FIFO queue resolved via `createdBlockIDs` or `blockChildren(pageSize: 100)`.
    - *Success payload*: `{ status: "ok", addon, stepId, data: { publishPage: { pageId, url, parentId, uploadedFiles, failedUploads, appendRequests, blocks } }, requestId, replyText, notionGateway: { runtime: { mode: "subprocess", tier: "writer" } } }` (`url` is `""` in existing `pageId` mode).
    - *Non-retryable partial-write disposition*: Sets `non_idempotent_succeeded = true` immediately upon the first succeeded `createPage` or `appendBlocks` call. Any subsequent failure once `pageId` is known returns a structured incomplete error (`publishPage incomplete: <compact JSON carrying pageId, url, parentId, uploadedFiles, failedUploads, appendRequests, blocks, incomplete: true, error>`) with **`is_retryable = false`**, **`retry_after = None`**, and **`effect_outcome = Unknown`** whenever `non_idempotent_succeeded == true`, preventing automatic replay of partially published pages.
- **Cross-platform & D21-10 fixes**: Full macOS + Linux support; positive-evidence `noko-httpx` mutation outcomes (`notDispatched` vs `rejected` vs `unknown`); single non-duplicated `notionDiagnostics` suffix; scalar-level `SafeFilename` slash check; deterministically sorted unknown-argument reporting.

### 4.2 Wrike (`crates/plugins/wrike`)

- **Crate layout**:
  - `noko-plugin-wrike-core`: 11 error codes, 7 exit codes (`0, 2, 3, 4, 5, 6, 70`) with `highest_severity` lattice, `Secret` (`zeroize`, redacted `Display`/`Debug`), `WrikeValue` (safe checked `i64` coercion, fixing Swift trap on `1e30` per D21-11), `WrikeIdentifier`, declarative `Definition`/`Registry` (`reader < writer < admin`), 11 argument binding kinds (`Path`, `Query`, `QueryList`, `QueryJSON`, `BodyJSON`, `BodyForm`, `Scope`, `Page`, `FilePath`, `DestinationPath`, `Container`), `HostPolicy` (`www.wrike.com`, `app-eu.wrike.com`, `app-us2.wrike.com`, HTTPS port 443, `/api/v4`; D21-11 strict same-origin port check + non-GET `RefuseRedirects`), `RetryPolicy` (max 3 attempts, 0.5s base, 8s cap, 30s elapsed, deterministic 20% jitter, single uncounted `401` refresh), `noko-fsafe` `CreateExclusive` complete-or-absent file sink (D21-11 symlink refusal), hand-written GraphQL subset (`<= 64 KiB` chars, `<= 10` root fields, `<= 8` depth), SDL printer, executor/projector, SDK facade, and 5-env-var auth (`WRIKE_GATEWAY_{API_CLIENT_ID,API_CLIENT_SECRET,ACCESS_TOKEN,API_BASE_URL,OAUTH_CALLBACK_PORT}`) with `noko-kinko` record store (`WRIKE_GATEWAY_OAUTH_<FINGERPRINT>_<HOST>`, stdin-only, 15s timeout, 1 MiB output cap) and portable `tokio::net::TcpListener` loopback callback (`127.0.0.1`, resume-once guard).
  - `noko-plugin-wrike-read`: 33 query capability definitions across 14 resource domains (`accounts`, `attachments`, `comments`, `contacts`, `customfields`, `folders`, `groups`, `projects`, `spaces`, `tasks`, `timelogs`, `users`, `webhooks`, `workflows`) + typed read client.
  - `noko-plugin-wrike-write`: 27 create/update mutation definitions (`workhierarchy`, `collaboration`, `people`, attachment uploads) + typed write client (depends on `core`, `read`).
  - `noko-plugin-wrike-admin`: 9 delete mutation definitions with `DeletionConfirmation` (`responseIdentifier` / `validatedRequestIdentifierOnEmptyData`) + typed admin client (depends on `core`, `read`, `write`).
  - `noko-plugin-wrike-cli`: Argv parser (19 forbidden flags), `graphql query|query-file|schema|search|operation`, `auth oauth2|status|logout`, composition root (separating CLI vs facade `kinko` resolution).
- **Tier isolation matrix**:
  - `noko-wrike-reader` links `core`, `read`, `cli`; forbids `write`, `admin`.
  - `noko-wrike-writer` links `core`, `read`, `write`, `cli`; forbids `admin`.
  - `noko-wrike-admin` links `core`, `read`, `write`, `admin`, `cli` (`69` cumulative capabilities).
- **Specialist Tracker Interop (`D20`)**: `noko-specialist` (Layer 4) projects outbox tasks to Wrike via `noko-plugin` subprocess invocations of `noko-wrike-writer` (`createTask`/`updateTask` with `[noko-correlation:<eventId>]` / `[riela-correlation:<eventId>]`) and bounded 10-page read-only reconciliation via `noko-wrike-reader` (never promoting an uncertain write to delivered unless a complete traversal finds a unique correlation match).

### 4.3 YouTube (`crates/plugins/youtube`)

- **Crate layout**:
  - `noko-plugin-youtube-core`: 7 error kinds (`configuration`, `authentication`, `permissionDenied`, `quotaExceeded`, `rateLimited`, `notFound`, `provider`), JSON-line stderr error rendering (exit 1 on failure), `RefuseRedirects` transport with 64 MiB response cap (D21-12), Data API v3 resource models (`Subscription`, `Video`, `Channel`, `PlaylistItem`, `Caption`, `PrivacyStatus`), `YouTubeScope` (`youtube.readonly`, `youtube.force-ssl`), `noko-fsafe` `PinStrict` + `RequireSingleLink` token storage (`YOUTUBE_GATEWAY_AUTH_DIR` or `~/.config/youtube-gateway/tokens.json`, writing RFC 3339 ISO-8601 while reading legacy Apple Reference Date timestamps per D21-12), single-flight 60s-margin refresh, PKCE S256 loopback login (`noko-oauth`), credential precedence (`YOUTUBE_GATEWAY_ACCESS_TOKEN > YOUTUBE_GATEWAY_TOKEN_STORE_JSON > tokens.json`).
  - `noko-plugin-youtube-read`: Read operations (`subscriptions`, `videos` 1..=50 IDs, `channels`, `playlistItems`, `captions`) AND higher-order read-only workflow engine **`collect`** (`noko/youtube-collect`, 8 MiB payload budget, strict env allowlist `YOUTUBE_GATEWAY_ACCESS_TOKEN` and `YOUTUBE_GATEWAY_TOKEN_STORE_JSON` only). Zero dependency on `write`.
  - `noko-plugin-youtube-write`: Expected-channel pre-mutation guard (`channel_id` must match authenticated channel before upload and own the target video before privacy/caption updates), `InsertSubscription`, `DeleteSubscription`, `SetPrivacy`, `UploadVideo` (`8 MiB` chunks, `256 GiB` cap, `Location` strictly HTTPS on `www.googleapis.com` path `/upload/youtube/v3/videos`, title 1..=100 chars, description `<= 5000` bytes, zero retry on session creation or failed chunk), `InsertCaption` (`100 MiB` cap, name `<= 150` chars).
  - `noko-plugin-youtube-cli`: Tier-free CLI parser and command frame (`list`, `videos`, `channels`, `playlist-items`, `captions`, `collect`, `video-upload`, `video-privacy`, `caption-upload`, `insert`, `delete`, `auth login|status|refresh|logout`) parameterized by a `YouTubeTierDispatcher` trait; imports neither `read` nor `write` directly.
- **Tier isolation matrix (enforced by `noko-archtest`, reconciled via `W3-AMEND-01` §8)**:
  - `noko-youtube-reader`: links `core`, `read`, `cli`; **forbids `write`** (pinned by `noko-plugin.toml` actions `read` / `noko/youtube-read` / `riela/youtube-gateway-read` AND `collect` / `noko/youtube-collect` / `riela/youtube-collect`; rejects any write command before credential loading with zero write/upload code linked).
  - `noko-youtube`: full standalone CLI preserving `command.md` line 397 standalone capability inventory (links `core`, `read`, `write`, `cli`); pinned ONLY by `noko-plugin.toml` action `write` (`noko/youtube-write`).
- **Cross-platform & D21-12 fixes**: Full macOS + Linux build; 64 MiB response cap; strict `noko-fsafe` token-store hygiene; ISO-8601 output with legacy Reference-Date decode compatibility; decimal-only finite `--timeout` (`1..=600`); secret-only reason scrubbing (never suppressing safe provider reasons on public `client_id`).

---

## 5. Upstream Defect Remediation Ledger (`D21`)

All 12 defects below were identified in `riela` / `vemna` and are remediated by design in `noko` (never ported):

| ID | Plugin(s) | Upstream Defect | `noko` Remediation | Enforced By |
|---|---|---|---|---|
| `D21-01` | Gmail (and all mutating plugins) | Default HTTP/2 & keep-alive pooling can silently retry bodyless mutations (`REFUSED_STREAM` / stale connection reuse); loose `NotDispatched` on pooled connections; broad Gmail `StageDNS` retry branch omitted positive observer evidence and overlapped `CauseReset`. | Dedicated HTTP/1-only non-pooled (`pool_max_idle_per_host(0)`) mutation transport with `RefuseRedirects`, non-rewindable body, and mandatory `Foundation.Httpx.Failure.notDispatched == true` positive-evidence gate; strict terminal precedence excluding `Canceled`, `Timeout`, and `Reset` at EVERY stage including `StageDNS` (`MUTATION_OUTCOME_UNKNOWN`, zero retries). | `Foundation.Httpx`, `Plugins.Google.GmailTier` |
| `D21-02` | Gmail, Google Service, YouTube | Swift `\/` JSON slash-escaping, Apple Reference-Date token timestamps, and macOS Keychain (`KEYCHAIN`) assumptions. | Standard RFC 8259 sorted-key `serde_json` (`D15`/`D19`); ISO-8601 UTC writes with legacy Reference-Date read fallback where credentials exist; portable `noko-fsafe` `PinStrict` 0700/0600 file store on macOS & Linux. | Unit/compat tests, `noko-fsafe` |
| `D21-03` | Google Analytics | Distinct profile IDs normalizing to the same env key (`team-prod` vs `team_prod`) collided silently; incomplete `nlink == 1` checks on private token operations; `vemna` `errormap.go:58` dropped `outcomeUnknown` unconditionally for `FailureCancelled` and `FailureLocalIO` even after request hand-over or `200` headers followed by sink failure. | Reject literal and env-normalized profile ID collisions at config validation (`VALIDATION_ERROR`); enforce `OwnerCheck { require_single_link: true }` on all private credential read/replace/delete paths; drive non-GET `outcomeUnknown` from `(dispatchOutcome, httpStatus, responseState)` so no-status post-handoff failures AND `2xx` headers followed by response-sink `localIO`/body-read/cancel ALWAYS report `outcomeUnknown: true` with zero resends while preserving proven pre-dispatch `outcomeUnknown: false` and single uncounted `401` refresh. | `Plugins.Google.GoogleOAuthScope`, `Plugins.Google.DocsCalendarMutate`, `Foundation.Fsafe` |
| `D21-04` | Gmail, Google Analytics | `googleauth.Wrap` ran `gcloud print-access-token` before GraphQL syntax/tier/budget preflight, masking local errors behind `AUTH_REQUIRED` and reopening request files. | Local preflight (parse -> tier auth -> static budget -> immutable `PreparedGraphQL`) strictly precedes `noko-google-auth` bootstrap; files read once. | `Plugins.Google.GmailTier`, CLI preflight tests |
| `D21-05` | Google Documents (Drive) | Upstream `GatewayCLI.swift:605-609` blindly retried resumable upload chunks on `5xx`, unexpected `3xx`, or transport errors; `vemna` `resumable.go:93` rejected valid zero-progress `308` acknowledgements (`next == offset`). | Validate `308` strictly on the next uncommitted offset (`next_offset`): allow absent `Range` only at `offset == 0`, parse `bytes=0-<last>` (`next_offset = last + 1 < total`), reject regression (`< offset`) and overshoot (`> end` / `>= total`) with `PROVIDER_ERROR`, reset `stalled_count = 0` on forward progress, bound zero-progress continuation (`next_offset == offset`) to `<= 3` retries, and return terminal `OUTCOME_UNKNOWN` with zero resends on `5xx`, non-`308` `3xx`, early `2xx`, and post-dispatch failures. | `Plugins.Google.DocsCalendarMutate` |
| `D21-06` | Google Calendar | Early path-based raw `calendarAPI` classification risked write escalation; stage-only `writeretry.go:163-174` allowed retrying unobserved DNS fallback labels (`CauseOther`) without positive no-dispatch evidence and could misclassify `(StageDNS, CauseTimeout/CauseReset)`. | Method-first `RawAPITokenUse` (all non-`GET` unconditionally write-level; typed `freeBusy` separate); mandatory `Foundation.Httpx.Failure.notDispatched == true` positive-evidence precondition for transport retries plus strict terminal precedence excluding `Timeout`, `Canceled`, and `Reset` at EVERY stage including `StageDNS`. | `Plugins.Google.DocsCalendarMutate` |
| `D21-07` | Google Marketing, Google Documents | Deprecated alias binaries (`google-documents`, `google-marketing`), runtime-only tier gating, macOS-only browser launch. | Drop deprecated alias binaries (`D14`/`D15`); enforce structural multi-crate tier isolation (`noko-archtest`); portable `noko-oauth` browser opener (`open`/`xdg-open`). | `Plugins.Google.MarketingServicePolicy`, `noko-archtest` |
| `D21-08` | Google Service | Uncommitted `invalid_rapt` OAuth reauth mapping missing (F6); `APIKeysClient` catch-all mapped `429`/`5xx` to `FAILED_PRECONDITION`; IAM URL had stray `/:testIamPermissions`; `/usr/bin/openssl` subprocess + temp key file; quota poll skipped post-sleep deadline check; transport followed redirects. | Map `invalid_grant` + `invalid_rapt` to `AUTH_REQUIRED` (`automaticRetry: false`); map APIKeys `429` -> `RATE_LIMITED` and `5xx` -> `PROVIDER_ERROR`; canonical `/v3/<project>:testIamPermissions`; in-process `Rs256Signer` (`zeroize`); check deadline before & after poll sleep; `RefuseRedirects`. | `Plugins.Google.GoogleOAuthScope`, `Plugins.Google.MarketingServicePolicy` |
| `D21-09` | Google Document OCR | `/usr/bin/openssl` subprocess with temp key file; no `outcomeUnknown` marker on failed `writer`/`deleter` transport/5xx calls; runtime-only single-binary tier gating; unregistered live-test env var. | In-process `Rs256Signer` (`zeroize`, zero temp files); compile-time-isolated `noko-google-document-ocr-{reader,writer,deleter}` binaries alongside full standalone `noko-google-document-ocr` (`W3-AMEND-01`); attach `outcomeUnknown: true` on `writer`/`deleter` transport/`5xx` error envelopes (single-attempt, zero retry); standard `NOKO_TEST_LIVE_UNIT=google-document-ocr`. | `Plugins.Productivity.OcrYoutubePolicy`, `noko-archtest` |
| `D21-10` | Notion | Every transport failure reported as `unknown` even pre-dispatch; duplicate `[notionDiagnostics ...]` suffix on nested `ensurePagePath` rate limits; grapheme-level `SafeFilename` allowed `/` + combining mark; random unknown-arg naming; macOS-only. | `noko-httpx` positive-evidence `notDispatched`/`rejected`/`unknown` outcomes; single canonical `notionDiagnostics` suffix; scalar-level `SafeFilename` rejecting `/`, `\`, NUL, controls; sorted unknown-arg errors; preserved legacy `publishPage`/`uploadLocalFile` confined-root + partial-write non-retryable disposition; macOS + Linux support. | `Plugins.Productivity.NotionTier` |
| `D21-11` | Wrike | Whole floats outside `i64` (e.g., `1e30`) trapped/crashed Swift binary; file sink followed parent symlinks; same-host redirect ignored port and allowed `ResendBody`; macOS `NWListener`. | Checked numeric coercion returning `VALIDATION_ERROR`; `noko-fsafe` `CreateExclusive` symlink-refusing sink; exact `(https, host, 443)` redirect match + `RefuseRedirects` on non-GET; portable `tokio::net::TcpListener`. | `Plugins.Productivity.WrikeTier` |
| `D21-12` | YouTube | Unbounded HTTP response body; loose token-file permissions/symlink acceptance; Apple Reference-Date write format; hex-float `--timeout`; `client_id` substring hid safe provider `reason`; runtime-only read restriction; macOS-only. | 64 MiB bounded response reader; compile-time-isolated `noko-youtube-reader` binary (forbidding `write`, serving `read` and `collect`, `W3-AMEND-01`); `noko-fsafe` `PinStrict` 0700/0600 single-link storage; ISO-8601 writes (legacy Reference-Date read compatibility); decimal-only finite `--timeout` (`1..=600`); scrub only secret tokens/client_secret; macOS + Linux support. | `Plugins.Productivity.OcrYoutubePolicy`, `noko-archtest` |

---

## 6. Lean 4 Formal Specifications (`formal/NokoSpec/Plugins/`)

All 7 Lean 4 specification and proof modules below MUST compile cleanly under `cd formal && lake build` (`-DwarningAsError=true`, Lean 4.36.0, Lean core + `Std` only), contain **zero `sorry`** and **zero `admit`** (avoid naming any function `admit` so `\b(sorry|admit)\b` grep stays clean), use only standard Lean axioms, and prove substantive universal domain theorems.

### 6.1 Module Graph and Wiring

```text
formal/NokoSpec.lean                              (adds: import NokoSpec.Plugins)
formal/NokoSpec/Plugins.lean                      (imports Google, Productivity)
formal/NokoSpec/Plugins/Google.lean               (imports 4 Google modules)
formal/NokoSpec/Plugins/Google/
  ├── GmailTier.lean                              (reuses Common.WriteRetry, Foundation.Httpx)
  ├── GoogleOAuthScope.lean                       (reuses Common.GoogleTokenSource, Common.ListLemmas)
  ├── DocsCalendarMutate.lean                     (reuses Common.WriteRetry, Foundation.Httpx)
  └── MarketingServicePolicy.lean                 (reuses Common.AssocMap, Common.Rel)
formal/NokoSpec/Plugins/Productivity.lean         (imports 3 Productivity modules)
formal/NokoSpec/Plugins/Productivity/
  ├── NotionTier.lean                             (reuses Foundation.Httpx)
  ├── WrikeTier.lean                              (reuses Common.WriteRetry, Foundation.Httpx)
  └── OcrYoutubePolicy.lean                       (reuses Common.GoogleTokenSource, Common.WriteRetry)
```

### 6.2 Per-Module Models and Required Proved Theorems

1. **`NokoSpec.Plugins.Google.GmailTier`**:
   - **Model**: `GmailMode` (5 modes), `GmailOpKind` (6 kinds), `modeAllows`, `GmailCrate` reachability (`linkedCrates`), `preflightDecision` (syntax -> tier denial -> static budget `> 1000`), positive-evidence `writeFailedBeforeConnection (f : Foundation.Httpx.Failure) (cause : TransportCause)` (scoped to `f.status = none` and requiring `f.notDispatched = true`) & `mutationRetryDecision` branching disjointly on `f.status`: (a) definitive HTTP response (`f.status = some s`, independent of `f.notDispatched`) vs (b) no-response transport failure (`f.status = none`, gated on `f.notDispatched = true`), plus token-file transaction journal (`TxnPhase`, `TxnOp`, `recoverTxn`).
   - **Required Theorems**:
     - Compile-time tier isolation: `reader` never links `outbound`/`draft`/`send`/`mailbox`/`ingest`; `draft` never links `send`/`mailbox`/`ingest`; `threads` never links `outbound`/`draft`/`send`/`ingest`; `messageBox` never links `outbound`/`draft`/`send`/`mailbox`; `modeAllows` aligns strictly with linked crates.
     - Preflight precedence: whenever any root op is unauthorized for `mode`, `preflightDecision` returns `capabilityDenied` (exit 5) even when estimated provider requests `> 1000`; when all root ops are authorized and requests `> 1000`, it returns `resourceLimit` (exit 2).
     - Mutation retry positive-evidence & disjointness soundness: (a) *No-response transport branch (`f.status = none`)*: whenever `f.status = none` and `f.notDispatched = false` (including DNS fallback label with `observerAttached = false` or any `everHandedOver = true`), `mutationRetryDecision` returns `outcomeUnknown` (never `retry`); when `f.status = none`, `(StageDNS, CauseReset)`, `(StageDNS, CauseTimeout)`, `(StageDNS, CauseCanceled)` ALWAYS return `outcomeUnknown` even if `f.notDispatched = true`, and `StageTLS`+ returns `outcomeUnknown`; allowlisted pre-connection failures with `f.status = none` and `f.notDispatched = true` retry iff `attempt < maxRetries`. (b) *Disjoint HTTP response branch (`f.status = some s`, independent of `f.notDispatched`)*: HTTP `5xx` ALWAYS returns `outcomeUnknown` (zero retries); definitive `429` or qualifying all-rate-limit `403` with `Retry-After <= 60` retries iff `attempt < maxRetries` (and `Retry-After > 60` returns `stop`); other `3xx`/`4xx` return `stop`.
     - Journal recovery soundness & idempotence: `recoverTxn (recoverTxn s) = recoverTxn s`; replacement recovers exclusively to `{old, new}`; revocation recovers exclusively to `{old, absent}`.

2. **`NokoSpec.Plugins.Google.GoogleOAuthScope`**:
   - **Model**: `GoogleProduct` (10 products including YouTube), `GoogleRole`, `MarketingSubProduct`, `requiredScopes`, `hasWriteScope`, credential source selection (`ExternalSource`, per-profile shadowing, conflict rejection) composed with `NokoSpec.Common.GoogleTokenSource.{select, refreshDue}`, normalized profile uniqueness (`profilesUnique`), `gcloud` bootstrap policy (`bootstrapDecision`, `revokeRequiresConfirm`, `invalidRaptDecision`).
   - **Required Theorems**:
     - Least-privilege reader scope isolation: for every read-capable product (`gmail`, `docs`, `sheets`, `drive`, `calendar`, `analytics`, `youtube`), `requiredScopes p .reader none` never contains any write/send/modify/admin scope.
     - Marketing `--product` role gating: non-marketing products reject any `some sub`; `adsense`/`analyticsData`/`searchConsole` reject non-`reader` roles; `admob` rejects `deleter` and `admin`.
     - Credential mutual exclusion, shadowing, and expiry: conflicting external sources always return error; per-profile env group shadows product group; revoked legacy tokens are never selected (via `GoogleTokenSource.revoked_excluded`); expired tokens always satisfy `refreshDue = true`.
     - Profile collision rejection & `invalid_rapt` non-retry: colliding normalized profile keys are rejected; `invalid_rapt` yields `authRequired` with `automaticRetry = false`.

3. **`NokoSpec.Plugins.Google.DocsCalendarMutate`**:
   - **Model**:
     - Google Documents: `DocProduct`, `DocRole`, disjoint command authorization, empty non-GET retry-safe set, Drive resumable upload step `uploadChunkStep` validating the **next uncommitted offset** (`nextOffset`: absent `Range` permitted ONLY when `offset == 0`; present `Range` yields `nextOffset = lastByte + 1 < total`; regression `< offset` or overshoot `> end` / `>= total` -> `providerError`; forward progress resets `stalledCount = 0`; valid zero-progress `nextOffset == offset` allowed iff `stalledCount < 3`, incrementing `stalledCount`; `5xx`, non-`308` `3xx`, early `2xx`, and post-dispatch transport failures -> `outcomeUnknown` with `resend = false`).
     - Google Analytics: `AnalyticsTier` (`reader < writer < admin`), single uncounted `401` refresh guard (`didRefresh`), empty non-GET retry-safe set, response-completion-aware non-GET failure mapper (`analyticsMapFailure` over `dispatchOutcome : Foundation.Httpx.Outcome`, `httpStatus : Option Nat`, and `responseState : ResponseCompletion` (`complete | incompleteSinkIO | incompleteCancelled | incompleteBodyIO`)), delete `confirm` verbatim echo check.
     - Google Calendar: `CalendarMode`, method-first `rawApiTokenUse`, typed `freeBusy` carve-out, strictly disjoint positive-evidence write-retry classifier (`calWriteRetry` branching first on `f.status : Option Int`: (a) *definitive HTTP response branch* `f.status = some s` — independent of `f.notDispatched` — handling `429`/qualifying rate-limit `403` bounded retry within `Retry-After <= 60` and `attempt < maxRetries`, `5xx` -> `outcomeUnknown`, other `3xx`/`4xx` -> terminal `stop`; vs (b) *no-response transport failure branch* `f.status = none`, requiring `f.notDispatched = true` before evaluating the pre-connection `(Stage, Cause)` allowlist and excluding `CauseTimeout`, `CauseCanceled`, `CauseReset` at every stage).
   - **Required Theorems**:
     - Documents role disjointness & empty write retry: no non-meta command is allowed in both `reader` and `writer`; post-dispatch write failures always return `outcomeUnknown`.
     - Drive resumable upload safety (`D21-05`): `5xx`, non-`308` `3xx`, early `2xx` (`end < total`), and post-dispatch transport errors ALWAYS return `outcomeUnknown` with `resend = false`; absent `Range` at `offset = 0` or `nextOffset = offset` with `stalledCount < 3` consumes retry budget (`stalledCount + 1`) and resends; `stalledCount >= 3` returns `providerError` with `resend = false`; forward progress (`offset < nextOffset <= end`, `nextOffset < total`) advances `offset` and resets `stalledCount = 0`; regression (`nextOffset < offset`), overshoot (`nextOffset > end` or `nextOffset >= total`), absent `Range` at `offset > 0`, and off-host/non-HTTPS session URLs return `providerError` with `resend = false`.
     - Analytics response-completion uncertainty, 401 refresh & delete-confirm safety (`D21-03`): proven pre-dispatch cancellation (`httpStatus = none`, `dispatchOutcome = .notDispatched`) yields `outcomeUnknown = false` and zero resends; no-status post-handoff cancellation (`httpStatus = none`, `dispatchOutcome = .unknown`) yields `outcomeUnknown = true` and zero resends; **received `200`/2xx headers followed by `incompleteSinkIO`, `incompleteCancelled`, or `incompleteBodyIO`** (`httpStatus = some s`, `200 <= s < 300`, `responseState != .complete` — even though `Foundation.Httpx.classify` reports `.rejected` for `some 200`) ALWAYS yields `outcomeUnknown = true` and zero resends; definitive `401` with `didRefresh = false` permits single refresh & resend while second `401` (`didRefresh = true`) returns `authFailed` with `outcomeUnknown = false` and zero resends; non-GET `429`/`5xx` set `outcomeUnknown = true` with zero resends; delete requires `confirm == targetResource`.
     - Calendar method-first & positive-evidence disjoint retry (`D21-06`): every non-`GET` raw `calendarAPI` call yields `TokenUse.write` regardless of `access = read`; reader mode rejects all write-level raw calls; (a) *No-response transport branch (`f.status = none`)*: whenever `f.status = none` and `f.notDispatched = false` (explicitly including an unobserved DNS fallback `(StageDNS, CauseOther)` with `observerAttached = false`), `calWriteRetry` returns `outcomeUnknown` with zero retries; when `f.status = none`, `(StageDNS, CauseTimeout)`, `(StageDNS, CauseCanceled)`, and `(StageDNS, CauseReset)` ALWAYS return `outcomeUnknown` with zero retries even when `f.notDispatched = true`; allowlisted pre-connection failures with `f.status = none` and `f.notDispatched = true` remain retry-eligible iff `attempt < maxRetries` (and `StageTLS`+ returns `outcomeUnknown`); (b) *Disjoint HTTP response branch (`f.status = some s`, independent of `f.notDispatched`)*: definitive `429` or qualifying rate-limit `403` returns `retry` iff `Retry-After <= 60` and `attempt < maxRetries` (else `stop`), `5xx` ALWAYS returns `outcomeUnknown` with zero retries, and other `3xx`/`4xx` return `stop` with zero retries.

4. **`NokoSpec.Plugins.Google.MarketingServicePolicy`**:
   - **Model**:
     - Google Marketing: `MarketingTier` (4 tiers), disjoint linked crates, `MarketingAction` (`plan | validate | apply`), confirmation flags, `500_000_000` micros cap, multi-step `manager-links` state machine, `admob` plan-only rule.
     - Google Service: `ServiceTier` (5 tiers), disjoint command/crate matrix, Billing Admin signed plan & `Common.Rel.Table` replay store (`BillingPlan`, `applyBillingPlan`), quota override value validation (`>= -1`), operation poll timing (`pollNextSleep`, `canPoll`), fixed D21-08 `apiKeysErrorCode`.
   - **Required Theorems**:
     - Marketing tier isolation & apply gates: all 4 tiers forbid their excluded tier crates; `plan` executes 0 network requests; `validate` forces `validateOnly = true`; `apply` requires exact confirmation match and `micros <= 500_000_000`; multi-step link apply never repeats an earlier completed step.
     - Google Service tier disjointness: `auth` runs 0 API ops; `reader` runs 0 mutations; `writer` rejects delete/undelete and billing attachment; `deleter` rejects write/admin; `admin` rejects write/delete.
     - Billing Admin single-use replay & integrity: `applyBillingPlan` rejects tampered digest/signature, expired plan (`now >= expiresAt`), drifted fingerprint, or already-consumed `planId` without mutating the replay store or invoking upstream; after a successful apply, re-applying the same `planId` is unconditionally rejected (`alreadyConsumed`).
     - Polling deadline & APIKeys error fix: `pollNextSleep interval remaining <= remaining`; `now >= deadline` always yields `timeout` without polling; `apiKeysErrorCode 429 = .rateLimited` and `500 <= s < 600 -> apiKeysErrorCode s = .providerError`.

5. **`NokoSpec.Plugins.Productivity.NotionTier`**:
   - **Model**: `NotionRole` (`reader | writer`), `NotionOpKind` (query vs mutation, destructive flag, legacy `publishPage` / `uploadLocalFile`), `linkedCrates`, `classifyNotionFailure` composed with `Foundation.Httpx.Failure.outcome`, scalar-level `safeFilename`, `trustedFileUrl`, `validRetryAfter` (`0..=86400`), `validatePagePath` (`1..=10` titles, `<= 2000` chars, `<= 100` scan pages), `publishPage` chunking bounds (`<= 100` blocks, `<= 900` nested blocks, `<= 399_488` bytes), `checkConfinedUploadPath` (host-authorized roots `{workflowWorkingDir, artifactDir?, ...allowedReadRoots}`, workflow-requested `localFileRoots` subset-constrained to host-authorized roots, relative path resolution against `workflowWorkingDir` independent of `pluginCwd`, and `<= 20 MiB` bound shared identically by `uploadLocalFile` and `publishPage`), `publishPagePartialDisposition` (`nonIdempotentSucceeded`), and loopback HTTP/1.1 `POST /graphql` admission (`checkLoopbackRequest`).
   - **Required Theorems**:
     - Tier isolation: `reader` denies all mutations (including `publishPage` and `uploadLocalFile`) and never links `write` crate.
     - Mutation outcome & retry safety: any failure with `Httpx.Failure.outcome = .unknown` (or missing outcome on mutation) sets `retryable = false` and `outcome = .unknown`; mutation retries ONLY on `rejected` + `{429, 409, rate_limited, conflict_error}`.
     - `publishPage` partial-write & host-authorized confined-root safety: whenever `nonIdempotentSucceeded = true`, `publishPagePartialDisposition` forces `retryable = false`, `retryAfter = none`, and `outcome = .unknown` (zero automatic replay); relative paths resolve against `workflowWorkingDir` independently of `pluginCwd`; any workflow-requested `localFileRoots` entry outside `hostAuthorizedRoots` is denied (workflow config can never widen host-granted file access); any resolved target path outside effective authorized roots or `> 20 MiB` is denied with zero network calls across both `uploadLocalFile` and `publishPage`.
     - `safeFilename` scalar slash hygiene (D21-10): any filename containing `'/'`, `'\\'`, or NUL is rejected regardless of surrounding Unicode code points.
     - Loopback HTTP guard: any request with an `Origin` header is rejected `403`; non-loopback `Host` is rejected; `Transfer-Encoding` is rejected; bearer mismatch is rejected `401`.
     - `ensurePagePath` bounds: empty or `> 10` title lists are rejected; scan depth never exceeds `100` pages.

6. **`NokoSpec.Plugins.Productivity.WrikeTier`**:
   - **Model**: `WrikeTier` (`reader < writer < admin`), `tierIncludes`, capability authorization & `KnownTier` denial, structural crate DAG, GraphQL subset limits (`<= 65536` chars, `<= 10` roots, `<= 8` depth), exit-code severity lattice (`highestSeverity`), `wrikeRedirectDecision` (HTTPS + allowlisted host + port 443 + non-GET `RefuseRedirects`), single uncounted `401` refresh & mutation non-retry, specialist bounded 10-page reconciliation (`reconcileOutbox`).
   - **Required Theorems**:
     - Tier lattice & isolation: `tierIncludes` is a total order; `reader` denies `writer`/`admin`; `writer` denies `admin` deletes; lower-tier binaries never link higher-tier crates.
     - Redirect & host safety (D21-11): non-HTTPS, unlisted hosts, non-443 ports, and ALL non-GET redirects are refused; cross-host redirects strip `Authorization`.
     - Single `401` refresh & non-retry of mutations: `didRefresh = true` never retries on `401`; non-GET mutations never auto-retry.
     - Exit severity lattice: `highestSeverity` returns `0` on empty list and `>= e` for every element `e` in the list.
     - Specialist reconciliation soundness: truncated traversal, repeated cursor, or `matches != 1` never promotes an uncertain write to `delivered`.

7. **`NokoSpec.Plugins.Productivity.OcrYoutubePolicy`**:
   - **Model**:
     - OCR: `OcrExecutable` (`ocrReader | ocrWriter | ocrDeleter | ocrFull`), `OcrCrate` (`core | auth | read | write | delete | cli`), `ocrLinkedCrates`, `OcrMethodSpec` -> `OcrCapability` (`reader | writer | deleter`), path-template & `--location` validation, `canSpliceRawDocument` (refuses existing `rawDocument`/`inlineDocument`/`gcsDocument`), `ocrAllPagesStep` (`<= maxPages`, repeated token error, reader-only), `ocrPollStep` (`sleep = min(interval, remaining)`, deadline cutoff), `jwtClaimsValid` (`exp = iat + 3600`), single-attempt write outcome (`outcomeUnknown = true` on `writer`/`deleter` transport/`5xx` failure per D21-09).
     - YouTube: `YouTubeExecutable` (`youtubeReader | youtubeFull`), `YouTubeCrate` (`core | read | write | cli`), `youtubeLinkedCrates`, `YouTubeAction` (`read | collect | write` -> pinned executable), `YouTubeScope` (`readonly | forceSsl`), `YouTubeOpKind`, `channelGuard` (authenticated channel == target channel), `validUploadSessionUrl` (HTTPS `www.googleapis.com` `/upload/youtube/v3/videos`), upload bounds (`256 GiB` video, `100 MiB` caption, title `1..=100`, desc `<= 5000`, caption name `<= 150`), credential precedence (`accessToken > tokenStoreJson > savedFile`).
   - **Required Theorems**:
     - OCR compile-time tier reachability & capability partition: `ocrReader` NEVER links `write` or `delete`; `ocrWriter` NEVER links `delete`; `ocrDeleter` NEVER links `write`; `DELETE` and `batchDeleteDocuments` ALWAYS classify as `deleter` (never `reader` or `writer`); `clientAllows` enforces exact capability match.
     - OCR splice, pagination, polling, JWT, and write safety: `canSpliceRawDocument` rejects bodies containing any of the 3 conflicting keys; `ocrAllPagesStep` rejects non-reader and repeated tokens and never exceeds `maxPages`; `ocrPollStep` never polls at/past `deadline` and bounds `sleep <= remaining`; valid JWT claims satisfy `exp = iat + 3600`; `writer`/`deleter` transport or `5xx` errors never retry and always set `outcomeUnknown = true`.
     - YouTube compile-time tier reachability, scope, channel guard, and upload safety: both `read` and `collect` actions resolve strictly to `youtubeReader`, and `youtubeReader` NEVER links `write`; `readonly` scope never permits writes; `channelGuard` blocks any mutation when authenticated channel != target channel; off-host or non-HTTPS upload session URLs are rejected; failed upload chunks never auto-retry.

---

## 7. Implementation Plan Partitioning (Phase 3 Rust Plans + Wave 3 Lean Child Plans)

To keep every plan concise (`< 400` lines per `impl-plans/README.md`) and every child execution small and focused (1-2 Lean modules or 1-2 Rust plugin plans per child):

### 7.1 Five Phase 3 Rust Implementation Plans (`Status: Planning (Gated by D17 & D21)`)

| Plan File (`impl-plans/active/`) | Covered Plugins & Binaries | Lean Spec Reference |
|---|---|---|
| `p3-plugin-gmail.md` | `crates/plugins/gmail` (5 binaries + `collect`/`digest` actions + `noko-plugin.toml`) | `Plugins.Google.{GmailTier,GoogleOAuthScope}` |
| `p3-plugin-ganalytics-gdocs-gcal.md` | `crates/plugins/{google-analytics,google-documents,google-calendar}` (11 binaries + 3 `noko-plugin.toml`) | `Plugins.Google.{GoogleOAuthScope,DocsCalendarMutate}` |
| `p3-plugin-gmarketing-gservice.md` | `crates/plugins/{google-marketing,google-service}` (9 binaries + 2 `noko-plugin.toml`) | `Plugins.Google.{GoogleOAuthScope,MarketingServicePolicy}` |
| `p3-plugin-ocr-youtube.md` | `crates/plugins/{google-document-ocr,youtube}` (6 binaries: 4 OCR + 2 YouTube + `collect` action + 2 `noko-plugin.toml`; see `W3-AMEND-01`) | `Plugins.Google.GoogleOAuthScope`, `Plugins.Productivity.OcrYoutubePolicy` |
| `p3-plugin-notion-wrike.md` | `crates/plugins/{notion,wrike}` (5 binaries + `publishPage`/`uploadLocalFile`/`publish-blocks` & specialist tracker actions + 2 `noko-plugin.toml`) | `Plugins.Productivity.{NotionTier,WrikeTier}` |

### 7.2 Four Wave 3 Lean 4 Child Plans (`Status: Ready (Wave 3 Lean 4 Executable)`)

| Child Plan (`impl-plans/active/`) | Deliverables | Parallelizable |
|---|---|---|
| `w3-lean-google-gmail-oauth.md` | `formal/NokoSpec/Plugins/Google/GmailTier.lean`, `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean` | Yes |
| `w3-lean-google-docs-cal-mkt-svc.md` | `formal/NokoSpec/Plugins/Google/DocsCalendarMutate.lean`, `formal/NokoSpec/Plugins/Google/MarketingServicePolicy.lean` | Yes |
| `w3-lean-productivity-notion-wrike.md` | `formal/NokoSpec/Plugins/Productivity/NotionTier.lean`, `formal/NokoSpec/Plugins/Productivity/WrikeTier.lean` | Yes |
| `w3-lean-productivity-ocr-yt-hubs.md` | `formal/NokoSpec/Plugins/Productivity/OcrYoutubePolicy.lean`, `Plugins/Google.lean`, `Plugins/Productivity.lean`, `Plugins.lean`, `NokoSpec.lean` | Depends on the 3 plans above for hub wiring |

---

## 8. Inline Clarifications and Resolved Dispositions

Per Wave 3 constraints, all historical upstream clarifications and baseline-reconciliation items are recorded inline here under binding decisions `D12`-`D21` (no external Q&A files required):

1. **Standard `serde_json` vs Swift `\/` slash-escaping (`Q-RUN09-01`)**: Resolved under `D15`/`D19` — `noko` uses standard RFC 8259 sorted-key `serde_json` (no `\/` escaping). Existing Swift Gmail persistent token files with Swift-hashed `clientFingerprint` perform a one-time `auth login`.
2. **Portable file credential vault vs macOS Keychain (`Q-RUN09-02`, `google-service`)**: Resolved under `D15`/`D19` — `KEYCHAIN` is excluded; `persistenceBackend` reports `"FILE"` or `"CUSTOM"` on both macOS and Linux using `noko-fsafe` `PinStrict` 0700/0600 storage.
3. **Cross-platform Linux support for Notion, YouTube, and browser OAuth (`Q-RUN10-03`, `Q-RUN11-03`, `p3-notion`, `p3-youtube`)**: Resolved under `D15`/`D19` — all 10 plugins build and run natively on macOS and Linux (`darwin-arm64`, `darwin-x64`, `linux-arm64`, `linux-x64`) using `noko-fsafe`, `tokio`, and `noko-oauth`'s portable system opener (`open` on macOS, `xdg-open` on Linux).
4. **Live-test gating (`Q-RUN09-03`, `OCRZ-03`)**: Resolved under `D14` — all live integration tests are off by default and gated exclusively on `NOKO_TEST_LIVE_UNIT` (`1`, `all`, or `<plugin-slug>`), executed only through `kinko exec`.
5. **No cross-plugin Layer 3 dependencies**: `gmail`, `google-document-ocr`, and `google-service` share `FileCredentialStore`, `OAuthCredentialVault`, `LoopbackAuthorizer`, `OAuthClient`, and `Rs256Signer` via Layer 1 `noko-google-auth` rather than importing each other, keeping every plugin under `crates/plugins/*` independently loosely coupled (`D20`).
6. **Workflow-level higher-order add-ons (`riela/gmail-collect`, `riela/gmail-digest`, `riela/youtube-collect`, `riela/notion-gateway-write` `publishPage`/`uploadLocalFile`, `SpecialistWrikeGatewayAdapter`)**: Preserved at 100% capability parity as pinned actions on their respective official plugin manifests (`crates/plugins/{gmail,youtube,notion,wrike}/noko-plugin.toml`), keeping Layer 4/5 completely decoupled from Layer 3 (`D20`).
7. **Protected-Baseline Reconciliation & Narrow Owner Scope Amendment (`W3-AMEND-01`)**:
   - *Conflict*: Protected Wave 1 files `architecture.md` (lines 181, 183, 294, 405) and `command.md` (lines 375, 378, 379, 395, 397) list single binaries `noko-google-document-ocr` and `noko-youtube` (55 workspace binaries / 54 formulas), whereas Wave 3 compile-time tier isolation (`D19`/`D20`) requires that OCR read exclude write/delete code, OCR write exclude delete code, OCR delete exclude write code, and YouTube read/collect exclude write code.
   - *Design resolution*: Sections 1.4, 3.7, 4.3, and 6.2 define compile-time-isolated executables `noko-google-document-ocr-{reader,writer,deleter}` and `noko-youtube-reader` pinned by restricted plugin actions while retaining the full standalone CLIs `noko-google-document-ocr` and `noko-youtube` (bringing Wave 3 totals to **36 binaries / 36 formulas** across the same **10 archive units**, and workspace totals to **59 binaries / 58 formulas / 1 cask** across the same **24 archive units**).
   - *Narrow scope amendment requested (post-Wave 3 baseline reconciliation, before Phase 3/9 `units.toml` activation)*: Authorize updating only the `google-document-ocr` and `youtube` rows plus summary totals in `design-docs/specs/architecture.md`, `design-docs/specs/command.md`, and `packaging/homebrew/units.toml` (leaving Wave 3 protected files strictly untouched in this wave).
8. **Fail-Closed Lean 4 Verification Gate (`D17`, `D21`)**: Wave 3 Lean completion MUST verify ALL four checks below — missing files, missing hub/root imports, proof placeholders, or scanner errors (`grep` exit `>= 2`) MUST all fail closed (accepting ONLY `grep` exit status `1`, while keeping Wave 1 read-only `NokoSpec/Foundation/Routine.lean`'s existing `def admit` allowance):
   ```bash
   cd formal && \
   for f in \
     NokoSpec.lean \
     NokoSpec/Plugins.lean \
     NokoSpec/Plugins/Google.lean \
     NokoSpec/Plugins/Productivity.lean \
     NokoSpec/Plugins/Google/GmailTier.lean \
     NokoSpec/Plugins/Google/GoogleOAuthScope.lean \
     NokoSpec/Plugins/Google/DocsCalendarMutate.lean \
     NokoSpec/Plugins/Google/MarketingServicePolicy.lean \
     NokoSpec/Plugins/Productivity/NotionTier.lean \
     NokoSpec/Plugins/Productivity/WrikeTier.lean \
     NokoSpec/Plugins/Productivity/OcrYoutubePolicy.lean; do
     test -f "$f" || { echo "MISSING: $f" >&2; exit 1; }
   done && \
   grep -qE '^import NokoSpec\.Plugins$' NokoSpec.lean && \
   grep -qE '^import NokoSpec\.Plugins\.Google$' NokoSpec/Plugins.lean && \
   grep -qE '^import NokoSpec\.Plugins\.Productivity$' NokoSpec/Plugins.lean && \
   grep -qE '^import NokoSpec\.Plugins\.Google\.GmailTier$' NokoSpec/Plugins/Google.lean && \
   grep -qE '^import NokoSpec\.Plugins\.Google\.GoogleOAuthScope$' NokoSpec/Plugins/Google.lean && \
   grep -qE '^import NokoSpec\.Plugins\.Google\.DocsCalendarMutate$' NokoSpec/Plugins/Google.lean && \
   grep -qE '^import NokoSpec\.Plugins\.Google\.MarketingServicePolicy$' NokoSpec/Plugins/Google.lean && \
   grep -qE '^import NokoSpec\.Plugins\.Productivity\.NotionTier$' NokoSpec/Plugins/Productivity.lean && \
   grep -qE '^import NokoSpec\.Plugins\.Productivity\.WrikeTier$' NokoSpec/Plugins/Productivity.lean && \
   grep -qE '^import NokoSpec\.Plugins\.Productivity\.OcrYoutubePolicy$' NokoSpec/Plugins/Productivity.lean && \
   lake build && \
   (grep -rnE '\bsorry\b' NokoSpec NokoSpec.lean; s=$?; test "$s" -eq 1) && \
   (grep -rnE '\b(sorry|admit)\b' NokoSpec/Plugins NokoSpec/Plugins.lean NokoSpec.lean; s=$?; test "$s" -eq 1)
   ```

---

## 9. References

- [decisions.md](decisions.md) — Binding owner decisions `D1`-`D21`
- [architecture.md](architecture.md) — Cargo workspace layout, Layer 3 official plugins, `noko-plugin`, `noko-archtest`
- [command.md](command.md) — `noko plugin` CLI, workflow ID resolution, standalone binaries & Homebrew units
- [dependencies.md](dependencies.md) — Rust crate selections and compile-time isolation rules
- [design-lean-verification.md](design-lean-verification.md) — Lean 4.36.0 build policy and proof hygiene
