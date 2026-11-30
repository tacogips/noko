# Phase 6 HTTP and GraphQL Server Implementation Plan

**Status**: In Progress

**Design Reference**: `design-docs/specs/design-server-cli-bots-ask.md` §§2, 7.2, 9, 11; `design-docs/specs/decisions.md` D1–D21  
**Created / Last Updated**: 2026-11-28 / 2026-11-30

Implement executable HTTP and GraphQL surfaces plus telemetry and hooks. Pairing commit protocol and remote consumer identity verification belong to `p7-bots-pairing.md`; plugin lifecycle belongs to `p6-plugin-host-catalog.md`. This plan specifies the server-side seams. No production Rust is authored in this planning phase.

| Task | Deliverable | Depends on | Status |
|---|---|---|---|
| S1 | GraphQL schema, profiles, scope preflight | domain provider contracts, pairing ScopePolicy | IN_PROGRESS |
| S2 | HTTP routing, security, assets and listener | S1, fsafe | IN_PROGRESS |
| S3 | Key store and passkeys | fsafe, flock, pairing activation contract | IN_PROGRESS |
| S4 | Worker and admission controller | distributed controller | IN_PROGRESS |
| S5 | Telemetry and hook adapters | httpx, redact | IN_PROGRESS |
| S6 | Integration and security tests | S1–S5 | IN_PROGRESS |

## Modules and interface targets

Paths are relative to `crates/`; grouped modules are implementation boundaries. Existing domain IDs, error types and async trait conventions are resolved during implementation.

```text
noko-graphql/src/{lib,schema,profiles,authorization,preflight,providers}.rs
noko-server/src/{lib,listener,routes,security,assets,api_keys,passkeys,worker,admission}.rs
noko-telemetry/src/{lib,export,propagation,writer}.rs
noko-hook/src/{lib,vendor,events,capture}.rs
```

```rust
pub enum HostSurfaceProfile { ServeMachine, ServeBrowser, CliLibrary, NokoApp }
pub enum RootKind { Query, Mutation }
pub enum Scope { Read, Operate, Admin }
pub trait ScopePolicy: Send + Sync {
    fn required_scope(&self, root: RootKind, field: &str) -> Option<Scope>;
}
pub trait GraphqlProviders: Send + Sync { fn profile(&self) -> HostSurfaceProfile; }
pub struct GraphqlPreflight { pub raw_body_bytes: usize, pub operation_name: Option<String> }
pub fn validate_document(input: &GraphqlPreflight, document: &str, scope: Scope, policy: &dyn ScopePolicy) -> Result<(), GraphqlError>;
pub struct ConnectionLimits { pub max_connections: usize, pub request_read_timeout: Duration }
pub enum Principal { Plugin(PluginContext), Client(ClientContext), Browser(BrowserContext), Anonymous(Scope) }
pub enum Purpose { Client, Worker }
pub enum GrantActivation { Provisional, Active, Revoked }
pub struct ApiKeyRecord { pub digest: String, pub purpose: Purpose, pub scope: Scope, pub activation: GrantActivation, pub revoked_at: Option<Timestamp>, pub expires_at: Option<Timestamp> }
pub trait ApiKeyStore: Send + Sync {
    async fn verify(&self, token: &str, purpose: Purpose, now: Timestamp) -> Result<Option<ApiKeyRecord>, AuthError>;
    async fn touch(&self, id: &str, now: Timestamp) -> Result<(), AuthError>;
}
pub trait PluginInvocationRegistry: Send + Sync { async fn authenticate(&self, token: &str) -> Result<PluginContext, AuthError>; }
pub trait PasskeyService: Send + Sync { async fn is_authenticated(&self, session: &str) -> Result<bool, AuthError>; }
pub enum WorkerOperation { Register, Claim, Renew, Events, Complete, Stopped }
pub trait WorkerRouter: Send + Sync { async fn dispatch(&self, op: WorkerOperation, request: WorkerRequest) -> Result<WorkerResponse, WorkerError>; }
pub enum HookVendor { Codex, Claude, Cursor, Gemini }
pub trait Telemetry: Send + Sync { fn record(&self, event: TelemetryRecord); }
pub struct HookCapture { pub vendor: HookVendor, pub event: String, pub payload: serde_json::Value }
```

## S1: executable inventory and profiles

Use one `async-graphql::Schema<QueryRoot, MutationRoot, EmptySubscription>` backed by injected domain providers. The full union has 32 query and 66 mutation roots; mounted profiles are subsets. Each listed field has an executable resolver and the precise domain behavior below.

| Domain Module | Executable Queries (32) | Executable Mutations (66) | Required Scope (`§7.2`) & Key Behavioral Contracts |
|---------------|-------------------------|---------------------------|----------------------------------------------------|
| Workflow Registry (2 Q / 6 M) | `workflows`, `workflow` | `registerMutableWorkflow`, `updateMutableWorkflow`, `deleteMutableWorkflow`, `activateWorkflow`, `deactivateWorkflow`, `consolidateWorkflows` | Queries: `Read`; Mutations: `Operate`. Validates nesting/byte policy; enforces `expectedDefinitionRevision` when updating `definition` (disallowed with `bundle`); retains `$rielaRetain` handle resolution for authoring principal. |
| Workflow Execution & Session Control (1 Q / 5 M) | `workflowExecution` | `executeWorkflow` (10 input keys including optional trimmed non-empty `botId`, plus D18 `stallRecovery` overrides), `rerunSession`, `resumeSession`, `stopSession`, `continueSession` | Query: `Read`; Mutations: `Operate`. Typed `Rejection { code, message }` surfaces domain codes (e.g., `bot_paused`, `SESSION_NOT_RUNNING`) rather than generic failure strings. |
| Workflow Definition & History (3 Q / 7 M) | `workflowDefinitionHistory`, `workflowDefinition`, `workflowDefinitionDiff` | `updateWorkflowDefinition`, `updateWorkflowDefinitionPrompt`, `restoreWorkflowDefinition`, `undoWorkflowDefinition`, `redoWorkflowDefinition`, `importWorkflowDefinition`, `exportWorkflowDefinition` | Queries: `Read`; Mutations: `Operate`. Optimistic concurrency via `expectedRevision` / `expectedVersion`; typed integer `limit` (`U-P6-09`). |
| Routine (2 Q / 5 M) | `routines`, `routine` | `createRoutine` (with optional `botId`), `completeRoutine`, `setRoutineStatus`, `setRoutineOverlapPolicy`, `deleteRoutine` | Queries: `Read`; Mutations: `Operate`. Optional machine-transport gate: unauthenticated -> `UNAUTHENTICATED`; non-`createRoutine` root -> `ROUTINE_UNAVAILABLE`; caller-supplied `eventRoot`/`routineStoreRoot` -> `INVALID_ROUTINE` ("Remote routines use server-managed stores"). |
| Task Handover (2 Q / 5 M) | `taskHandover`, `tasksAwaitingHandover` | `requestTaskHandover`, `answerTask`, `takeoverTask`, `heartbeatAttempt`, `reportAttempt` (4 MiB decoded payload cap) | Queries: `Read`; Mutations: `Operate`. Normalizes handover errors to `not_found \| invalid_input \| conflict \| unauthorized \| internal`. |
| Console (3 Q / 0 M) | `consoleInstances`, `consoleInstance`, `opsOverview` | — | Queries: `Read` (mounted only on `serve browser` and `noko-app` profiles). |
| Configuration (1 Q / 10 M) | `configuration` | `updateAssistantConfiguration`, `updateAppearanceConfiguration`, `updateHTTPServerConfiguration`, `createProfileConfiguration`, `removeProfileConfiguration`, `switchProfileConfiguration`, `addWorkflowDirectoryConfiguration`, `updateWorkflowStorageConfiguration`, `updateWorkflowInstanceConfiguration`, `registerEventSourceConfiguration` (exported as `config_mutation_fields()`) | Query: `Read`; all 10 Mutations: `Admin` (mounted only on `serve browser` and `noko-app` profiles; zero `kaiba` / `note` fields). |
| Bots, Activity, Memory, Jobs, Catalog, Pairing & Remotes (13 Q / 19 M) | `bots`, `bot`, `botActivity`, `botMemory`, `botMemoryHistory`, `botMemoryDiff`, `botJobHistory`, `botSuggestions`, `modelCatalog`, `providers`, `provider`, `pairingGrants`, `remotes` | `createBot`, `updateBot`, `setBotPaused`, `removeBot`, `setBotListState`, `answerBotRequest`, `updateBotMemory`, `undoBotMemoryChange`, `captureBotFeedback`, `runBotJob`, `decideBotSuggestion`, `refreshProviders`, `saveProviderInstance`, `removeProviderInstance`, `mintPairingCode`, `revokePairingGrant`, `addRemote`, `removeRemote`, `useRemote` | `pairingGrants` & `remotes`: `Admin`; other 11 Queries: `Read`. `removeBot`, `saveProviderInstance`, `removeProviderInstance`, `mintPairingCode`, `revokePairingGrant`, `addRemote`, `removeRemote`, `useRemote` (8): `Admin`; other 11 Mutations: `Operate`. `botActivity` clamps `afterSequence = max(0, v)`, `limit ∈ [1, 500]` (default 200), `waitMs ∈ [0, 25_000]`. |
| Ask (3 Q / 6 M) | `askConversations`, `askConversation`, `askActivity` | `startAsk`, `sendAskMessage`, `cancelAsk`, `confirmAskAction`, `dismissAskAction`, `removeAskConversation` | Queries: `Read`; Mutations: `Operate` (and `confirmAskAction` additionally checks `caller_scope.allows(required_scope(action.kind))` per `U-P7-09`). `askActivity` shares `botActivity` clamps. |
| Plugins (`D20`, 2 Q / 3 M) | `plugins`, `plugin` | `enablePlugin`, `disablePlugin`, `runPluginAction` | Queries: `Read`; `runPluginAction`: `Operate`; `enablePlugin`, `disablePlugin`: `Admin`. Exposes `noko-plugin.toml` status, declared actions/events/startup, and structured log tailing. |

**Host Surface Profile Matrix (Exact Mounted Domains per Host)**:
- `serve machine`: Registry + Execution + Definition + Handover + Session Control + Bots/Catalog/Pairing/Remotes + Ask + Routine + Plugins (excludes Console and Configuration).
- `serve browser`: Registry + Execution + Definition + Handover + Session Control + Console + Bots/Catalog/Pairing/Remotes + Ask + Configuration + Plugins.
- `CLI/library`: Registry + Definition + Handover + Session Control + Bots/Catalog/Pairing/Remotes + Ask + Routine + Plugins.
- `noko-app`: Registry + Execution + Definition + Session Control + Console + Routine + Bots/Catalog/Pairing/Remotes + Ask + Configuration + Plugins (excludes Handover).


Exclude the 17 dead upstream stubs: `workflowInstances`, `workflowInstance`, `workflowSession`, `workflowSessions`, `sessionProgress`, `sessionHealth`, `loopEvidence`, `loopSessions`, `loopWorkflowStats`, `loopEvidenceDiff`, `managerSession`, `createWorkflowInstance`, `updateWorkflowInstance`, `deleteWorkflowInstance`, `sendManagerMessage`, `replayCommunication`, `retryCommunicationDelivery`.

Before execution inspect resolved roots of **all operations**, including fragments, against the total `ScopePolicy`. Thirty queries and introspection require Read; `pairingGrants` and `remotes` require Admin. Ten configuration mutations, `removeBot`, `saveProviderInstance`, `removeProviderInstance`, `mintPairingCode`, `revokePairingGrant`, `addRemote`, `removeRemote`, `useRemote`, `enablePlugin`, `disablePlugin` require Admin; the other 46 require Operate. Unknown roots fail closed with `scope_insufficient`. CI compares published SDL and policy bijectively. `confirmAskAction` also checks the action's required scope.

W7-DES-01: cap POST transport at 5 MiB (5_242_880 bytes). Resolve the selected executable operation under GraphQL operationName rules, rejecting ambiguity and unmatched names. Only a selected mutation whose resolved root fields consist solely of `reportAttempt` receives that allowance. Every other selected operation, including mixed roots or an unselected reportAttempt elsewhere, is capped at 2 MiB (2_097_152 bytes), returning 413 / `PAYLOAD_TOO_LARGE`. The resolver separately limits decoded report to 4 MiB (4_194_304 bytes). Authorization still covers all operations. Emit optional `origin: BotOrigin` on `ProviderListPayload`, `ProviderPayload`, `ModelCatalogPayload`; authenticated GraphQL responses include `extensions.origin = { serverId, serverName }` and `X-Noko-Server-Id` from server identity (W7-DES-06).

