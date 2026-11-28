# Phase 6 HTTP and GraphQL Server Implementation Plan

**Status**: Ready  
**Design Reference**: `design-docs/specs/design-server-cli-bots-ask.md` §§2, 7.2, 9, 11; `design-docs/specs/decisions.md` D1–D21  
**Created / Last Updated**: 2026-11-28

Implement executable HTTP and GraphQL surfaces plus telemetry and hooks. Pairing commit protocol and remote consumer identity verification belong to `p7-bots-pairing.md`; plugin lifecycle belongs to `p6-plugin-host-catalog.md`. This plan specifies the server-side seams. No production Rust is authored in this planning phase.

| Task | Deliverable | Depends on | Status |
|---|---|---|---|
| S1 | GraphQL schema, profiles, scope preflight | domain provider contracts, pairing ScopePolicy | NOT_STARTED |
| S2 | HTTP routing, security, assets and listener | S1, fsafe | NOT_STARTED |
| S3 | Key store and passkeys | fsafe, flock, pairing activation contract | NOT_STARTED |
| S4 | Worker and admission controller | distributed controller | NOT_STARTED |
| S5 | Telemetry and hook adapters | httpx, redact | NOT_STARTED |
| S6 | Integration and security tests | S1–S5 | NOT_STARTED |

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