## S2: HTTP, security and assets

Bind validated IPv4/IPv6 literal or localhost; default `127.0.0.1:8787`, port 1–65535 (0 only in tests). Limit concurrent connections to 128 by default (minimum 1), read timeout 15s clamped 10ms–300s, headers to 32 KiB (431). Decode paths before rejecting NUL, backslash, `.` and `..` segments. Reject duplicate Host with 403 `invalid_host`; compare ASCII host case-insensitively. Parse Bearer scheme case-insensitively with UTF-8 byte cap 256, worker 263. Trim JSON media type. Every response gets `nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`; auth/pairing/worker responses use `Cache-Control: no-store`. Graceful shutdown cancels/drains handlers and returns 503 `Server stopping`.

Ordered routing and body caps:

| Order | Route | Contract |
|---|---|---|
| 1 | POST `/api/v1/pairing/redeem` | pre-auth, no Origin, 4 KiB, per-IP rate limit, single-use secret |
| 2 | POST `/distributed/v1/worker` | worker bearer only, 2 MiB |
| 3 | `/api/v1/auth/*` | passkey/device, 64 KiB |
| 4 | GET `/healthz`, `/overview` | `serviceName = "noko"` |
| 5 | POST `/graphql` | 5 MiB transport; S1 preflight |
| 6 | `/api/v1/*` | 2 MiB; web console/editor |
| 7 | static SPA | GET/HEAD only; reserved routes excluded |

Browser mutations require exact Origin, constant-time `X-Noko-CSRF` (legacy `X-Riela-CSRF`), and JSON; rejections are no-store. Native requests lack Origin, CSRF and profile headers. Stage 1 checks `PluginInvocationRegistry` first for `noko_plg_` or registered digest: active token yields `Principal::Plugin`, enforcing effective scopes and plugin identity, and unconditional 403 for owner-control operations. Unknown, expired or revoked prefixed token returns 401 without ApiKeyStore, owner, or anonymous fallthrough. Stage 2 checks remaining bearer tokens against `ApiKeyStore` with `Purpose::Client`. No token with `require_client_key = false` gets only an explicitly configured anonymous scope, never implicit Admin. Strip `NOKO_MANAGER_*`, `RIELA_MANAGER_*`, `NOKO_WORKFLOW_ID`, `NOKO_WORKFLOW_EXECUTION_ID`, `RIELA_WORKFLOW_*` from inherited request environment.

Static files use `noko-fsafe::Root` and per-component `openat(O_NOFOLLOW)`; reject symlinks even pointing inside the root. Reserve `/api`, `/graphql`, `/healthz`, `/overview`, `/distributed`; do not expose `/note`, `/note/register` or removed workflow-editor generations. Search in order: `--web-root`, `<bundle>/Web`, `<exe_dir>/../Resources/Web`, `<exe_dir>/Web`, `<exe_dir>/../share/noko/web` (legacy `share/riela/web` fallback), `<cwd>/web/dist`. Apply CSP `default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'`; hashed non-HTML assets immutable one year, index no-cache.

## S3: persistent keys and passkeys

Store keys under `~/.noko/nokoapp/api-auth/api-keys.json`, legacy read fallback `~/.riela/rielaapp/api-auth/api-keys.json`; use `noko-fsafe::Root`, 0700 directory, 0600 atomic owner-only files and `noko-flock` `api-keys.lock`. Persist SHA-256 hex only, return raw `Zeroizing` `noko_<43-char-base64url>` at issuance; accept legacy `riela_` on authentication. Client keys have no worker ID; worker keys require a nonempty one. Newly issued keys persist scope; missing legacy scope is Read. Legacy absent activation maps to Active iff not revoked, otherwise Revoked. Full matching-purpose digest scan uses constant-time comparison and admits iff Active, not revoked, and unexpired; Provisional is unusable by all live readers and after restart. Touch active keys at most once per 60s. Pairing owns intent/commit/uncertainty reconciliation under the same lock; never activate provisional independently.

Use `webauthn-rs`, RP name `Noko`, HTTPS valid host or HTTP loopback only, no userinfo/path/query/fragment. Persist `~/.noko/web-auth/credentials.json` (legacy fallback) under fsafe/flock with no-follow, 0700 dir and 0600 temp, fsync, rename and directory fsync; stored origin mismatch is 503. Invitations have 1–100 trimmed UTF-8 bytes without controls, 900s TTL, max 256, digest storage and atomic single-use finish. Ceremonies last 300s, max 256; device codes have separate max 256 and separate 60 starts/60s bucket from ceremonies. Limit 32 credentials/user and 1024 sessions of 8h. Require user verification, `crossOrigin != true`, absent topOrigin, CBOR depth <= 16, ID/rawId and authData match, valid backup flags and monotonic sign_count. `is_authenticated` rechecks enabled user and unrevoked credential; revokeUser/revokeCredential immediately invalidate sessions and pending invitations as applicable.

## S4: worker and admission

Worker route accepts POST without Origin and exclusively a matching `Purpose::Worker` token. Operations are `register`, `claim`, `renew`, `events`, `complete`, `stopped`; only events carries events. Map stale worker/lease and conflicting result/job to 409 `execution_conflict`; unknown job to 404; never leak paths or secrets. Controller tracks reload generations and cancellable sessions; JSONL admission frames `admission-close`, `admission-confirm`, `admission-open`, `admission-ack` have 120s default lease and 1 MiB frame cap.

## S5: telemetry and hooks

OTLP/HTTP JSON exporter uses `noko-httpx`, `tracing` and `opentelemetry-otlp`; configure `EnvMap` with `OTEL_SDK_DISABLED`, `OTEL_EXPORTER_OTLP_ENDPOINT`, `NOKO_OTEL_*` and legacy fallback. Default services are `noko-cli`, `noko-serve`, `noko-events-serve`, `noko-app`. Bounded 2048-record ring drops oldest with metrics; attribute allowlist redacts token/secret/password/authorization/cookie/api-key/session keys or values and truncates to 256 chars. Propagate traceparent, tracestate, baggage; writers handle EINTR/EPIPE. Supply NoOp and InMemory adapters.

Hook vendor accepts codex, claude (legacy claude-code), cursor and gemini. Read stdin JSON unless a file is supplied; only `--dry-run` synthesizes payload. Normalize 34 canonical events, obtain session/step from injected EnvMap, recursively scrub via `noko-redact` to depth 20 before capture, respect `NOKO_HOOK_CAPTURE_RAW` and `NOKO_HOOK_STRICT`.

## Test matrix and pitfalls

| Area | Required tests |
|---|---|
| Schema | exact 98 union roots, profile-specific subsets, no 17 stubs, SDL-policy bijection, integer history limit, provider/error contracts |
| Preflight | all-operation authorization with fragments and unknown roots; selected/unselected, mixed roots, operationName ambiguity; boundaries 2/4/5 MiB, decoded report |
| HTTP | precedence, encoded traversal/NUL/backslash, duplicate mixed-case Host, Origin/CSRF timing-safe path, caps, 431/413, headers, shutdown and symlink races |
| Auth | plugin first, unknown/revoked/expired prefixed token 401 with no fallback, owner-control 403, anonymous least scope; legacy records, full scan, provisional/restart and expiry, touch throttle |
| Passkeys | separate bucket exhaustion, bounds, origin mismatch, atomic modes, verification/CBOR/backup/counter failures, immediate user and credential revocation |
| Worker | all six operations, worker-only purpose, conflicting and unknown jobs, frame/lease limits |
| Telemetry/hooks | ring eviction/redaction/propagation and EINTR/EPIPE; each vendor alias, stdin/dry-run, 34 events, strict mode and scrub depth |

Avoid conflating all-operation authorization with selected-operation sizing; avoid publishing a stub when a provider is unavailable. Avoid check-then-open path handling and promoting missing key scope or provisional grants.

## Verification and Lean traceability

After downstream Rust implementation, run `CARGO_TERM_QUIET=true cargo test -p noko-graphql -p noko-server -p noko-telemetry -p noko-hook`, `CARGO_TERM_QUIET=true cargo clippy -p noko-graphql -p noko-server -p noko-telemetry -p noko-hook --all-targets -- -D warnings`, and `CARGO_TERM_QUIET=true cargo fmt --all -- --check`. Follow project nextest configuration when used. Trace all-operation policy, plugin dispatch, key activation, path and sandbox boundaries to `formal/NokoSpec/Services/ServerAuthSandbox.lean`; proof does not replace integration tests. Pairing/remote peer-side proof is `BotPairingAuth.lean`.

## Completion criteria

- [ ] S1–S6 implemented and matrix passes on supported platforms.
- [ ] Schema, policy, security and producer identity contracts match design §2 and §7.2.
- [ ] Verification commands pass and proof-to-test trace reviewed.

## Progress log

### 2026-11-28
Plan authored; implementation and validation are downstream work.

### 2026-11-30

- Added the Phase 6 GraphQL inventory and scope policy for 32 queries and 66 mutations. All four focused tests passed, covering the mounted profiles, the scope table, and parity with the existing control-surface catalog. Scoped formatting, compilation, and strict Clippy passed. Parsed preflight and executable domain resolvers remain open.

### 2026-11-30 — S2 request admission slice

- Implemented typed route and request admission, decoded-path and Host validation, browser Origin/CSRF/JSON checks, bounded bearer parsing, body limits, and response security headers in `crates/services/noko-server`. Offline package tests passed (8 tests), strict package Clippy and scoped formatting passed. Evidence is in `target/IMPL-06/http-request-gate/evidence/P6-S2-ADMISSION/`.
- S2 remains in progress: listener, streaming limit enforcement, static filesystem serving, credential verification, and Stage 1/2 authentication dispatch are follow-on work. Formal and integration review remain downstream.

### 2026-11-30 — S5 vendor hook slice

- Implemented `crates/services/noko-hook`: four vendor names including legacy Claude alias, 34-event normalization, bounded injected JSON input, trusted environment context, recording controls, depth-bounded redaction and injected capture sink. Local deterministic tests cover the hook slice; package-scoped verification evidence is under `target/IMPL-06/vendor-hooks/evidence/P6-S5-HOOKS/`.
- S5 telemetry and the S1–S6 aggregate checks remain assigned to their respective implementation and integration work. Formal review and workflow finalization are downstream.

- Independent verification passed all 44 GraphQL, HTTP admission, and public-web tests. The eight Workflow Registry field resolvers execute the exact document admitted by preflight and call an injected typed provider. The production registry adapter, the rest of the executable schema, and listener wiring remain open.
- The [HTTP admission model](../../formal/NokoSpec/Services/HttpAdmission.lean) proves reserved-route handling, read-only static dispatch, dedicated route precedence, and early body limits with no-store policy. The full Lean build passed all 136 jobs.

### 2026-11-30 — S5 telemetry producer slice

- Implemented `crates/services/noko-telemetry` with injected configuration, bounded privacy-filtered records, propagation validation and safe stream writing. Five offline package tests, scoped strict Clippy and formatting passed; evidence is in `target/IMPL-06/telemetry-core/evidence/P6-S5-TELEMETRY/`.
- OTLP export and application integration remain downstream; formal review and aggregate verification remain pending.

### 2026-11-30 — S5 hook compatibility

- Added legacy `RIELA_HOOK_*` fallback for recording, capture, and strict controls with nonempty `NOKO_*` precedence. Rust 1.100 locked offline package tests (6 passed), strict Clippy, and scoped formatting passed; evidence: `target/IMPL-06/vendor-hook-compat/evidence/P6-S5-HOOK-COMPAT/`.
- Formal review and workflow finalization remain downstream; broader S5 and integration criteria remain open.

### 2026-11-30 — S5 OTLP exporter slice

- Added typed OTLP HTTP/JSON log, trace, and metric exporters using injected configuration and transport, with bounded and redacted HTTP handling and explicit transport trust. Added the traceparent envelope length bound. Offline package tests passed (10 tests), scoped strict Clippy and formatting passed; evidence: `target/IMPL-06/telemetry-export-ready/evidence/P6-S5-OTLP/`.
- Provider lifecycle, tracing call-site wiring, aggregate verification, and formal review remain downstream.

- The scoped API key store and HTTP origin integration passed all 26 independent server tests after the canonical migration recheck. The [key admission model](../../formal/NokoSpec/Services/ApiKeyAdmission.lean) verifies denial for provisional, revoked, expired, wrong-purpose, and wrong-worker credentials and the read-only legacy scope. The Lean build passed 138 jobs. Passkey and production credential-source integration are in progress.
- Combined scoped verification passed all 33 public-web parser and telemetry tests. The OTLP SDK emitted real log, trace, and metric JSON using local fixtures. The markup parsers passed RSS, Atom, metadata, and size-limit fixtures.

### 2026-11-30 — S4 worker HTTP route draft

- Added a scoped worker HTTP handler and offline filesystem-backed lifecycle coverage. The worker slice remains incomplete: Swift typed invocation compatibility requires a controller-side pre-claim selection or canonical adapter that is outside this slice's write scope; do not treat the draft as integration-ready. Evidence is under `target/IMPL-06/worker-http/evidence/P6-S4-WORKER/`.
- Claim currently fails closed before controller mutation; the full lifecycle acceptance test remains pending. Controller reload, admission frames, formal review, and workflow finalization remain downstream.

### 2026-11-30 — S1 concrete registry provider draft

- Added a host-owned workflow registry adapter and real-disk GraphQL test draft under `crates/services/noko-graphql`. Final-source behavioral verification and local capability review remain incomplete: the locked offline test stopped before compilation because the shared `Cargo.lock` requires an update. Evidence: `target/IMPL-06/graphql-registry-provider/evidence/P6-S1-REGISTRY/`.
- Resume after the workspace owner restores locked dependency readiness; run the scoped final-source tests and checks, and verify trusted local bundle/consolidation and authority mappings. Formal review and workflow finalization remain downstream.

### 2026-11-30 — S1 registry and S3 WebAuthn verification

- The locked offline GraphQL and registry run passed all 254 tests. The host registry fixtures exercise real storage, retain-handle authority, bundle resolution and consolidation. Evidence is in `target/IMPL-06/graphql-registry-host-independent/nextest.log`.
- Ten focused passkey tests passed. A signed P-256 assertion exercises credentials migrated from the Swift V1 store and checks the legacy user handle, signature counter and revocation. The remaining server work includes mounting the passkey and device routes. Evidence is in `target/IMPL-06/server-passkey-lifecycle/`.
- The Phase 6 Lean build passed 138 jobs. Evidence is in `target/IMPL-06/formal-integration/verify.log`.

### 2026-11-30 — S4 atomic worker claim follow-up

- Added atomic projected selection with native Rust wire negotiation, validated legacy plugin requests, and a bounded Swift addon projection preserving trusted payloads. Unsupported or oversized jobs are skipped without leasing; placement and lease fencing remain controller-owned.
- Restored six-operation lifecycle coverage and added mixed-queue, admission, body/authentication, and controller regressions. Offline focused worker and distributed tests passed (4 and 74 tests respectively); evidence: `target/IMPL-06/worker-claim/evidence/P6-S4-ATOMIC-CLAIM/`.
- Other Swift invocation variants are declined when their compatibility cannot be established. Controller reload, admission frames, formal review, and workflow finalization remain downstream.

### 2026-11-30 — S2 static asset slice

- Added composable filesystem-backed static routes with ordered root selection, no-follow reads, reserved path denial, GET/HEAD, MIME and cache handling. Offline fixtures include priority, symlinks and a loopback admission request. Four focused tests, scoped formatting and strict server all-target Clippy passed; evidence: `target/IMPL-06/http-static-assets/evidence/P6-S2-STATIC-ASSETS/`.
- S2 overall remains in progress. Formal review, integration and workflow finalization remain downstream.

### 2026-11-30 — S4 serving admission slice

- Added generation-scoped serving sessions and bounded admission JSONL streams, with lease and reload fixtures. Evidence and final verification are recorded under `target/IMPL-06/serve-admission-controller/evidence/P6-S4-SERVE-ADMISSION/`.
- S4 overall, formal review, integration and workflow finalization remain downstream; strict server Clippy encountered a concurrent passkey HTTP finding during verification.

### 2026-11-30 — S3 passkey and device HTTP routes

- Added composable passkey and device routes with exact dispatch, browser session cookies, native device-secret exchange, and verified discoverable authentication using the pinned WebAuthn library and durable credential/handle lookup, including migrated credentials.
- Final-source server Nextest passed 67 tests; scoped strict Clippy and changed-file formatting passed. Evidence: `target/IMPL-06/http-passkeys/evidence/P6-S3-HTTP-PASSKEYS/`.
- Formal review, host composition, S1–S6 aggregate criteria and workflow finalization remain downstream.

### 2026-11-30 — S1 plugin runtime slice

- Added explicit registry-plus-plugin GraphQL mounting, filesystem-backed plugin lifecycle and constrained action launching, and redacted bounded log projection. Existing registry-only schema construction remains supported.
- Real-disk fixtures exercise profiles, introspection, scope fences, lifecycle, invocation denial and a sandboxed action. Changed-file formatting and scoped locked offline Clippy passed; Nextest passed 75 tests. Evidence: `target/IMPL-06/graphql-plugin-runtime/evidence/P6-S1-PLUGIN-RUNTIME/`.
- Plugin invocation access currently fails closed because a plugin-domain host scope mapping is not specified; files larger than the no-follow 1 MiB read cap return no log entries. S1 overall and formal review remain in progress.

### 2026-11-30 — S2–S4 availability and admission verification

- Static-file reads now use bounded blocking admission. HEAD uses descriptor metadata, and GET retains its slot while response bytes remain live. The asset and fsafe suites passed six and 36 tests respectively.
- Worker and client authentication recheck key expiry after a blocked credential-store read. The focused tests expire a key while the real lock is held, reject it before dispatch and verify that fresh keys still work. All ten focused tests passed.
- Serving transition teardown shares one cooperative deadline and one abort-join deadline across retired tasks. Tests cover cancellation, shutdown, startup failure and stale writes from a retired generation. All 13 focused tests passed. The [Lean admission model](../../formal/NokoSpec/Services/ServingAdmission.lean) checks the generation fence, live lease ownership and the 350 ms allowance for waiting. The formal build passed 140 jobs.

### 2026-11-30 — S1 task handover readiness

- The handover inventory and profile contract matches the design. The durable work store exposes verified packet reads, atomic answers, cancellation, and lease primitives, but no normal durable takeover reservation or terminal report reconciliation operation was found. Those lifecycle transitions need an authorized core-work seam before the production GraphQL provider can safely implement the full contract.
- The preceding plugin slice reports verification above, but its workflow terminal state is not available here; confirm it before editing the shared `schema.rs`. No handover implementation or behavioral verification was completed. S1 remains in progress; review and workflow finalization are downstream.

### 2026-12-01 — S1 plugin invocation authority

- The trusted invocation mapping is `plugin:read` for `plugin(id)` and `plugin:run` for `runPluginAction(id, ...)`, restricted to the caller plugin ID; all other roots and introspection are denied. All operations require preflight before effects, followed by live rechecks at dispatch; child invocation scopes must not exceed the caller ceiling.
- Implemented invocation preflight and dispatch rechecks, caller scope ceilings, HTTP identity propagation, and no-follow bounded log tails. Serial locked offline tests for GraphQL, server, and fsafe passed; strict scoped Clippy and selected-file formatting passed. Evidence: `target/IMPL-06/graphql-plugin-authority/evidence/P6-S1-PLUGIN-AUTHORITY/`. S1 overall and formal review remain in progress.

### 2026-12-01 — S1 task handover implementation slice

- Added verified disk-backed handover reads and transactional, idempotent request admission with immediate versus deferred cancellation, plus a typed isolated GraphQL boundary. Four focused work-store tests and the scoped work package check passed; evidence is under `target/IMPL-06/graphql-handover-durable/evidence/P6-S1-HANDOVER-DURABLE/`.
- The production handover provider, durable takeover and terminal reconciliation, shared schema mounting, and GraphQL behavior verification remain incomplete. A concurrent plugin-authority change to `noko-graphql/src/preflight.rs` currently prevents the GraphQL package from compiling; its owner must resolve that change before rerunning the package checks. Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 workflow definition history slice

- Added SQLite workflow-scoped ancestry and redo reads, conditional commit/restore/navigation, and a durable monotonic revision fence. Focused history tests and the complete store suite passed; scoped strict Clippy and formatting passed. Evidence: `target/IMPL-06/graphql-workflow-definition/evidence/P6-S1-WORKFLOW-DEFINITION/`.
- All ten definition GraphQL operations, durable audit and authored-overlay integration, registered fixture schema, and their behavioral verification remain incomplete. S1 remains in progress; formal review and workflow finalization are downstream.

### 2026-12-01 — S1 workflow definition continuation

- Added persistent workflow ownership for newly abandoned versions, verified legacy backfill, and retention cleanup; 29 store tests, scoped strict Clippy, and formatting passed. Added an isolated, host-authority-backed GraphQL definition/diff and update/prompt/restore/undo/redo draft with a fixture. Evidence: `target/IMPL-06/graphql-workflow-definition/evidence/P6-S1-WORKFLOW-DEFINITION/`.
- History, import/export, exact wire payloads, audit and authored source integration remain incomplete. GraphQL tests are blocked before compilation by the shared lockfile requiring an update; an earlier attempt also observed missing sibling `noko-work` report and takeover modules. S1 remains in progress.

### 2026-12-01 — S5 telemetry lifecycle draft

- Added scoped tracing, linked propagation, bounded asynchronous OTLP draining, eviction and cancellation loss accounting, and deadline-bounded shutdown in `crates/services/noko-telemetry`. Offline loopback fixtures cover real SDK signals, resources, privacy filtering, propagation and shutdown. Evidence: `target/IMPL-06/telemetry-host-lifecycle/evidence/P6-S5-TELEMETRY-LIFECYCLE/`.
- The shared lockfile readiness issue was resolved during implementation. Final scoped verification is recorded in the evidence directory; S5 overall, formal review, integration and workflow finalization remain downstream.

### 2026-12-01 — S1 routine domain draft

- Added transaction-scoped SQLite routine persistence and disk test fixtures, and began an isolated GraphQL routine provider. Evidence and edit intentions: `target/IMPL-06/graphql-routine-domain/evidence/P6-S1-ROUTINE-DOMAIN/`.
- The GraphQL implementation and schema fixtures remain incomplete. Locked offline SQLite Nextest and strict Clippy stopped before compilation because the shared `Cargo.lock` requires reconciliation by its authorized owner; no behavioral verification passed. Resume after lockfile reconciliation, finish the provider and machine gate, and run final scoped verification. S1 and formal review remain in progress.

### 2026-12-01 — S1 definition lifecycle adapter progress

- Added SQLite source baseline and audit primitives, verified redo and pin access, and revision fencing for pin and retention changes. An incremental locked offline store run passed 31 tests; evidence and edit intentions are under `target/IMPL-06/graphql-definition-lifecycle/evidence/P6-S1-DEFINITION-LIFECYCLE/`.
- The production DefinitionService adapter, GraphQL history/import/export, authored resolution, publication, retention integration and final-source verification remain incomplete. S1 remains in progress; formal review and workflow finalization are downstream.

### 2026-12-01 — S1 remote report reconciliation

- Durable takeover and report tests passed in the workstore suite (42 tests overall). Independent review confirmed competing takeover, retry after SQLite reopen, and rollback after a failed write. Checkpoint-failure rejection, typed deliverable validation, and terminal guard and completion evidence are being corrected before the production GraphQL mount.
- The [Lean remote-report model](../../formal/NokoSpec/Runtime/RemoteReport.lean) verifies that an eligible report releases its lease, an exact retry returns the recorded result without another reconciliation write, and an expired receipt or invalid lease has no effect. The formal build passed 144 jobs. Runtime coverage is recorded separately in the workstore suite.

### 2026-12-01 — S1 plugin authority integrity repair draft

- Added draft single-scope HTTP and preflight assertions and a plugin-initiated sandbox child scope fixture. Behavioral verification remains incomplete: the focused locked offline server test stopped before execution because sibling `noko-work` references a missing `workstore/terminal_policy` module and unresolved completion symbols. Evidence: `target/IMPL-06/graphql-plugin-authority-integrity/evidence/P6-S1-PLUGIN-AUTH-INTEGRITY/`.
- Resume after the sibling workstore compiles, then run both focused tests, serial aggregate, strict scoped Clippy, selected-file formatting and source hashes. Both review findings remain open until current-source behavior is verified; formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 definition lifecycle verification handoff

- Added a draft SQLite DefinitionService bridge and owned-version lookup, with retention and revision-fencing regressions. GraphQL host wiring, real-file import/export, and production behavioral verification remain incomplete.
- After a retention regression was corrected, final locked offline Nextest and strict Clippy stopped before tests on concurrent `noko-work` workstore compilation errors. Selected-file formatting passed. See `target/IMPL-06/graphql-definition-lifecycle/evidence/P6-S1-DEFINITION-LIFECYCLE/` for complete logs and edit intentions. S1 remains in progress.

### 2026-12-01 — S1 production handover provider draft

- Drafted the host-authorized disk-backed handover adapter and a real-database GraphQL fixture. Evidence and per-edit intentions are under `target/IMPL-06/graphql-handover-provider/evidence/P6-S1-HANDOVER-PROVIDER/`.
- The fixture has not compiled or run: locked offline Nextest stopped in sibling `noko-work` because `workstore/terminal_policy.rs` is missing and report completion symbols are unresolved. Resume after that core work compiles; finish fixture behavior, bounded callback and replay review, and final scoped formatting, Clippy, and Nextest. S1 remains in progress; formal review and host composition are downstream.

- Retry update: the sibling module appeared, but `workstore/terminal_policy.rs:121` now fails compilation with a `String` versus `Option<String>` mismatch. The focused Nextest retry ran no tests; see `nextest-02.log` in the evidence directory.

### 2026-12-01 — S1 execution runtime partial progress

- Added a runner initialization seam and SQLite fixture for durable initial variables and host metadata; focused locked Nextest and scoped strict Clippy passed. An isolated GraphQL boundary is a draft; the production provider, recovery and end-to-end verification remain incomplete. Evidence: `target/IMPL-06/graphql-execution-runtime/evidence/P6-S1-EXECUTION-RUNTIME/`.
- The required execution query projects persisted transition conditions, but `crates/core/noko-session/src/model.rs` does not retain them and lies outside this dispatch’s write paths. Resume after authorizing the necessary session model and persistence changes, then finish real execution, fencing, control operations, and final verification. S1 remains in progress; formal review and workflow finalization are downstream.

### 2026-12-01 — S1 Routine host assembly draft

- Drafted Routine schema composition, whole-document restricted-machine admission, and HTTP principal propagation. The draft is incomplete and needs behavioral verification and review; S1 remains in progress.
- Required real-SQLite HTTP loopback tests need a server SQLite test dependency and test location outside this dispatch's write scope. Resume after authorizing `crates/services/noko-server/Cargo.toml` and `crates/services/noko-server/tests/` or providing an equivalent authorized test seam. Evidence and edit intentions: `target/IMPL-06/graphql-routine-profile-assembly/evidence/P6-S1-ROUTINE-PROFILE-ASSEMBLY/`.

### 2026-12-01 — S5 telemetry integrity repair

- Repaired host-injected redaction and propagation privacy, local-root trace linkage, and per-signal loss accounting with metric delivery retries in `crates/services/noko-telemetry`. Loopback regressions cover both signal failure orders, exact loss values and retry counts, opaque registered values, and inbound/local trace relationships.
- Locked offline telemetry Nextest passed 22 tests; scoped strict Clippy and formatting checks passed. Evidence and source hashes: `target/IMPL-06/telemetry-runtime-integrity/evidence/P6-S5-TELEMETRY-INTEGRITY/`. S5 aggregate completion, formal review, integration, and workflow finalization remain downstream.

- Final scoped verification: runner fixture 1/1 and GraphQL package 37/37 passed; selected-file formatting and runner strict Clippy passed. GraphQL strict Clippy failed on sibling `crates/services/noko-graphql/src/schema.rs:245` (`collapsible_if`); see `graphql-clippy-final.log`. These existing GraphQL tests do not verify the unfinished execution domain.

### 2026-12-01 — S1 configuration domain draft

- Added isolated typed Configuration GraphQL roots with ten mutation contracts and scope checks, and a host-owned private, locked atomic JSON transaction primitive with a real-disk persistence/rejection fixture. These are drafts; the concrete configuration provider, actual mutation callbacks, validation, redacted projection, and GraphQL authorization and mutation tests remain incomplete.
- Scoped locked offline Nextest passed 115 tests on the then-current moving tree and selected-file formatting passed. Final strict Clippy stopped on sibling `crates/services/noko-graphql/src/definition/mod.rs` compile errors involving `EditError: Display`; an earlier run encountered sibling `crates/services/noko-server/tests/routine_http.rs` lint failure. Re-run all gates after sibling changes settle. Evidence and edit intentions: `target/IMPL-06/graphql-configuration-domain/evidence/P6-S1-CONFIGURATION/`. S1, formal review and workflow finalization remain in progress.

### 2026-12-01 — S1 execution session store assessment

- The existing execution GraphQL boundary remains a typed draft. The production provider, trusted selected-transition persistence, rerun/resume and live session controls, independent fixtures, and final scoped verification remain incomplete. The previous session-model write-scope restriction has been lifted for this dispatch. S1 remains in progress; formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 Routine profile HTTP fixture continuation

- Preserved the drafted host mount and separated structural admission from scope disposition so restricted-machine Routine errors precede scope rejection while all scope and plugin checks still precede execution. Added a real SQLite loopback fixture covering profile SDL/introspection, browser admission, mixed and nonselected operations, server-owned roots, scope and persistence. The fixture passed once before its final coverage expansion on a moving tree.
- Final-source locked offline Nextest and strict Clippy are blocked by concurrent Definition-domain `EditError: Display` compilation errors in `crates/services/noko-graphql/src/definition/mod.rs`. Re-run the focused fixture, GraphQL/server Nextest, strict Clippy and selected-file formatting after that sibling code compiles, then complete any failing assertions. S1 remains in progress; review and workflow finalization are downstream. Evidence and per-edit intentions: `target/IMPL-06/graphql-routine-http-fixture/evidence/P6-S1-ROUTINE-HTTP-FIXTURE/`.
- The latest strict Clippy retry instead stopped in sibling `crates/foundation/noko-procrun/src/proctree.rs` on `clippy::unused_unit`; resolve both sibling failures before rerunning final gates.
- The sibling failures cleared on retry: locked offline GraphQL/server Nextest passed 116 tests, scoped strict Clippy passed, and selected-file formatting passed on the final fixture. The preceding failed attempts remain in the evidence directory. S1 aggregate completion and formal review remain downstream.
- The final authority check also separated authenticated client tokens from browser/plugin identities for restricted Routine admission; a loopback browser regression confirms the distinction. Refreshed final-source locked offline GraphQL/server Nextest passed 120 tests, strict Clippy passed, and selected-file formatting passed. Formal review and S1 aggregate completion remain downstream.

### 2026-12-01 — S1 configuration provider partial progress

- Added a bounded, locked read-only configuration store snapshot. The production provider, ten mutation operations and their behavioral verification remain incomplete. The required concrete host staged-validation callbacks were not found in the Rust host; application composition is outside this dispatch’s scope. Resume when those callbacks and an authorized integration seam are provided. Evidence and edit intentions: `target/IMPL-06/graphql-configuration-provider/evidence/P6-S1-CONFIGURATION-PROVIDER/`. S1 remains in progress; formal review and workflow finalization are downstream.

### 2026-12-01 — S1 Console and S2 overview slice

- Added isolated Read-authorized Console queries backed by a host-published complete profile snapshot, monotonic revision and identity-bound live controller handles. Projections contain configured environment presence and fixed masks, never raw values or private paths; unobserved external environment presence remains unknown. A composable overview route reports actual instance counts and fails unavailable before publication.
- Locked offline server/GraphQL Nextest passed 120 tests on the moving shared tree; strict scoped Clippy and selected-file formatting passed. Fixtures cover generation and admission transitions, publication rejection, unconfigured and missing reads, redaction and exact overview responses. Evidence and edit intentions: `target/IMPL-06/graphql-console-authority/evidence/P6-S1-CONSOLE-AUTHORITY/`. S1/S2 aggregate completion, shared host/schema composition, formal review and workflow finalization remain downstream.
- The isolated DTOs are a minimal projection and do not yet supply the full upstream Riela Console selections (including source/status metadata and overview workflows/runs). No unknown values are fabricated. Complete the authorized host data contract and verify those selections before treating this slice as complete.

### 2026-12-01 — S1 execution route persistence and Phase 6 verification

- The runner persists the selected transition label with the completed step through the typed publisher and both driver forwarders. SQLite reopen tests cover interrupted save and receipt replay, two labels sharing one destination, and absent labels from legacy publishers. The independent runner and session gate passed 91 tests with five matching source hashes. Production still needs the concrete typed publisher and authorized GraphQL projection. Evidence is in `target/phase6-route-publication-independent/`.
- A fresh GraphQL and server run passed 120 tests, including the real Routine HTTP fixture. The architecture gate passed 28 tests and the Phase 6 Lean build passed 144 jobs. Current evidence is in `target/IMPL-06/phase6-graphql-current/` and `target/IMPL-06/phase6-regression-audit/`.
- The Riela execution, configuration, and handover follow-ups now include implementation of the missing host authority in their domain scopes. Central schema and HTTP assembly remain pending those interfaces and Routine review.

### 2026-12-01 — S1 Console continuation

- Added host-supplied source metadata, controller-derived status, and typed workflow/run overview selections backed by a live host callback. Missing or failed callbacks return unavailable; runtime inventory can change without changing the configuration revision. Sensitive raw configuration and free-form description/diagnostic fields remain excluded under the assigned minimal redaction contract; full upstream wire parity is not claimed.
- Locked offline server/GraphQL Nextest passed 122 tests on the moving shared tree (one reported leaky). Scoped server/Console strict Clippy and selected-file formatting passed. The all-target server/GraphQL Clippy retry failed in sibling `crates/services/noko-graphql/tests/execution_projection.rs:149`; re-run the aggregate after that file is repaired. Evidence: `target/IMPL-06/graphql-console-authority/evidence/P6-S1-CONSOLE-AUTHORITY/`. Formal review and shared host/schema composition remain downstream.

### 2026-12-01 — S1 restricted Routine fragment admission

- Named root fragments are visited once per operation. The restricted path borrows literal, variable and default objects to check only their top-level path keys. Per-operation defaults, explicit null, nonselected operations and error precedence have deterministic regression coverage. Added a direct dependency on the existing locked GraphQL AST value crate to inspect these objects without materializing them.
- Three locked GraphQL and server runs passed 125 tests each. Final strict Clippy and workspace formatting encountered concurrent edits in the Execution projection fixture and ACP test. A subsequent aggregate run encountered incomplete Definition test initializers. Rerun current-source checks after those changes settle. Evidence is in `target/IMPL-06/graphql-routine-bounded-fragments-continue/` and `target/IMPL-06/phase6-regression-audit/current-host/`.

### 2026-12-01 — S1 configuration runtime contract partial

- Exposed the durable configuration provider and a validated typed settings snapshot; added a persisted-generation restart fixture. Workflow directory, storage, instance, and event registration operations remain unimplemented, including staged host validation and atomic event-pair publication. Live host composition remains pending. Evidence: `target/IMPL-06/graphql-configuration-runtime-contract/evidence/P6-S1-CONFIGURATION-RUNTIME-CONTRACT/`. S1 and formal review remain in progress.

### 2026-12-01 — S1 handover runtime binding continuation

- Added transaction-scoped report authorization before host callbacks, bound callback arguments to selected task, attempt, session, fence and placement, and avoided callbacks on exact receipt replay. The real SQLite fixture covers replay, credential rejection and denied acknowledgment with no durable effects. Focused GraphQL handover tests passed 3/3 and selected-file formatting passed; evidence is under `target/IMPL-06/graphql-handover-runtime-binding-continue/evidence/P6-S1-HANDOVER-RUNTIME-BINDING/`.
- [ ] Complete trusted runtime acknowledgment publication and production host composition: no production `HandoverHost` or transaction-bound runtime evidence publisher was found, and `crates/services/noko-server/src/application.rs` is outside this dispatch's authorized write paths.
- [ ] Rerun scoped strict Clippy after the sibling `crates/services/noko-graphql/src/execution/launch.rs` unused import is repaired. Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 expanded HTTP and committed Definition revision

- Definition editing and navigation return the final revision observed inside their own transaction after retention and exposed only after commit. A later write cannot replace the returned revision, and a stale/conflicting request leaves no result. Author and independent focused gates passed 45 and 4 tests respectively. Evidence: `target/IMPL-06/graphql-definition-committed-revision/`.
- The current integrated GraphQL, HTTP server, registry, and SQLite run passed all 405 tests, including the new profile-aware live HTTP fixture. It supersedes the earlier 404/405 run that rejected the multi-operation fixture as ambiguous before evaluating its authorization assertion. Evidence: `target/IMPL-06/phase6-regression-audit/current-host-committed-revision/nextest-02.log`.

### 2026-12-01 — S1 shared schema assembly continuation

- Mounted available Registry, Plugin, Routine, Definition, Handover, Execution, Session Control, Console and Configuration providers with profile-specific executable roots and transport-derived principal data. A real HTTP fixture checks available profile root sets, Handover identity and dispatch, Console authentication, Definition identity, all-operation scope admission, and report-only transport limits. Focused mounted test passed 1/1; prior independent GraphQL tests passed 13/13 and scoped library Clippy passed on the moving tree. Evidence: `target/IMPL-06/graphql-shared-schema-assembly-continue/evidence/P6-S1-SHARED-SCHEMA-ASSEMBLY/`.
- [ ] Full profile SDL equality remains blocked by missing executable Bots/Catalog/Pairing/Remotes and Ask GraphQL roots outside this dispatch's write scope; integrate their providers and rerun complete profile and mounted tests when available. Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 execution launch authority draft

- Added a trusted workflow/validated dispatch factory boundary, owner-bound atomic SQLite initial save, real sequential runner execution, and owner/workflow-scoped live cancellation. Focused real SQLite/runner tests cover completion, denial, cancellation, and reopened status; selected-file formatting and scoped strict Clippy were run. Evidence: `target/IMPL-06/graphql-execution-launch-authority/evidence/P6-S1-EXECUTION-LAUNCH-AUTHORITY/`.
- Incomplete: stop admission is not atomically fenced against terminal runner settlement, and runner publication or other post-creation errors can leave Running snapshots. A runner-owned cancellation/terminal settlement seam and failure settlement are needed before this is production-ready; the runner is outside this dispatch's write paths. Resume with that seam and add race and failure regression coverage. Rerun, resume and continue also require durable lifecycle and admission/recovery authority. Formal review and host/schema composition remain downstream.

### 2026-12-01 — S1 transactional Handover callbacks and workflow settings

- Remote report authorization now checks lease and snapshot in the reconciliation transaction before invoking runtime callbacks. An exact receipt retry skips callbacks, and tests cover rejected credentials and failed runtime acknowledgments without durable writes. The host's production provenance publisher is still under construction. The Lean model now proves that an existing receipt skips callbacks and that callbacks require a fresh, authenticated live binding and valid snapshot. The full Lean build passed 144 jobs.
- Workflow directory and storage changes use the same profile-fenced configuration generation and private store. The author and independent checks each passed all five disk-backed tests and strict Clippy. The independent review found a same-user directory replacement race in rollback. The recovery path is being corrected to avoid removing a directory by a name that another process can replace. Workflow-instance and event-source mutations and live configuration consumption remain open.
- The current combined GraphQL, HTTP server, workstore, SQLite and registry Nextest run passed 459 tests with no skips. Evidence: `target/IMPL-06/phase6-regression-audit/current-host-runtime-bindings/`.

### 2026-12-01 — S1 handover runtime authority

- Added host-configured principal/task placement policy and bounded per-attempt runtime publication capabilities, with exact binding, immutable terminal evidence, retirement and monotonic fence protection. Transaction callbacks only read trusted in-memory evidence; replay has no callback effects.
- [x] Concrete authority and real SQLite evidence tests: scoped locked offline handover tests passed 7/7; scoped strict Clippy and selected-file formatting passed. Evidence: `target/IMPL-06/graphql-handover-runtime-authority/evidence/P6-S1-HANDOVER-RUNTIME-AUTHORITY/`.
- [ ] Host composition and final runner publication remain downstream. The runner has no task-specific handover cancellation control API; a trusted runtime must publish actual delivery through the capability outside the transaction. Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 execution terminal STOP

- [x] Owner-bound STOP signals once and awaits task-owned completion outside the registry lock; it returns persisted terminal status and lineage or an opaque failure. Real runner/SQLite reopen and controlled completion, failure, and aborted-waiter tests passed. Locked offline scoped Nextest passed 17 tests; scoped check, strict Clippy, and selected-file formatting passed. Evidence: `target/IMPL-06/graphql-execution-terminal-stop/evidence/P6-S1-EXECUTION-TERMINAL-STOP/`.
- [ ] Rerun, resume, and continue require separate durable lifecycle and admission authority. S1 aggregate completion, formal review, and workflow finalization remain downstream.

### 2026-12-01 — S1 Ask GraphQL boundary

- [x] Added the nine typed Ask roots with an injected asynchronous provider, trusted owner/paired authority and scope checks, activity clamps, opaque provider errors, and a provider-owned immutable proposal confirmation contract. Paired non-local selectors fail before dispatch.
- [x] Focused locked offline Nextest passed 4/4; scoped strict Clippy and selected-file formatting passed. Evidence and edit intentions: `target/IMPL-06/graphql-ask-boundary/evidence/P6-S1-ASK-GRAPHQL-BOUNDARY/`.
- [ ] Shared schema/host composition and the Phase 7 provider, including atomic proposal compare-and-claim, remain downstream; S1 aggregate completion and formal review remain pending.

### 2026-12-01 — S1 local route publication ownership boundary

- [ ] Production local route publication remains blocked: the sequential runner independently validates the workflow, while DispatchDriver forwards only a step to the output publisher. Authorize a validated-workflow binding seam in `crates/core/noko-runner/src/dispatch/driver.rs` or provide an equivalent authorized seam before implementing and verifying route authority. Evidence: `target/IMPL-06/graphql-execution-local-routes/evidence/P6-S1-EXECUTION-LOCAL-ROUTES/`.

### 2026-12-01 — S1 Bots GraphQL boundary

- Added a composable, host-injected Bots provider with eight query and eleven mutation roots, authenticated principal scope checks, typed selections and activity clamps. Catalog, Provider, Pairing and Remotes inventory remains due in their own provider modules; shared schema and host composition remain downstream.
- [x] Focused locked offline Bots GraphQL tests passed 5/5; scoped strict Clippy and selected-file formatting passed on the moving shared tree. Evidence: `target/IMPL-06/graphql-bots-boundary/evidence/P6-S1-BOT-GRAPHQL-BOUNDARY/`. Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 catalog, pairing and remotes boundary

- [x] Added typed asynchronous injected GraphQL roots for catalog, providers, pairing and remotes, with trusted principal and scope checks and opaque provider failures. Synthetic focused locked offline test passed 1/1; selected-file formatting passed. Evidence and edit intentions: `target/IMPL-06/graphql-catalog-pairing-remote-boundary/evidence/P6-S1-CATALOG-PAIRING-REMOTE-BOUNDARY/`.
- [ ] Final strict GraphQL library Clippy is blocked by a concurrent `crates/services/noko-graphql/src/handover/producer.rs` `collapsible_if` warning; rerun after its owner repairs it. Shared schema and host composition, formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 configuration instance and event slice

- [x] Added trusted inventory-bound instance patches, atomic event source and binding publication, and a typed private runtime snapshot in the existing profile-fenced store. Real-disk reopen, authority, validation and stale-revision tests passed 7/7; selected-file formatting passed. Evidence and edit intentions: `target/IMPL-06/graphql-configuration-instance-event/evidence/P6-S1-CONFIGURATION-INSTANCE-EVENT/`.
- [ ] Final scoped strict Clippy is blocked by a sibling `crates/services/noko-graphql/src/handover/producer.rs` `collapsible_if` warning; rerun after its owner repairs it. Formal review, host composition, and workflow finalization remain downstream.

### 2026-12-01 — S1 handover runtime publisher partial progress

- [x] Added a one-use sequential runner publisher of committed SQLite terminal snapshots and real-runner tests for exact evidence, forged or foreign reports, and retired attempts. Focused locked offline tests passed 2/2, scoped strict Clippy and selected-file formatting passed. Evidence: `target/IMPL-06/graphql-handover-runtime-publisher/evidence/P6-S1-HANDOVER-RUNTIME-PUBLISHER/`.
- [ ] Suspended continuation remains blocked: the sequential runner does not persist a suspension continuation, while `workstore/report.rs` writes handover packets only after report authorization. Provide a trusted attempt-bound persisted output seam before completing and verifying suspension publication. Worker/application composition and formal review remain downstream.

### 2026-12-01 — S1 execution STOP bounded reads (STOP-01)

- [x] STOP admission and terminal reread use a fail-fast store connection acquisition with the existing owner-filtered transaction; contention returns opaque errors without signaling at admission. Terminal persistence and runner-owned cleanup remain intact.
- [x] Real SQLite connection contention regressions cover both windows with an independent release safeguard. Locked offline Nextest passed 19/19; all-targets check and strict Clippy and four-file formatting passed. Evidence: `target/IMPL-06/graphql-execution-stop-bounded-reads/evidence/P6-S1-EXECUTION-STOP-BOUNDED-READS/`.
- [ ] Independent integrity and adversarial review and workflow finalization remain downstream.

### 2026-12-01 — S1 Bots argument-domain review repair

- Rejected unsupported grouping, job, suggestion status and decision, and schedule strings with `INVALID_BOT` before provider callbacks, while preserving authorization precedence and optional values. The focused suite passed 8/8, scoped strict Clippy and selected-file formatting passed. Evidence: `target/IMPL-06/graphql-bots-boundary/evidence/P6-S1-BOT-GRAPHQL-BOUNDARY/`. Independent review and host composition remain downstream.

### 2026-12-01 — S1 full profile assembly readiness

- [x] Confirmed the S1 98-root profile contract against the design and the current Ask and Bot principal interfaces. Locked offline GraphQL/server readiness check passed on the moving tree; evidence: `target/IMPL-06/graphql-full-profile-assembly/evidence/P6-S1-FULL-PROFILE-ASSEMBLY/`.
- [ ] Full profile composition, authentication and policy integration, HTTP/SDL behavioral tests, and final-source formatting, strict Clippy and locked warm tests remain outstanding.

### 2026-12-01 — S1 Ask principal identity

- [x] Added trusted nonblank stable identity to Ask principals and passed it through all provider operations, including immutable proposal lookup and confirmation. Synthetic paired callers of equal scope demonstrate owner isolation and successful owned resolution.
- [x] Selected-file formatting, locked offline GraphQL check and strict Clippy passed; focused Nextest passed 6/6. Evidence: `target/IMPL-06/graphql-ask-principal-identity/evidence/P6-S1-ASK-PRINCIPAL-IDENTITY/`.
- [ ] Shared mounting must construct `AskPrincipal { id, scope, paired }` from trusted authentication; production provider ownership enforcement, formal review, and workflow finalization remain downstream.

### 2026-12-01 — S1 local route continuation investigation

- [ ] The explicitly authorized `DispatchDriver` builder removes the earlier driver-file ownership objection; the builder and selected-transition publisher have not yet been implemented. Monitored dispatch bypasses `DispatchDriver.output` during staging and needs the same graph-bound validation seam.
- [ ] Bind caller-provided output contracts to the validated run, persist the selected local route and checked payload, and atomically deliver the message with cursor advancement. Add real-driver SQLite reopen, mismatch, label, expression, and unsupported-route regressions.
- Existing route-publication fixture baseline passed 2/2 on the moving tree; it uses a fixture publisher and does not verify the requested implementation. Evidence: `target/IMPL-06/graphql-execution-local-routes-continue/evidence/P6-S1-EXECUTION-LOCAL-ROUTES/`. S1 remains in progress.

### 2026-12-01 — S1 bounded stop and composite provider verification

- STOP uses the owner-filtered fail-fast SQLite read for admission and terminal response. Contention before admission sends no cancellation, while contention after completion leaves the committed terminal row readable on retry. Nineteen focused tests passed, and both Astra gates accepted the repair. Resume and continue now have the Phase 5 execution-lock registry available as a direct dependency, pending their runtime implementation.
- The GraphQL, HTTP server, workstore, SQLite, and registry suites passed all 488 tests and strict scoped Clippy before the next full-profile composer changes. All six Ask principal/ownership tests also passed, and Handover's nine denial/receipt tests were independently verified. The full profile composer and application-wide provider wiring remain in progress.

### 2026-12-01 — S1 durable handover suspension evidence

- [x] Added trusted, attempt-bound SQLite suspension candidate staging and fail-closed reads; suspended authorization and reconciliation require matching durable evidence. Exact retries replay without duplicate state.
- [x] Pinned locked offline workstore SQLite suite passed 11/11, and scoped package check and strict Clippy passed. Evidence and edit intentions: `target/IMPL-06/handover-suspension-evidence/evidence/P6-S1-HANDOVER-SUSPENSION-EVIDENCE/`.
- [ ] Runtime publisher integration, host composition, formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 execution resume and continue

- [x] Added owner-bound SQLite resume and upstream-compatible continue through the real runner, with a pinned execution-lock option, graph witness, fail-closed legacy handling, persisted lineage and real-runner recovery fixtures.
- [ ] Final-source behavioral verification and strict Clippy are blocked by the concurrently owned missing `crates/core/noko-runner/src/runner/local_routes.rs`; the earlier moving-tree GraphQL suite also had five unclassified `handover_disk` conflicts. Re-run after the sibling module and handover failures are resolved. Selected-file formatting passed; an earlier execution-launch suite passed 5/5 before formatting. Evidence: `target/IMPL-06/graphql-execution-resume-continue/evidence/P6-S1-EXECUTION-RESUME-CONTINUE/`. Formal reviews and workflow finalization remain downstream.

### 2026-12-01 — S1 full-profile schema and suspension evidence

- Full GraphQL composition now publishes the exact 98-root union and the required per-profile sets while preserving existing scoped constructors. The focused real HTTP suite passed 2/2, strict GraphQL/server Clippy and exact format passed, and independent Astra review is running. The host still needs the Phase 7 providers for the shared application launch. Evidence: `target/IMPL-06/graphql-full-profile-assembly/evidence/full-profile-takeover/`.
- Workstore normal staging verifies a sealed continuation and persists the exact suspended snapshot and attempt-bound evidence. Report authorization requires the staged snapshot and reconciliation requires the same packet. The focused Workstore suite passed eleven tests and the full Lean build passed 144 jobs. The aggregate suite reached 492 tests and found seven Handover fixture failures because setup did not stage the newly required evidence. The fixture migration preserves production checks and the legacy failure case. Evidence: `target/IMPL-06/handover-suspension-evidence/` and `target/IMPL-06/phase6-regression-audit/full-profile-current/nextest-02.log`.

### 2026-12-01 — S1 execution local provider integration (partial)

- [ ] Added an opt-in local route publisher admission path shared by launch and resume, with a recovery witness marker and placed-dispatch rejection. This partial implementation has not received behavioral verification.
- [ ] The requested authenticated `workflowExecution` assertion of the committed message cannot be expressed: its current projection exposes transition labels and execution IDs only, and `execution/read.rs` is outside this dispatch's write scope while schema changes are excluded. Clarify an authorized projection seam or accept an owner-scoped reopened SQLite message assertion, then implement the real fixture, resume and denial regressions, and pinned locked offline gates. Evidence: `target/IMPL-06/graphql-execution-local-provider/evidence/P6-S1-EXECUTION-LOCAL-PROVIDER/`. Formal reviews and workflow finalization remain downstream.

### 2026-12-01 — S1 sequential rerun core partial

- [ ] Extracted the sequential execution loop for reuse; the rerun entry, safe input/history carry and required SQLite regression remain incomplete. The session store exposes only separate load/save operations, with no atomic source-validation and accepted-history import contract. Resume after the session and SQLite owners provide that seam or the accepted design narrows the requirement. Evidence: `target/IMPL-06/execution-rerun-core/evidence/P6-S1-EXECUTION-RERUN-CORE/`. S1 and formal review remain in progress.

### 2026-12-01 — S1 bound durable suspension publication

- [x] Bound terminal and durable suspension publication to the registered task, attempt, session, host and fence under the runtime evidence lock. The suspension publisher reads only the live Workstore candidate and rejects unavailable evidence opaquely.
- [x] Real staged SQLite reopen and runner fixtures cover successful publication, identity mismatches, expiry, missing evidence and retirement. Locked offline GraphQL handover tests passed 16/16, Workstore report tests passed 11/11, and scoped strict Clippy and selected-file formatting passed. Evidence: `target/IMPL-06/handover-publish-durable-suspension-bound/evidence/P6-S1-HANDOVER-BOUND-SUSPENSION/`.
- Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 full-profile verification

- [x] Reverified full-composer profile SDL, per-root scope admission, trusted-local Read and Operate principal propagation, all-operation denial, and HTTP principal separation. The GraphQL, server, work, SQLite store, and registry aggregate passed 495/495; strict GraphQL/server Clippy and selected-file formatting passed. Evidence: `target/IMPL-06/graphql-full-profile-reviewed-gates/evidence/P6-S1-FULL-PROFILE-ASSEMBLY/`.
- Formal test-integrity and adversarial review remain downstream; Phase 7 provider wiring remains separately scoped.

### 2026-12-01 — S1 local provider owner snapshot continuation

- [x] A real dispatcher regression exercises GraphQL execution and selected labels, same-destination alternate routing on resume, owner denial, immutable local-route witness, and an independently reopened owner-scoped SQLite message. The isolated execution schema fixture passed 6/6 locked offline Nextest tests, strict scoped Clippy, selected-file formatting and the 1000-line limit. Evidence: `target/IMPL-06/graphql-execution-local-provider-owner-snapshot/evidence/P6-S1-EXECUTION-LOCAL-PROVIDER/`.
- [ ] The required production composed GraphQL host regression remains incomplete: the reusable full-profile fixture is private to `crates/services/noko-server/tests/phase6_domains_http.rs` and its submodule, outside this dispatch's authorized write paths. Authorize an injection change there or a reusable fixture seam, then run the composed-host regression and final gates. Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 rerun atomic history partial

- [ ] Added a typed rerun store seam and SQLite immediate transaction that rechecks the immediate source and owner, rejects destination collisions, and creates an owner-bound destination. Reopened SQLite fixtures exercise history persistence and append, ownership, collision, source mutation and pruning, corruption and rollback. Verification is recorded under `target/IMPL-06/execution-rerun-atomic-history/evidence/P6-S1-EXECUTION-RERUN-CORE/`.
- [ ] Recursive imported history can depend on ancestor snapshots; the seam does not fence their mutation or pruning. Define the complete ancestor read set and its ownership policy, then atomically revalidate it. The runner must validate target, reachability, recorded inbox, carried inputs and lineage, and reconstruct and verify all four workflow, payload, input and variables SHA-256 commitments before import. Complete that caller contract and rerun the scoped gates. S1 remains in progress; formal review and workflow finalization are downstream.

### 2026-12-01 — S1 full-profile attribution and local routes follow-up

- [x] Bound bearer and browser callbacks to their originating HTTP requests, with exact root, principal, scope, and trust checks and explicit swapped-caller and wrong-scope rejection. Earlier moving-tree focused and aggregate tests passed 2/2 and 500/500 before formatting.
- [ ] The composed-host local-route fixture requires direct server test dependencies on `noko-runner` and `noko-session`; the server manifest is outside the assigned write paths. Authorize those dev-dependencies, then implement the real driver and reopened owner-scoped SQLite assertions.
- [ ] Final-source aggregate and strict Clippy must be rerun after concurrent SQLite rerun changes settle; the moving-tree run found two rerun-history failures and compilation errors. Concurrent changes also altered both server fixture files during verification. Evidence: `target/IMPL-06/graphql-full-profile-attribution-and-local-routes/evidence/P6-S1-FULL-PROFILE-ASSEMBLY/`. Independent review and workflow finalization remain downstream.

### 2026-12-01 — S1 rerun transitive storage fence

- [x] Added typed imported-execution provenance and an explicit complete ancestor read set. SQLite revalidates owner, immutable workflow name and identity, exact snapshots, selected provenance closure and destination lineage in the same immediate transaction as owner-bound creation. Reopened SQLite tests cover transitive mutation, pruning, ownership, rollback, legacy data and valid import. Locked offline Nextest passed 88 tests; scoped strict Clippy, selected-file rustfmt and LOC checks passed. Evidence: `target/IMPL-06/execution-rerun-ancestor-fencing/evidence/P6-S1-EXECUTION-RERUN-CORE/`.
- [ ] The separately scoped runner caller must select and validate the preserved prefix, reconstruct and validate the workflow, payload, input and variables SHA-256 commitments, and pass exact source/ancestor snapshots and preservation mode to the storage seam. S1 integration, formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 rerun preparation partial

- Added a read-only validated-workflow reachability helper; runner execution remains fail-closed. Preparation, accepted inbox selection, review replay, historical commitments and regression fixtures remain incomplete. Existing production snapshots omit historical resolved inputs, workflow/payload operands and fanout groups; authoritative replay needs those records and the separately owned session/store integration.
- Scoped verification remains pending; evidence and edit intentions: `target/IMPL-06/execution-rerun-preparation/evidence/P6-S1-EXECUTION-RERUN-CORE/`. S1 and formal review remain in progress.

### 2026-12-01 — S1 composed local execution HTTP verification

- [x] Added a real full-provider HTTP loopback fixture with SQLite execution and dispatch, authenticated owner and wrong-owner checks, exact GraphQL transition labels, and independently reopened successor-message assertions. Existing request-local attribution remains intact.
- [x] Locked offline GraphQL/server/work/store/registry Nextest passed 508/508, strict GraphQL/server all-target Clippy and selected Rust formatting passed; source hashes and line counts are recorded under `target/IMPL-06/graphql-composed-local-routing/evidence/P6-S1-FULL-PROFILE-ASSEMBLY/`. These gates ran on the moving shared tree.
- Formal independent review and workflow finalization remain downstream.

### 2026-12-01 — S1 validated execution overrides blocked

- [ ] Stall recovery cannot yet reach the actual watchdog: runner preflight validates the request, while the host-built opaque monitored driver owns the resolved policy. Provide an authorized policy-aware driver construction and verification seam before accepting the override; the assigned paths do not own the runner or host integration. No source changes or behavioral verification were completed. Evidence: `target/IMPL-06/graphql-execution-validated-overrides/evidence/P6-S1-EXECUTION-VALIDATED-OVERRIDES/`. S1 remains in progress.

### 2026-12-01 — S1 watchdog override draft

- [ ] Added a concrete per-step monitored policy seam and draft GraphQL launch/recovery witnesses. Runtime verification remains incomplete: the watchdog fixture timed out because its test adapter did not honor cancellation, and the filesystem reached capacity. Repair the fixture, then rerun scoped locked offline Nextest, strict Clippy, selected formatting and LOC. Evidence: `target/IMPL-06/graphql-execution-watchdog-policy/evidence/P6-S1-EXECUTION-VALIDATED-OVERRIDES/`. S1 and formal review remain pending.

### 2026-12-01 — S1 authoritative rerun capture partial

- [x] Captured ordered inbox IDs and four canonical commitments for production projection dispatch without duplicating raw input; preserved stall lineage. Added fail-closed history verification and atomic preserved-prefix import with SQLite reopen, legacy, ordering, mismatch and transitive provenance regressions. Evidence: `target/IMPL-06/execution-rerun-authoritative-capture/evidence/P6-S1-EXECUTION-RERUN-CORE/`.
- [ ] Full rerun entry and exact review-finding variable replay remain incomplete: the session snapshot does not expose the source-wide persisted findings required by the reference replay. Other dispatch routes without trusted exact input evidence remain unavailable for preservation. S1 remains in progress; formal review and workflow finalization are downstream.

S1 watchdog override draft verification update: the fixture was repaired; final scoped locked offline Nextest passed 2 GraphQL and 3 runner tests, strict Clippy, selected-file formatting and LOC passed. Owner-bound recovery and repeated-node policies are covered. `maxLoopIterations` remains unsupported because real loop enforcement is absent. Evidence: `target/IMPL-06/graphql-execution-watchdog-policy/evidence/P6-S1-EXECUTION-VALIDATED-OVERRIDES/`. Formal review and Phase 7 Bot authority remain pending.

### 2026-12-01 — S1 runtime cancellation bridge blocked

- [ ] The live cancellation bridge and behavioral verification remain incomplete. The immediate provider callback precedes durable request commit, so signaling there can survive rollback; runner terminal persistence precedes its observer, so observer-only revocation cannot fence an already-settled run. A runner/store-owned settlement and committed-admission delivery seam is required before a safe connection can be verified. Existing disk fixtures also call the fixture-only acknowledgement and require an authorized migration.
- No Rust source was changed. Boundary inspection evidence: `target/IMPL-06/handover-runtime-cancellation-bridge/evidence/P6-S1-HANDOVER-RUNTIME-CANCELLATION/`. Scoped Nextest, Clippy, formatting and LOC remain pending. Formal review and workflow finalization are downstream.

### 2026-12-01 — S1 rerun review findings partial

- [x] Added pure upstream-compatible finding extraction and replay formatting, with a synthetic selection and serialization fixture. Locked offline session/workflow Nextest passed 128/128; scoped strict Clippy, selected formatting and LOC passed on the moving shared tree. Evidence and edit intentions: `target/IMPL-06/execution-rerun-review-findings/evidence/P6-S1-RERUN-REVIEW-FINDINGS/`.
- [ ] Durable source-wide findings and legacy snapshot controls remain incomplete. Existing snapshots do not bind the authoritative workflow definition and gate acceptance to persisted executions; arbitrary message fields or matching workflow IDs cannot establish provenance. Provide a host-owned durable stream and atomic accepted-review publisher at `crates/core/noko-runner/src/runner/execution.rs`, with authorized session/store integration, then verify replay and persistence. Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 watchdog override review repair

- [x] Added an independent override marker and fail-closed recovery when the policy witness is deleted; retained genuine legacy resume. Real watchdog tests now independently exercise both repeated-node thresholds, owner-bound recovery, and deletion without dispatch. Scoped locked offline GraphQL Nextest passed 9/9, runner Nextest passed 3/3, strict Clippy and selected formatting passed. Evidence: `target/IMPL-06/graphql-execution-watchdog-policy/evidence/P6-S1-EXECUTION-VALIDATED-OVERRIDES/`. Independent review and Phase 7 Bot authority remain downstream.

### 2026-12-01 — S1 committed cancellation admission (verification blocked)

- [ ] Added a committed, read-only Workstore admission snapshot and SQLite denial fixtures; final locked offline Nextest and strict Clippy are blocked before compilation by the shared workspace manifest/lockfile inconsistency. Reconcile the centrally owned Cargo.lock and manifests, then rerun both gates. Selected-file formatting and LOC checks passed. Evidence: `target/IMPL-06/handover-committed-cancellation-evidence/evidence/P6-S1-HANDOVER-COMMITTED-CANCELLATION/`.
- [ ] Runtime integration must serialize the fresh committed admission and actual signal with attempt retirement, fencing and terminal settlement, release SQLite before signaling, and acknowledge only actual settlement. The full bridge and independent review remain downstream.

### 2026-12-01 — S1 committed live cancellation bridge partial

- [x] Persist request intent before committed-admission delivery, fence the exact live runtime against retirement and terminal persistence, remove fixture-only cancellation acknowledgement, and migrate fixtures to the launch protocol. Cancelled snapshots from an actual delivery use the explicit SQLite cancellation-settlement operation.
- [ ] The settlement-race regression exposes a runner that chooses completion before delivery but attempts terminal persistence after cancellation intent commits; the SQLite guard returns `CancellationPending`. A runner-owned handling seam in `crates/core/noko-runner/src/runner/execution.rs` or an approved equivalent is needed; this path is outside this dispatch's write scope. Preserve the regression and rerun all scoped gates after repair. Evidence: `target/IMPL-06/handover-runtime-delivery-protocol/evidence/P6-S1-HANDOVER-RUNTIME-CANCELLATION/`. Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 production GraphQL ordinary rerun

- [x] Connected owner-bound ordinary reruns to trusted witness validation, SQLite source compare-and-swap, the validated sequential runner, runtime cancellation, and separate family and recovery lineage. Real GraphQL/SQLite tests cover authorization, source immutability, monitored cancellation, and route/watchdog witness preservation.
- [x] Scoped locked offline focused tests and five-package aggregate, strict Clippy, selected formatting, and LOC passed; evidence: `target/IMPL-06/graphql-execution-rerun-production/evidence/P6-S1-EXECUTION-RERUN-GRAPHQL/`. Formal review and workflow finalization remain downstream.
- Source review-finding replay remains unavailable without authoritative persisted gate provenance; unsupported graph and evidence cases fail closed.
- [ ] Verification correction: the passing aggregate and Clippy preceded the manager-session compatibility repair. Final-source locked offline tests and Clippy are blocked before compilation by centrally owned workspace manifest/lockfile inconsistency; reconcile Cargo.lock and rerun all required gates. Selected-file formatting and LOC passed.

### 2026-12-01 — S1 Handover terminal settlement race partial

- [x] Serialized runtime request admission, committed delivery and terminal settlement under the attempt gate; actual delivered cancellation reconciles durable and returned terminal snapshots. Scoped locked offline Nextest passed 30/30; strict Clippy, selected formatting and LOC passed. Evidence: `target/IMPL-06/handover-terminal-settlement-race/evidence/P6-S1-HANDOVER-TERMINAL-RACE/`.
- [ ] Unavailable or retired delivery can still leave `Runner(Store(CancellationPending))` without recovery. Provide an authorized runner-owned recovery seam or equivalent, then verify it. Add deterministic contested-gate barrier tests for both orderings; current fixtures establish sequential ordering only. Formal review and workflow finalization remain downstream.

### 2026-12-01 — Independent Handover and rerun verification

- [x] Reconciled the shared lockfile and independently verified the manager-session compatibility changes alongside Handover. Locked offline Nextest passed all 307 tests across GraphQL, server, runner, and SQLite, and strict Clippy passed for the same packages.
- [x] Both settlement orderings passed 20 stress iterations each. Logs are in `target/IMPL-06/phase6-regression-audit/lock-reconciliation/`.
- [ ] Recovery when immediate cancellation was committed but delivery is unavailable or retired still needs separate implementation and verification.

### 2026-12-01 — S1 runner terminal settlement investigation

- [ ] Unavailable or retired immediate-cancellation delivery remains unresolved: the generic session store exposes no attempt-bound delivery or bounded replay interface, and the SQLite pending guard must remain intact. The existing live runtime gate handles only verified delivered cancellation. Provide an authorized recovery lifecycle and interface, then add deterministic contested-order GraphQL/SQLite tests and rerun the assigned gates. Evidence: `target/IMPL-06/handover-runner-terminal-settlement/evidence/P6-S1-HANDOVER-RUNNER-SETTLEMENT/`.

### 2026-12-01 — Independent expired-owner verification

- [x] Verified the authenticated host entry point and exact SQLite lease and request disposition with all 220 locked offline Workstore, GraphQL, and SQLite tests passing. Strict Clippy passed with no warnings for the same packages.
- [x] Added a Lean model for strict expiry, exact binding, transaction rollback, and committed fence advancement. The Phase 6 formal build passed all 144 jobs. Logs are in `target/IMPL-06/phase6-regression-audit/`.
- [ ] Independent Riela review and local reconciliation orchestration still need verification.

### 2026-12-01 — S1 authenticated handover owner loss

- [x] Added a host-authorized, attempt-bound expired-owner reconciliation entry point and transactional Workstore operation. Exact request, identity, placement, fence and strict lease expiry checks guard supersession, ordinary session settlement, fencing and retained owner-loss evidence. SQLite tests cover reopen, denied inputs, expiry boundary, ordinary guard and rollback of journal and flags.
- [x] Locked offline focused Nextest passed 2 Workstore and 10 GraphQL tests; scoped strict Clippy, selected Rust formatting and LOC checks passed. Evidence: `target/IMPL-06/handover-authenticated-owner-loss/evidence/P6-S1-HANDOVER-AUTHENTICATED-OWNER-LOSS/`. Verification ran on the shared working tree.
- [ ] Local orchestration and CLI invocation of the new entry point remain future wiring; formal independent review and workflow finalization remain downstream.

### 2026-12-01 — S1 accepted review provenance blocked

- [ ] Source-wide review replay requires atomic validation of imported finding ancestors outside the selected prefix. The SQLite rerun transaction currently rejects unused ancestor snapshots; its repair is outside this dispatch’s write paths. Resume after an authorized store seam fences the complete finding read set, then implement and verify publication and both rerun paths. Evidence: `target/IMPL-06/execution-rerun-accepted-review-provenance/evidence/P6-S1-RERUN-ACCEPTED-REVIEW-PROVENANCE/`. Formal review remains downstream.

### 2026-12-01 — S1 review ancestry and provenance ownership boundary

- [ ] Review replay, separate exact review ancestry fencing, and end-to-end SQLite verification remain incomplete. An unused draft provenance accessor was added; it grants no authority. A trustworthy typed execution field requires updating out-of-scope execution constructors, or an atomic durable receipt requires authorized SQLite session persistence and schema changes. Authorize one of those seams before resuming. No package gates were run on the incomplete implementation. Evidence: `target/IMPL-06/execution-rerun-review-ancestor-validation/evidence/P6-S1-RERUN-REVIEW-ANCESTOR-VALIDATION/`. Formal review remains downstream.
- The unused draft accessor was subsequently removed after self-check; the session model matches its pre-edit snapshot.

### 2026-12-01 — S1 durable review receipt scope boundary

- [ ] Durable review receipt implementation and verification remain blocked: the generic `StepExecutionDriver::publish_step` default does not prove checked review acceptance. A default-deny acceptance signal must be emitted by `runner/local_routes.rs` and forwarded through `runner/dispatch.rs` and `dispatch/driver.rs`; these production paths are outside this dispatch's write scope. Authorize those paths and the necessary publication regression tests, or provide an equivalent trusted signal, before resuming. SQLite execution payload storage can carry a typed field without a schema generation. No Rust source was edited and required gates were not run. Evidence: `target/IMPL-06/execution-rerun-durable-review-receipts/evidence/P6-S1-RERUN-DURABLE-REVIEW-RECEIPTS/`. Formal review remains downstream.

### 2026-12-01 — Expired-owner delivery ordering review

- [x] Confirmed that the tightened authorization and persisted-outcome regressions pass in the 220-test Workstore, GraphQL, and SQLite run with strict Clippy.
- [ ] The adversarial review found that delivery and expired-owner fencing can run concurrently for the same attempt. Serialize both under the existing attempt gate and test both contested orderings, retaining recovery without a registered runtime.
- [x] Added Lean lemmas for the two serialized orderings. The integrated formal project passed all 154 build jobs. The lemmas model the shared gate, and the Rust integration tests still need to establish that the implementation uses it.

### 2026-12-01 — S1 trusted review publisher partial

- [ ] Added a draft independent review execution ancestry read set and a reopened SQLite fixture; publisher acceptance, source-wide replay, and behavioral verification remain incomplete. Existing callers currently provide an empty review read set.
- [ ] GraphQL has no preserve-history selector in `crates/services/noko-graphql/src/execution.rs`, outside this dispatch's authorized write paths. Authorize that input and necessary fixtures or specify an accepted existing selection contract before resuming. The focused SQLite test also stopped before execution on `crates/core/noko-memory/src/cache/admission.rs` compilation; its owner must repair it. Selected-file formatting requires correction. Evidence: `target/IMPL-06/execution-rerun-trusted-review-publisher/evidence/P6-S1-RERUN-TRUSTED-REVIEW-PUBLISHER/`. Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 owner-loss serialization

- [x] Owner-loss reconciliation holds the registered runtime attempt gate through the SQLite transaction, rejects mismatched bindings, and requests no cancellation delivery. Focused GraphQL tests passed 35/35, Workstore tests passed 2/2, and scoped strict Clippy and selected formatting passed. Evidence: `target/IMPL-06/handover-owner-loss-serialization/evidence/P6-S1-HANDOVER-OWNER-LOSS-SERIALIZATION/`.
- [ ] Strengthen registered-runtime contested-order tests to prove the contender reached the attempt mutex while the other operation held it; the current barriers observe host entry but scheduling can defer the mutex attempt. Formal review and workflow finalization remain downstream.

### 2026-12-01 — Independent Handover gate stress verification

- [x] Reconciliation now runs under the existing attempt gate shared with cancellation delivery. Both contested orderings passed 20 stress iterations each against the registered runtime and SQLite. The focused log is `target/IMPL-06/phase6-regression-audit/handover-owner-loss-contested-stress.log`.
- [ ] Close the remaining Riela review steps and verify the final combined worktree before merging.

### 2026-12-01 — Independent review receipt verification

- [x] The selected locked offline runner, GraphQL and SQLite suites passed all 19 tests. The tests include a checked publisher receipt surviving SQLite reopen and the review ancestry read set fencing an imported origin.
- [x] The `RerunReview` Lean model verifies receipt identity and requires both the retained-prefix and review ancestry read sets to remain exact. The complete formal build passed all 156 jobs.
- [ ] Verify that ordinary GraphQL and preserve-history runner reruns derive replay only from publisher-owned receipts. The proof assumes that authority. The current receipt accessor reads execution metadata, and the existing negative test uses a malformed receipt. Add coverage for a structurally valid receipt in legacy metadata and prove that ordinary store writes cannot manufacture it.

### 2026-12-01 — GraphQL review replay verification

- [x] Confirmed that ordinary `rerunSession` replays the checked review output for the selected destination step using the existing wire input. Both `execution_rerun` tests and scoped strict Clippy passed. The integration verifies that a relevant high finding survives and an unrelated low finding is omitted.
- [ ] The publisher-owned receipt storage boundary remains in scope for the follow-up. The GraphQL regression covers the positive path with the current receipt representation.

### 2026-12-01 — S1 accepted review replay and wire parity

- [x] Added typed, default-deny accepted-review publication and durable execution receipts, and replayed whole-source findings with exact source and ancestor fencing in both preserved runner reruns and ordinary GraphQL reruns. The four-field GraphQL input remains unchanged; the existing sequential validator now permits a completed target and later accepted review in a failed source.
- [x] Reopened SQLite, runner and GraphQL focused tests passed (15, 3, 1, 50 and 2 tests respectively); scoped strict Clippy, selected-file formatting and LOC checks passed. Evidence: `target/IMPL-06/execution-rerun-review-wire-parity/evidence/P6-S1-RERUN-REVIEW-WIRE-PARITY/`.
- Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 publisher-owned review receipts scope boundary

- [ ] Publisher-owned receipt storage remains incomplete: normal execution and recovery wrap SQLite in `crates/services/noko-graphql/src/execution/launch.rs` and `crates/services/noko-graphql/src/execution/recovery.rs`, respectively; neither is an authorized write path for forwarding the required atomic publication method. Authorize both adapters and any atomic fenced-store support identified during implementation, then implement and run the assigned SQLite, runner, GraphQL, Nextest, Clippy, formatting and LOC gates. No Rust source was changed. Evidence: `target/IMPL-06/execution-rerun-publisher-owned-receipts/evidence/P6-S1-RERUN-PUBLISHER-OWNED-RECEIPTS/`. Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 unrelated report lock order

- [x] Replaced absent-owner global-state reservation with stable configured-task gates shared by registration and registered runtime mutations, preserving exact identity revalidation through commit or rollback. The real SQLite regression exercises an unrelated first report, observed registration contention, commit and failure cleanup.
- [x] Locked offline focused GraphQL Nextest passed 37/37; Workstore orphan fencing passed 2/2; both registered race orders passed 20 iterations each; scoped strict Clippy, selected formatting and LOC checks passed on the shared tree. Evidence and source digests: `target/IMPL-06/handover-unrelated-report-lock-order/evidence/P6-S1-HANDOVER-REPORT-LOCK-ORDER/`.
- Formal test-integrity, adversarial and integration reviews and workflow finalization remain downstream.

### 2026-12-01 — Independent publisher receipt ancestry gate

- [x] All 16 SQLite rerun tests passed, including a newly added publisher receipt invalidating an earlier absence witness. The runner/GraphQL forwarding review remains open.

### 2026-12-01 — S1 publisher-owned review receipt forwarding

- [x] Separated review publication from ordinary snapshot writes, persisted accepted receipts atomically with runner completion, and forwarded the capability through owned, recovery, and fenced stores while retaining their existing gates. Replay resolves publisher-owned origin receipts and SQLite fences present and absent receipt bindings, including imported origins outside the retained prefix.
- [x] Locked offline focused runner, SQLite, GraphQL rerun, launch/recovery, and fenced-store tests passed 31/31; scoped strict Clippy, selected-file formatting, and LOC checks passed. Evidence and source digests: `target/IMPL-06/execution-rerun-publisher-store-forwarding/evidence/P6-S1-RERUN-PUBLISHER-STORE-FORWARDING/`.
- [ ] Formal integrity, adversarial and integration reviews, and workflow finalization remain downstream. Host-triggered cancellation during publication is exercised through the SQLite cancellation settlement API rather than a separate end-to-end host cancellation test.

### 2026-12-01 — S1 review receipt integrity revisions

- [x] Bound staged recovery to a durable publisher-owned session/execution witness; foreign ordinary-saved stages cannot publish, while genuine recovery resumes without redispatch.
- [x] Settled final review publication through the existing terminal gate; verified host cancellation and receipt-insert rollback/retry after SQLite reopen.
- [x] Added receipt-only outside-prefix CAS and chained GraphQL target regressions, preserving caller base values. Locked offline focused suites passed 34/34; strict Clippy, selected formatting and LOC checks passed. Evidence and source digests: `target/IMPL-06/execution-rerun-publisher-store-forwarding/evidence/P6-S1-RERUN-PUBLISHER-STORE-FORWARDING/`.
- [ ] Independent integrity, adversarial and integration review and workflow finalization remain downstream.

### Phase 6 server and GraphQL integration recheck (2026-12-01)

- [x] The first aggregate ran 208 tests and exposed an internal error in the final-review cancellation fixture. The corrected fixture and both GraphQL rerun tests passed independently. The subsequent aggregate passed all 208 tests. Logs: `target/IMPL-06/phase6-regression-audit/phase6-server-graphql-current.log`, `final-review-cancellation-recheck.log`, and `phase6-server-graphql-recheck.log`.
- [ ] Rerun publication remains under independent review. The implementation still includes a thread-local publication context, which requires replacement with the explicit transaction contract before final verification.
- [ ] The Handover Riela integration review shared a wave directory with unrelated concurrent workflow invocations. Later Phase 6 review runs use a unique workflow ID per invocation to separate this evidence. The Handover final review remains open.

### 2026-12-01 — S1 review identity and overlay key revisions

- [x] MemStore now rejects duplicate execution identities before stage witness comparison; a runner recovery regression covers ambiguous denial and genuine no-redispatch recovery.
- [x] GraphQL restores only review-owned overlay keys; a chained rerun regression preserves an unrelated routing value despite forged overlay metadata. Focused locked offline tests passed 5/5; strict Clippy, selected formatting and LOC checks passed. Evidence: `target/IMPL-06/execution-rerun-publisher-store-forwarding/evidence/P6-S1-RERUN-PUBLISHER-STORE-FORWARDING/`.
- [ ] Independent review and the separately recorded integration concern about the publication context remain open.

### 2026-12-01 — S1 preserved rerun overlay parity

- [x] Shared review-overlay base restoration and recording between preserved runner and ordinary GraphQL reruns, retaining caller values and absence across target changes. The mixed SQLite regression runs a receipt-backed preserved child, reopens the store, and verifies the next GraphQL target.
- [x] Locked offline runner and GraphQL focused suites passed 5/5; scoped strict Clippy, selected formatting and LOC checks passed. Evidence: `target/IMPL-06/execution-rerun-publisher-store-forwarding/evidence/P6-S1-RERUN-PUBLISHER-STORE-FORWARDING/`.
- [ ] Independent review and the separately recorded integration concern about the publication context remain open.

### 2026-12-01 — S1 explicit review publication transaction

- [x] Replaced thread-local publication with a borrowed explicit SQLite transaction parameter; forwarded it through owned, recovery and handover fenced stores, preserving cancellation settlement. Added disjoint-save coverage.
- [x] Locked offline SQLite rerun history passed 22 tests and runner review findings passed 3 tests; selected-file format and LOC checks passed. Evidence: `target/IMPL-06/execution-rerun-explicit-receipt-transaction/evidence/P6-S1-RERUN-EXPLICIT-RECEIPT-TRANSACTION/`.
- [ ] GraphQL linking failed with no disk space; free sufficient disk space and rerun GraphQL, Workstore and strict Clippy gates before implementation handoff. Independent review and workflow finalization remain downstream.

### Phase 6 explicit review transaction independent verification (2026-12-01)

- [x] Rechecked the explicit publication transaction after reclaiming generated compiler caches. The selected SQLite, runner, GraphQL and Workstore cases passed all 54 tests. Scoped strict Clippy passed across these crates and memory. Evidence: `target/IMPL-06/phase6-regression-audit/explicit-receipt-transaction-nextest.log` and `receipt-and-cache-strict-clippy.log`.
- [ ] Riela independent review is now running under an isolated workflow ID. The integration checkpoint and Phase 6 merge remain pending.

### 2026-12-01 — S1 explicit publication review rerun

- [x] Independent current-source review found no material issue in explicit transaction ownership, typed fallback, atomic receipt publication, cancellation settlement, original receipt revalidation, or rerun variable precedence. Locked offline focused Nextest passed 54/54 and scoped strict library Clippy passed. Evidence: `target/IMPL-06/execution-rerun-explicit-publication-review/evidence/P6-S1-RERUN-EXPLICIT-PUBLICATION-REVIEW/`.
- [ ] Formal integrity, adversarial and integration reviews and workflow finalization remain downstream.

### 2026-12-01 — S1 unfinished-source review replay admission

- [x] Addressed P6-RERUN-01: ordinary rerun admission rejects a newly applied review overlay from a Created or Running source before destination creation. The reopened SQLite/GraphQL regression verifies unchanged source and row counts, evidence-free rerun with caller feedback, and settled-source receipt replay.
- [x] Locked offline focused Nextest passed 54/54; scoped strict library Clippy and selected-file formatting passed. Evidence: `target/IMPL-06/execution-rerun-explicit-publication-review/evidence/P6-S1-RERUN-EXPLICIT-PUBLICATION-REVIEW/` (p6-rerun-01 logs and digests). Formal review and workflow finalization remain downstream.

### 2026-12-01 — S1 rerun review accepted

- [x] Riela accepted both test integrity and adversarial review after the unfinished-source repair, closing P6-RERUN-01. The separate integration review did not run before the workflow reached its configured step limit. Evidence: `target/IMPL-06/execution-rerun-explicit-publication-review/events.jsonl` (second test-integrity and adversarial executions).

### 2026-12-01 — Combined Server and GraphQL regression suite

- The locked offline Server and GraphQL suites passed all 208 tests with four test threads, including live-workspace composition fixtures, rerun admission, handover, and transport paths. Evidence: `target/IMPL-06/phase6-regression-audit/latest-server-graphql-nextest.log`.

### 2026-12-01 — S1 GraphQL loop allowance partial

- Implemented positive `maxLoopIterations` admission and reused the sequential runner's total budget for launch, recovery, and rerun. `maxSteps` retains precedence; trusted zero remains valid. The four other execution settings remain unsupported.
- Authenticated cyclic HTTP and GraphQL rerun regressions passed with locked offline selected targets. Evidence: `target/IMPL-06/graphql-loop-override-implementation/`.
- The initial two-copy implementation could not detect coordinated removal or editing. The durable admission follow-up below closes that gap.

### 2026-12-01 — S1 durable loop admission

- [x] Launch creates the immutable SQLite commitment atomically with owner and snapshot. Resume validates it at admission and again at the runner's load. Rerun rechecks and copies the exact commitment in the transaction that creates its destination. Genuine legacy rows still use the trusted default. Coordinated deletion or editing of the mutable markers, and changes to explicit step limits, fail recovery and rerun.
- [x] The locked offline SQLite history suite passed 28 tests. The scoped GraphQL suite passed 35 tests and strict Clippy. Independent verification passed 13 GraphQL tests covering launch, rerun, overrides, and the acceptance helper. The authenticated HTTP fixture verified the cyclic default, override, explicit `maxSteps` precedence, and invalid-input handling.
- [x] `mise run formal:verify` built all 162 Lean jobs. `NokoSpec.Services.ExecutionAdmission` models the typed acceptance rule, legacy default, marker removal, and explicit step limit precedence. The proof assumes the owner-bound store record supplied to the model. Evidence: `target/IMPL-06/phase6-regression-audit/graphql-loop-admission-0c8865d/`.
