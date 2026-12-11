# Server, Sandbox, PublicWeb, Plugin Host (D20), Primary CLI, Bots, Pairing, and Ask Design

> D25 supersedes the legacy Ask, flat multi-bot CRUD, HTTP polling worker, `rp1.` pairing and paired-remote forwarding contracts in this document. Use the [Bot/Drone orchestration design](design-bot-drone-orchestration.md) and the [current execution schedule](../../impl-plans/SCHEDULE.md#d25-scope-and-merge-gate) for implementation. The retained server, sandbox, host and plugin contracts continue to apply.

This document specifies the Phase 6 and Phase 7 Rust architecture for **noko**: the HTTP/GraphQL server (`noko-server`, `noko-graphql`), observability and vendor hooks (`noko-telemetry`, `noko-hook`), OS/container sandbox and SSRF-guarded public web transport (`noko-sandbox`, `noko-publicweb`), the `herdr`-style manifest-and-subprocess plugin runtime and node adapters (`noko-plugin`, `noko-adapter`), event serving and native chat/relay sources (`noko-events`), the host-support layer and primary `noko` CLI (`noko-app-core`, root `noko` package), domain Bots and model/provider catalog (`noko-bot`, `noko-modelcatalog`), Pairing and Remotes (`noko-pairing`, `noko-remote`), conversational **Ask Noko** (`noko-ask`), and the five corresponding Lean 4 formal specification and proof modules under `formal/NokoSpec/Services/`.

**Binding Baselines**: [decisions.md](decisions.md) (`D1`-`D21`), [architecture.md](architecture.md) (§1-§7), [command.md](command.md) (§1-§7), [dependencies.md](dependencies.md), [design-lean-verification.md](design-lean-verification.md), [design-workflow-runner.md](design-workflow-runner.md), and [design-plugins-google-productivity.md](design-plugins-google-productivity.md).

**Read-Only Reference Baselines Audited**:
- `/Users/taco/gits/tacogips/vemna` (`design-docs/specs/{architecture,command,notes}.md`, `design-docs/references/riela-source/{services,cli-1,cli-2,cli-3,cli-4,delta-53f3a229}.md`, `design-docs/user-qa/qa-upstream-findings.md`, `impl-plans/{active,completed}/{p6-*,p7-*,p7b-*}.md`, `internal/{addon,bot,webcontract,webprojection}/`, `cmd/vmn/`).
- `/Users/taco/gits/tacogips/riela` (`Sources/{RielaServer,RielaGraphQL,RielaAddons,RielaAddonSupport,RielaEvents,RielaAdapters,CRielaPublicWeb,RielaCLI}/`).

---

## 1. Scope, Binding Rulings, and Architectural Boundaries

### 1.1 Binding Decisions Applied (`D1`-`D21`)

| Decision | Binding Effect on Phase 6 & Phase 7 Design |
|----------|--------------------------------------------|
| `D1`-`D13` | Preserve upstream capabilities and security boundaries: fail-closed auth/redirect/write-retry, secret redaction (`noko-redact`), symlink-safe pinned I/O (`noko-fsafe`), environment isolation in composition roots (`bins/*`), no `kaiba`/`monja` integrations (`kaiba/*` plugins, `/note` SPA namespace, `GET /note/register`, `--note-api`/`--note-root`), and zero `"gateway"` strings in user-facing CLI names, help text, error prose, SDL comments, or Homebrew descriptions (`D12`). |
| `D14` | Primary binary is `noko`; companion binaries/formulas are `noko-*`; desktop cask is `noko-app`; directories default to `~/.noko` / `<project>/.noko` / `${XDG_STATE_HOME:-~/.local/state}/noko/credentials` (with documented read-only fallback to `~/.riela`); environment variables use `NOKO_*` (with centralized composition-root fallback to `RIELA_*`). |
| `D15` & `D19` | Idiomatic, optimal Rust-native design (`axum`, `tower`, `async-graphql`, `webauthn-rs`, `reqwest`/`hyper`/`rustls`, `quick-xml`, `feed-rs`, `scraper`, `noko_cliargs::Scanner`, `tokio` structured concurrency, algebraic `enum` state machines, `thiserror`, `zeroize`) rather than literal Swift/Go porting. Drop Swift quirks (`swiftjson`, Foundation date-epoch quirks in new stores, `serve --help` exit-1 JSON quirk, 17 dead unexecutable GraphQL root fields) and Go quirks (`internal/` mirror, `context.Context` plumbing, `dlopen`/custom RPC addon worker). |
| `D16` | Apple macOS tools (`noko-apple`, `noko-apple-reader`) are standalone macOS CLI tools only and are **NEVER** built-in `noko` workflow plugins or registered in `noko-plugin` workflow ID resolution. |
| `D17` | Planning and Lean 4 specification phase only: zero production Rust edits in `src/` or `Cargo.toml`. All 5 Lean 4 modules under `formal/NokoSpec/Services/` wired through `formal/NokoSpec/Services.lean` and `formal/NokoSpec.lean` must pass `cd formal && lake build` (`-DwarningAsError=true`) with zero `sorry` and zero `admit` tactic usage. |
| `D18` | `noko` CLI (`workflow run`), GraphQL (`executeWorkflow`, session observability), and `noko-adapter` (`FollowUpSender` on in-process ACP sessions) expose and wire the built-in Node Stall Watchdog overrides and events. |
| `D20` | Rename `addon` to **`plugin`** throughout user-facing CLI, docs, configs, Rust crates/types, and Lean specs (accepting legacy `"addon"` / `riela/<name>` strictly at workflow JSON deserialization boundaries). Adopt **`herdr`-style manifest-and-subprocess plugins** (`noko-plugin.toml`, bounded subprocess execution with plugin root cwd and injected `NOKO_*` env vars, managed via `noko plugin {install,uninstall,update,link,unlink,enable,disable,list,config-dir,action,log}`). Eliminate custom addon RPC/ABI workers (`dlopen` and `vemna-addon-worker`). Maintain strict zero compile-time coupling between Layer 5 (`crates/services/*`) and Layer 3 (`crates/plugins/*`). |
| `D21` | Remediate every identified upstream defect in `riela` and `vemna` rather than porting bugs (full ledger in §11). |

### 1.2 Layer 5, Layer 6a, and Binary Crate Topology

```mermaid
flowchart TD
    subgraph L0["Layer 0: Foundation (crates/foundation/*)"]
        F["noko-fsafe, noko-flock, noko-httpx, noko-retry, noko-sqlitex, noko-procrun, noko-kinko, noko-cron, noko-routine, noko-cliargs, noko-jsengine, noko-regexpx, noko-redact, noko-clock, noko-buildinfo"]
    end
    subgraph L2["Layer 2: AI Agents"]
        AI["noko-ai-agents + noko-acp"]
    end
    subgraph L4["Layer 4: Workflow Core & Registry"]
        CORE["noko-workflow, noko-session, noko-store-sqlite, noko-runner, noko-loop, noko-distributed, noko-specialist, noko-observe, noko-surface, noko-memory, noko-history, noko-retention, noko-work, noko-registry, noko-pkgmanager"]
    end
    subgraph L5["Layer 5: Services (crates/services/*)"]
        TEL["noko-telemetry + noko-hook"]
        PW["noko-publicweb"]
        SB["noko-sandbox"]
        PL["noko-plugin (D20 manifest + subprocess + built-ins)"]
        AD["noko-adapter (NodeAdapter + FollowUpSender)"]
        EV["noko-events (contracts, serve, chat/cron/file/webhooky)"]
        MC["noko-modelcatalog"]
        BOT["noko-bot (records, activity, board, memory, jobs)"]
        PAIR["noko-pairing (address, identity, audit, scopes)"]
        REM["noko-remote (registry, transport, fanout)"]
        ASK["noko-ask (engine, tools, actions, mcp-server)"]
        GQL["noko-graphql (async-graphql schema & resolvers)"]
        SRV["noko-server (axum, passkeys, API keys, CSRF, static)"]
    end
    subgraph L6A["Layer 6a & Primary Binary"]
        APPCORE["noko-app-core (profiles, control.sock, plugin-api.sock, daemons, editor)"]
        CLI["root package (32 retained commands)"]
    end
    subgraph L3["Layer 3: Official Plugins (crates/plugins/*) — ZERO COMPILE-TIME EDGE FROM L5"]
        PLUGS["20 official plugins (noko-plugin.toml + bins/noko-*)"]
    end

    L5 --> L4
    L5 --> L0
    AD --> AI
    AD --> SB
    AD --> PL
    EV --> PL
    BOT --> MC
    REM --> PAIR
    ASK --> BOT
    ASK --> MC
    ASK --> REM
    GQL --> BOT
    GQL --> ASK
    GQL --> PAIR
    GQL --> REM
    GQL --> MC
    GQL --> EV
    SRV --> GQL
    SRV --> PAIR
    APPCORE --> SRV
    APPCORE --> EV
    APPCORE --> PL
    APPCORE --> AD
    CLI --> APPCORE
    PL -. "subprocess (noko-plugin.toml + NOKO_PLUGIN_*)" .-> PLUGS
```

**Compile-Time Isolation Invariants (Verified by `noko-archtest`)**:
1. Zero compile-time dependency from `crates/services/*`, `crates/app/*`, or the root `noko` package to `crates/plugins/*` (`D20`), and zero dependency from `crates/plugins/*` to `crates/core/*`, `crates/services/*`, or `crates/app/*`.
2. Zero ambient `std::env::var` / `std::env::vars` calls in any library crate under `crates/services/*` or `crates/app/*`; all environment reads enter through composition roots (the root `noko` package and `bins/noko-app`) via an explicit `EnvMap`.
3. `unsafe_code = "forbid"` inherited workspace-wide across every Phase 6 and Phase 7 crate (all POSIX fd-pinned I/O, locking, and process-group/ExtraFiles handling go through Layer 0 `noko-fsafe`, `noko-flock`, `noko-procrun`).
4. Every Rust source file remains below 1,000 lines, split cleanly by domain responsibility.

---

## 2. HTTP/GraphQL Server, Auth, Passkeys, Telemetry, and Hooks (`p6-server-http-graphql.md`)

### 2.1 `noko-graphql` (`async-graphql` Unified Executable Schema)

Rather than porting Swift's hand-written GraphQL parser/projector and 17 unexecutable stub fields, `noko-graphql` constructs a single strongly-typed `async-graphql::Schema<QueryRoot, MutationRoot, EmptySubscription>` backed by domain provider traits. Every one of the **93** upstream executable GraphQL root fields (30 queries, 63 mutations) from `riela` (`53f3a229`) is preserved with its exact root name and capability (zero dropped operations), plus **5** new `D20` plugin roots (2 queries, 3 mutations) for **98** total executable root fields (32 queries, 66 mutations):

In 1.0, resuming or recovering an instance-bound session requires the locally trusted principal. An API-key principal receives `scope_insufficient` and the session remains unchanged, even when the key has `Operate` scope.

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

**Key GraphQL Architectural Upgrades (D15, D19, D21)**:
1. **Zero Dead Stub Fields (`U-P7-04`)**: Every root field emitted by `noko graphql schema` has a real executable resolver in `noko-graphql`. The 17 upstream stub fields that had no document executor (`workflowInstances`, `workflowInstance`, `workflowSession`, `workflowSessions`, `sessionProgress`, `sessionHealth`, `loopEvidence`, `loopSessions`, `loopWorkflowStats`, `loopEvidenceDiff`, `managerSession`, `createWorkflowInstance`, `updateWorkflowInstance`, `deleteWorkflowInstance`, `sendManagerMessage`, `replayCommunication`, `retryCommunicationDelivery`) are NOT exposed as dead stubs.
2. **Pre-Execution All-Operations Scope Check**: Before executing any GraphQL document over HTTP, an authorization pre-hook parses the document and inspects the root fields of **all** operations in the document (not merely the selected operation) against the exhaustive `ScopePolicy` table (§7.2, `U-P7-05`), failing closed with `scope_insufficient` before invoking any resolver.
3. **Selected-Operation Envelope & Report Size Alignment (`W7-DES-01`)**: `POST /graphql` permits an HTTP transport envelope up to **`5 MiB` (`5_242_880` bytes)** (`413` above `5 MiB`) so valid `<= 4 MiB` (`4_194_304` byte) `reportAttempt` payloads plus GraphQL query/JSON wrapper overhead reach resolver validation cleanly. Inside GraphQL preflight (alongside all-operations scope validation), size enforcement inspects **strictly the resolved selected executable operation** (per GraphQL `operationName` rules, rejecting ambiguous multi-operation documents without a matching `operationName`):
   - The expanded `5 MiB` raw-body allowance applies **if and only if** the selected executable operation is a `Mutation` whose resolved root fields consist **solely** of `Mutation.reportAttempt` (any **mixed-root** selected operation combining `reportAttempt` with any other root field is restricted to the `2 MiB` cap).
   - An **unselected** operation containing `reportAttempt` NEVER widens the cap for the selected operation: any selected operation that is not `reportAttempt`-only is strictly capped at **`2 MiB` (`2_097_152` bytes)** (`413` / `PAYLOAD_TOO_LARGE`).
   - Inside `Mutation.reportAttempt`, the decoded report payload strictly enforces its **`4 MiB` (`4_194_304` byte)** limit (rejecting `> 4 MiB` payloads).

### 2.2 `noko-server` (`axum` + `tower` HTTP Server)

`noko-server` replaces Swift's hand-written POSIX/Network.framework HTTP/1.1 parser (`RielaLocalHTTPServer`) with an `axum` + `tower` + `hyper` server configured with strict transport hardening:

1. **Listener & Connection Limits**:
   - Binds validated IPv4/IPv6 literal or `localhost` (default `127.0.0.1:8787`, port `1..=65535`; ephemeral port `0` allowed in tests only).
   - Enforces `ConnectionLimits`: `max_connections` (default `128`, `>= 1`), `request_read_timeout` (default `15s`, clamped `[10ms, 300s]`), max header size `32 KiB` (`431`), and per-route request body limits (`413`): **`5 MiB`** transport cap on `POST /graphql` (with preflight **`2 MiB`** cap for any selected operation that is not `reportAttempt`-only, including mixed-root operations and documents where `reportAttempt` appears only in an unselected operation, and **`4 MiB`** decoded cap on `reportAttempt`), **`2 MiB`** on `/distributed/v1/worker` and generic `/api/v1/*` routes, **`64 KiB`** on `/api/v1/auth/*`, and **`4 KiB`** on `/api/v1/pairing/redeem`.
   - Rejects duplicate `Host` headers and invalid/non-normalized target paths containing NUL, `\`, `.`, or `..` segments before routing.
   - Injects mandatory security response headers via `tower` middleware on every response: `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, plus `Cache-Control: no-store` on all auth/pairing/worker endpoints. Every authenticated `POST /graphql` response also emits `X-Noko-Server-Id: <serverId>` (sourced from `server-identity.json`) and GraphQL `extensions.origin = { serverId, serverName }` for positive remote peer identity verification (§7.3).
   - Graceful shutdown drains in-flight handlers with cancellation propagation and returns `503 Server stopping` uniformly on macOS and Linux.

2. **Route Precedence and Mount Order (Security-Critical)**:
   ```text
   1. POST /api/v1/pairing/redeem          (mounted PRE-AUTH; no Origin header, JSON <= 4 KiB, per-IP rate limit, single-use secret)
   2. POST /distributed/v1/worker          (dedicated worker-purpose bearer token only; never accepts client keys or Origin)
   3. /api/v1/auth/*                       (WebAuthn passkey ceremonies, device login, logout, status; isolated rate buckets)
   4. GET  /healthz, /overview             (health/read-only status probes; serviceName = "noko")
   5. POST /graphql                        (machine bearer API-key auth OR authenticated browser passkey/local-CSRF session)
   6. /api/v1/*                            (web console & workflow editor API; excludes removed workflow-editor/generations and /note)
   7. Static SPA Asset Resolver            (optional --web-root; GET/HEAD only; excludes /api, /graphql, /healthz, /overview, /distributed; NEVER serves /note or /note/register)
   ```

   Every route normalizes percent-decoded paths BEFORE NUL/`.`/`..`/`\` rejection (closing upstream `/%00foo` bypass, `U-P6-09`) and unifies bearer prefix parsing (case-insensitive `Bearer ` scheme, exact UTF-8 byte cap `<= 256` / `<= 263` on worker route) and `Content-Type` media-type trimming.

3. **Request Security Gate & Ordered Bearer Dispatch (`WebRequestSecurity`, fixes `U-P6-03`, `W7-DES-02`)**:
   - Normalizes ASCII hostname case in `Host` comparison against configured `authority` (rejecting duplicate `Host` headers -> `403 invalid_host`).
   - For non-`GET`/`HEAD` browser requests: enforces exact `Origin == configured_origin` (`403 invalid_origin`), constant-time equality on `X-Noko-CSRF` (accepting legacy `X-Riela-CSRF` alias on wire interop; `403 invalid_csrf`), and trimmed `Content-Type` media type `application/json` (`415 json_content_type_required`). All rejection responses include `Cache-Control: no-store`.
   - **Ordered Native Bearer Token Dispatch (`POST /graphql` and `/api/v1/plugin/*`)**: Native machine requests (no `Origin`, no CSRF header, no profile header) bypass CSRF and run a strict two-stage bearer dispatch:
     1. **Stage 1 — Plugin Invocation Token Dispatch (`PluginInvocationRegistry`, checked FIRST)**: Ephemeral plugin invocation tokens carry the dedicated prefix **`noko_plg_`** (§4.4). Any request whose bearer token carries the `noko_plg_` prefix (or matches any active/revoked digest in `PluginInvocationRegistry`) is handled **exclusively** by `PluginInvocationRegistry`: an active, non-revoked token authenticates as `Principal::Plugin(ctx)` (enforcing `required_scope ∈ ctx.effective_scopes`, plugin-ID scoping, and **unconditional `403 Forbidden` denial of all owner-control operations**); an unknown, expired, or revoked `noko_plg_` token fails closed immediately with `401 Unauthorized` and **NEVER** falls through to `ApiKeyStore`, owner authority, or anonymous access.
     - Invocation GraphQL access requires explicit `plugin:read` for `plugin(id)` or `plugin:run` for `runPluginAction(id, ...)`, with `id` exactly equal to the invocation plugin ID. All operations are preflighted before effects and the live invocation and target are rechecked at dispatch. Other roots, introspection, plugin listing, and owner controls are forbidden; nested launches inherit the caller effective-scope ceiling.
     2. **Stage 2 — Scoped Client Key Dispatch (`ApiKeyStore`)**: Non-plugin bearer tokens (`noko_` / legacy `riela_`) authenticate strictly against `ApiKeyStore` (`Purpose::Client`), rejecting unauthenticated requests when `require_client_key == true`. When `require_client_key == false` and no bearer token is sent, the request is **never** silently promoted to `Admin` (`U-P7-09`); local anonymous access is constrained to an explicitly configured policy scope.
   - Sanitizes inherited request environment by stripping `NOKO_MANAGER_*`, `RIELA_MANAGER_*`, `NOKO_WORKFLOW_ID`, `NOKO_WORKFLOW_EXECUTION_ID`, and legacy `RIELA_WORKFLOW_*`.

4. **Static Asset Serving (`StaticAssetResolver`, fixes `U-P6-04`)**:
   - Opens files strictly through a `noko-fsafe::Root` pinned to `web_root` using per-component `openat(O_NOFOLLOW)` (eliminating symlink TOCTOU races and rejecting symlinks pointing outside or inside `web_root`).
   - Explicitly reserves service namespaces (`/api`, `/graphql`, `/healthz`, `/overview`, `/distributed`). `/note` and `GET /note/register` are completely absent (`D1`-`D13`).
   - Emits strict CSP (`default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'`), `Cache-Control: public, max-age=31536000, immutable` for content-hashed non-HTML assets, and `no-cache` for `index.html`.
   - Web asset search order: `--web-root`, `<bundle>/Web`, `<exe_dir>/../Resources/Web`, `<exe_dir>/Web`, `<exe_dir>/../share/noko/web` (fallback `share/riela/web`), `<cwd>/web/dist`.

5. **Scoped API Key Store (`ApiKeyStore`, fixes `U-P6-01`, `U-P6-05`)**:
   - Persisted at `~/.noko/nokoapp/api-auth/api-keys.json` behind `noko-fsafe::Root` (`0700` dir, `0600` regular owner-only atomic writes) and `noko-flock` (`api-keys.lock`).
   - Only SHA-256 hex digests cross the persistence boundary; raw tokens (`noko_<43-char-base64url>`, accepting legacy `riela_<43-char-base64url>` on authentication) are wrapped in `zeroize::Zeroizing<String>` and returned solely at issuance.
   - Purposes: `Client` (`worker_id == None`) and `Worker` (`worker_id == Some(non_empty)`). Disabling `require_client_key` NEVER disables worker authentication.
   - Scopes form a strict total order: `Read < Operate < Admin`. **Upstream fix (`U-P6-01`)**: every newly issued key MUST persist an explicit `scope`; legacy pre-scope records lacking a `scope` field default fail-closed to `Scope::Read` unless explicitly migrated by an operator command (never fail-open to `Admin`).
   - Every `ApiKeyRecord` persists an explicit shared activation state `activation: Provisional | Active | Revoked` (`W7-DES-05`; legacy records without `activation` map to `Active` iff `revoked_at.is_none()` and `Revoked` otherwise). Constant-time digest comparison scans without short-circuiting over all keys of matching purpose, admitting a key **if and only if** `activation == Active && revoked_at.is_none() && expires_at.map_or(true, |e| now < e)` — keeping `Provisional` grants strictly unusable across **all** live readers and restarts. `touch(id, now)` updates `last_used_at` at most once per 60s for active keys.

6. **WebAuthn Passkey Service (`PasskeyService`, built on `webauthn-rs`, fixes `U-P6-05`, `U-P6-10`)**:
   - Origin validation: `https://` for any valid host, or `http://` strictly for loopback (`localhost`, `127.0.0.1`, `[::1]`), no path/query/fragment/userinfo. Relying party name is `"Noko"` (`D14`/`D15`).
   - Durable store at `~/.noko/web-auth/credentials.json` (fallback `~/.riela/web-auth/credentials.json`) protected by `noko-fsafe` (`0700` dir, `O_NOFOLLOW`, `0600` atomic temp write + `fsync` + rename + dir `fsync`, eliminating upstream's symlink and pre-`chmod` world-readable window) + `noko-flock`. Enforces stored `origin` match (`503` on mismatch).
   - Invitation enrollment (`noko auth invite <user>`): trimmed UTF-8 `1..=100` bytes, no control chars, 900s TTL, max 256 live invitations, SHA-256 digest stored, single-use atomic consumption in registration finish. The invitation link is `<origin>/#invitation=<token>`; the fragment keeps the token out of server request logs and the enrollment page reads the `invitation` fragment key.
   - Ceremonies & isolated rate/capacity limits (`U-P6-10`): 300s TTL, single-use removal on finish, max 256 pending ceremonies (isolated from device starts), max 256 pending device codes (separate rate bucket so unauthenticated `POST /api/v1/auth/device/start` cannot starve passkey login/registration ceremonies), max 60 starts per rolling 60s window per bucket (`429`), max 32 credentials per user, max 1024 active sessions (8h TTL, bearer digest map), max 64 KiB body (`413`).
   - Strict WebAuthn checks: `UserVerification::Required`, `crossOrigin != true`, `topOrigin == None`, CBOR attestation depth `<= 16`, `id == base64url(rawId)`, `authData` credential ID match, backup flags (`backed_up => backup_eligible`, `backup_eligible == stored`), monotonic `sign_count` (clone warning -> `401`).
   - Live revocation invariant: `is_authenticated` re-verifies that the session's `credential_id` is still present, unrevoked, and its owning user is enabled; revoking a user disables the user, drops all pending invitations, and invalidates all active sessions immediately.

7. **Distributed Worker HTTP Router (`/distributed/v1/worker`)**:
   - Exact path match, `POST` only, no `Origin` header, `Authorization: Bearer <worker_token>` verified exclusively against `Purpose::Worker` records bound to configured worker IDs, JSON body `<= 2 MiB`.
   - Operations: `register`, `claim`, `renew`, `events` (only operation allowing `events` field), `complete`, `stopped`. Maps controller conflict errors (`stale_worker`, `stale_lease`, `conflicting_result`, `conflicting_job`) to `409 execution_conflict`, `unknown_job` to `404`, never leaks filesystem paths or credentials.

8. **Serving Controller & Admission Control**:
   - Manages daemon/serve reload generations, active session cancellation registry, and bounded JSONL admission control frames (`admission-close`, `admission-confirm`, `admission-open`, `admission-ack`, default 120s lease, 1 MiB frame cap) coordinating `noko serve` and `noko events serve`.

### 2.3 `noko-telemetry` and `noko-hook`

- **`noko-telemetry`**: OpenTelemetry OTLP/HTTP JSON exporter built on `noko-httpx` + `tracing` + `opentelemetry-otlp`, configured from `EnvMap` (`OTEL_SDK_DISABLED`, `OTEL_EXPORTER_OTLP_ENDPOINT`, `NOKO_OTEL_*` with `RIELA_OTEL_*` fallback). Default service names `noko-cli`, `noko-serve`, `noko-events-serve`, `noko-app`; bounded buffer (`max_buffer_records = 2048` default, dropping oldest and recording drop metrics); strict attribute allowlist + secret redaction (redacting any key/value matching `token|secret|password|authorization|cookie|api[_-]?key|session` and capping values to 256 chars); traceparent/tracestate/baggage propagation; EINTR/EPIPE-safe stream writers; `NoOp` and `InMemory` implementations for deterministic testing.
- **`noko-hook` (fixes `U-P7-10`)**: Unifies `HookVendor` across CLI and library to accept `codex`, `claude` (canonicalizing legacy `claude-code`), `cursor`, and `gemini` (fixing upstream's CLI-vs-library mismatch where `hook claude`/`hook cursor` always failed). Reads JSON hook payloads from stdin when no file argument is passed (requiring explicit `--dry-run` for synthetic test payloads), normalizes event names to the 34 canonical hook events, resolves active session/step context from injected `EnvMap`, scrubs secrets recursively (`depth <= 20`) via `noko-redact` before persisting (`NOKO_HOOK_CAPTURE_RAW`), and enforces `NOKO_HOOK_STRICT`.

---

## 3. Sandbox Isolation and PublicWeb SSRF Policy (`p6-sandbox-publicweb.md`)

### 3.1 `noko-sandbox` (Unified Strict OS & Container Confinement)

`noko-sandbox` eliminates the legacy permissive `SeatbeltSandbox` fallback (`U-P6-06`) and `/bin/sh` bwrap wrapper, providing three strict backends selected by `SandboxBackend` (`Auto | Seatbelt | Bubblewrap | Container`):

1. **Backend Selection (Fail-Closed)**:
   - `Auto` resolves to `Seatbelt` on macOS (`#[cfg(target_os = "macos")]`) and `Bubblewrap` on Linux (`#[cfg(target_os = "linux")]`), failing with `PolicyBlocked` on unsupported platforms or when the required backend executable (`/usr/bin/sandbox-exec`, `/usr/bin/bwrap` or `/bin/bwrap`) is unavailable.
   - `Container` routes exclusively to the OCI container executor (`container` / `docker` / `podman` per `NOKO_CONTAINER_RUNTIME`).
   - Sandbox isolation requested on a node or `noko sandbox run` **NEVER** silently falls back to unsandboxed execution (`U-P6-06`).

2. **Path, Credential, and Environment Invariants**:
   - Requires a non-empty `working_dir` resolved without traversing user-controlled symlinks (accepting macOS physical system aliases `/var -> /private/var`, `/tmp -> /private/tmp`, `/etc -> /private/etc`).
   - Rejects `/` in any read/write/credential root, rejects control characters (`< 0x20` or `0x7f`) in any embedded Seatbelt path literal, and enforces **strict disjointness**: no `credential_path` (neither its logical alias nor its physical resolved path) may overlap (`a == b || prefix(a, b) || prefix(b, a)`) with any writable root (`workspace`, `state_dir`, `home_dir`, or `write_paths`). Every credential path must exist and be mounted read-only.
   - Never inherits ambient process environment (`inherit_env = false`). Explicitly sets isolated `HOME`, `TMPDIR`, `TMP`, `TEMP` inside `state_dir`. Rejects reserved runtime/sandbox keys and any `LD_*` or `DYLD_*` loader variables (`PolicyBlocked`).
   - **Reserved Owner Path Exclusion Even Under Broad Workflow Mounts (`W7-DES-02`)**: `validateSandboxPolicy` defines the reserved host-owner path set `{ <app_root>/control.sock, <app_root>/operator, <app_root>/api-auth, ~/.noko/web-auth }` (`architecture.md` §3.7) and **rejects with `PolicyBlocked` before spawn** any command or plugin sandbox configuration whose `read_paths`, `write_paths`, `working_dir`, or `credential_paths` equals, is a descendant of, or is an ancestor of any reserved owner path (preventing broad mounts such as `$HOME` or `~/.noko` from exposing owner credentials or `control.sock`).

3. **Platform Backends & Scoped Plugin IPC Reachability (`W7-DES-02`)**:
   - **macOS Seatbelt**: Generates strict SBPL `(version 1) (deny default)` allowing `process-fork`, `process-exec`, `signal (target same-sandbox)`, `sysctl-read`, `file-read-metadata`, literal directory listing on exact ancestor paths (never blanket `(allow file-read*)`), explicit read/write subpaths, explicit `(deny file-write* (subpath <cred>))`, defense-in-depth `(deny file* ...)` + `(deny network-outbound (local unix-socket (literal "<control.sock>")))` over all reserved owner paths, `/dev/null` write, and (only when `network_policy == EgressAllowed`) `(allow network-outbound (remote ip))`, `mDNSResponder`, and minimal `trustd`/`configd` mach-lookup (never blanket `(allow mach-lookup)`). Under the **Plugin IPC Profile**, Seatbelt additionally emits ONLY `(allow network-outbound (local unix-socket (literal "<canonical plugin-api.sock>")))` so confined plugins reach `<app_root>/plugin/plugin-api.sock` while `<app_root>/control.sock` remains unreachable.
   - **Linux Bubblewrap + Classic BPF Seccomp**: Launches `bwrap` directly via `noko-procrun` argv-only (`--die-with-parent --new-session --unshare-all --unshare-user --disable-userns --assert-userns-disabled --cap-drop ALL`, optional `--share-net`, `--proc /proc --dev /dev --tmpfs /tmp`, `--ro-bind` system/read/credential roots, `--bind` write roots, `--chdir <workspace>`, `--seccomp 3 -- <exe> <args...>`). The cleaned classic BPF socket filter (native-endian `sock_filter` for `aarch64` / `x86_64`, removing upstream's unreachable instruction 18, killing foreign ABI, returning `EPERM` on x32 ABI and all three `io_uring` syscalls `425`/`426`/`427`) is passed directly as `ExtraFiles` (`fd 3`) via `noko-procrun` with **zero `/bin/sh` invocation** (`U-P6-06`). Two explicit socket policies are supported:
     - *General Command Profile*: restricts `socket` to `AF_INET`/`AF_INET6` and `socketpair` to `AF_UNIX` + `SOCK_STREAM`.
     - *Plugin IPC Profile* (used whenever `NOKO_SOCKET_PATH` is injected): restricts `socket` to `{AF_INET, AF_INET6, AF_UNIX}` (`SOCK_STREAM` only for `AF_UNIX`) and `socketpair` to `AF_UNIX` + `SOCK_STREAM`, and bind-mounts **ONLY** the single file `<app_root>/plugin/plugin-api.sock` into the isolated mount namespace (`--bind <app_root>/plugin/plugin-api.sock <app_root>/plugin/plugin-api.sock`). Because `<app_root>/control.sock` is ALWAYS bound strictly as a filesystem pathname socket (NEVER a Linux abstract Unix socket) and is excluded from the mount namespace (along with `operator/`, `api-auth/`, and `web-auth/`), a confined Linux plugin can connect cleanly to `NOKO_SOCKET_PATH` even with `--share-net` while `control.sock` and all owner credentials remain completely unreachable.
   - **OCI Container Runtime**: Ephemeral container execution (`--rm`, dropped caps, read-only rootfs where supported, explicit volume mounts, memory/CPU/timeout limits, `NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB`, `NOKO_CONTAINER_MIN_FREE_MIB`, exit code `125` on container isolation guard failure). Under the Plugin IPC Profile, bind-mounts ONLY `<app_root>/plugin/plugin-api.sock` into the container namespace (never mounting any reserved owner path).

4. **Cross-Process Admission Pool, Credential Projection, and Node Worker**:
   - **Admission Pool**: Cross-process `noko-flock` slot pool (`admission.lock`, `capacity` `1..=64`, weight `1..=capacity`, wait timeout `1..=3600s`, 25ms poll, each slot opened independently without `dup`, minimum remaining deadline check).
   - **Credential Projection**: Stages permitted credential files into an ephemeral `0700` directory (`noko-credentials-<uuid>`) with `0400`/`0600` regular files verified via `noko-fsafe`, cleaned up deterministically on exit.
   - **In-Sandbox Node Worker**: Hidden `noko __noko-node-worker` (accepting legacy `__riela-node-worker` for container image compatibility), framing version-4 requests on stdin and version-2 JSONL records on stdout (`<= 64 MiB` per record), enforcing private `HOME` confinement and returning guest refusal exit code `112` on sandbox invariant violation.

5. **Binary-Level Plugin Execution Enforcement Inside Sandboxes (`D24`)**:
   - **Policy Specification (`SandboxPluginBinaryPolicy`)**: Configured in owner-controlled `~/.noko/config.toml` (`[sandbox.plugins]`) and optionally narrowed per workflow/node (`sandbox.plugins` or CLI `--sandbox-allow-plugin-bin` / `--sandbox-deny-plugin-bin` / `--sandbox-plugin-max-tier`):
     - `allowed_executables: Option<Vec<String>>` (when `Some`, default-deny every plugin binary not listed, e.g. `["noko-x-reader"]`).
     - `denied_executables: Vec<String>` (explicit denylist, e.g. `["noko-x-writer"]`; always wins over `allowed_executables`).
     - `max_tier: Option<PluginTier>` (`read | write | admin`; e.g. `max_tier = "read"` permits only read-tier plugin executables and forbids all write/sender/draft/deleter/admin binaries).
     - **Monotonic Merge**: Effective policy is `env_policy ∩ node_policy`. A workflow/node can only further restrict and can NEVER widen or re-allow a plugin binary or tier denied by the host/environment.
   - **OS & Mount-Level Enforcement (Physically Unexecutable Forbidden Binaries)**:
     - **Linux Bubblewrap & OCI Container**: Host plugin directories (`~/.noko/plugins/installed/`, `.noko/plugins/`, and host `noko-*` plugin binary directories) are NEVER mounted into the sandbox. `noko-sandbox` synthesizes a read-only (`0555`) plugin bin projection containing ONLY the `O_NOFOLLOW`-resolved canonical executables permitted by the merged policy (e.g., ONLY `noko-x-reader`), mounted read-only into the sandbox; forbidden binaries (`noko-x-writer`) are absent from the mount namespace (`ENOENT` on `execve`). Writable mounts (`workspace`, `TMPDIR`, `state_dir`) are mounted `noexec` where supported to prevent downloading or copying a forbidden binary into a writable path and executing it.
     - **Apple Container**: Plugin IPC and plugin binary projection remain unavailable. A workspace or other admitted mount containing a D24-protected path is allowed only if an empty, read-only staged directory shadows each protected subtree at the same guest path; the guest must never see host plugin storage. A mount equal to or inside a protected subtree remains forbidden. If the runtime cannot mount a shadow over a subpath, use a filtered workspace snapshot excluding `.noko/` and settle writable outputs through the existing settlement; otherwise fail closed. Live qualification must prove the shadow is empty and cannot be written. Missing protected directories are created before launch with mode 0700 and effective-user ownership using no-follow descriptor-relative operations under the canonical mount root; they are shadowed just like existing directories. After the run, created and shadowed directories must remain unchanged, including emptiness for newly created directories. If a guest populates or replaces one, its contents are quarantined under the custody root, never plugin storage, the event is logged, and the run fails closed. The target directory is pinned and its identity checked before launch and after exit, but guest-side renames during execution remain a residual risk because the engine resolves nested mount targets by path. Read-only staging uses `fclonefileat` and fails closed when cloning is unavailable; it does not fall back to a pathname-based copy.
     - **macOS Seatbelt**: SBPL emits explicit `(deny process-exec (subpath "<plugins_root>"))`, `(deny file-read* (subpath "<plugins_root>"))`, and `(deny process-exec (regex #"/noko-[^/]+$"))` plus explicit `(deny process-exec (literal "<canonical-forbidden-bin>"))` for forbidden host binaries (e.g. `noko-x-writer` in `~/.noko/plugins/installed/`, `.noko/plugins/`, `/opt/homebrew/bin`, `/usr/local/bin`), and emits `(allow process-exec (literal "<canonical-allowed-bin>"))` + `(allow file-read* (literal "<canonical-allowed-bin>"))` ONLY for permitted plugin binaries, plus `(deny process-exec (subpath "<state_dir>"))` / writable staging dirs. Direct `execve` of `noko-x-writer` fails at the kernel boundary with `EPERM`.
     - **No Download-and-Exec Bypass**: Inside any sandbox, on-demand `plugin exec` auto-install is unconditionally disabled (`auto_install = false`), mounts exposing forbidden plugin binaries or `~/.noko/plugins/installed/` are rejected (subject to the Apple shadow rule above), and `noko-plugin` enforces the identical merged `SandboxPluginBinaryPolicy` before spawning any action or command.

### 3.2 `noko-publicweb` (Pure-Rust SSRF-Guarded Public Web Transport & Parser)

Replaces C `CRielaPublicWeb` (`libcurl` + `libxml2`, `U-P6-07`) with a single pure-Rust crate built atop `noko-httpx` (`reqwest`/`hyper`/`rustls`, `quick-xml`, `feed-rs`, `scraper`, `zeroize`). Distinct from Layer 3 `crates/plugins/web` (`noko-web` strategy learning & store).

1. **Single Authoritative Public-IP Classifier (`is_public_ip`, Identical Across HTTP Mode, Browser Mode & Lean)**:
   - **IPv4 rules**: Blocks all 15 non-public/special-purpose CIDRs: `0.0.0.0/8` (unspecified/this-network), `10.0.0.0/8` (RFC1918), `100.64.0.0/10` (CGNAT), `127.0.0.0/8` (loopback), `169.254.0.0/16` (link-local/metadata), `172.16.0.0/12` (RFC1918), `192.0.0.0/24` (IETF protocol assignments — **preserving strictly the two RFC 6890 globally-reachable anycast exceptions `192.0.0.9` and `192.0.0.10` per §12 C1**, and blocking all other addresses in `192.0.0.0/24`), `192.0.2.0/24` (TEST-NET-1), `192.88.99.0/24` (6to4 relay), `192.168.0.0/16` (RFC1918), `198.18.0.0/15` (benchmarking), `198.51.100.0/24` (TEST-NET-2), `203.0.113.0/24` (TEST-NET-3), `224.0.0.0/4` (multicast), and `240.0.0.0/4` (reserved/broadcast).
   - **IPv6 rules**: IPv4-mapped `::ffff:0:0/96` delegates strictly to IPv4 classification. All other IPv6 addresses are allowed **if and only if** inside global unicast `2000::/3` AND NOT in `2001::/23` (IETF protocol/Teredo/ORCHID/benchmarking), `2001:db8::/32` (documentation), `2002::/16` (6to4), or `3fff::/20` (documentation RFC 9637). Thus loopback (`::1`), unspecified (`::`), ULA (`fc00::/7`), link-local (`fe80::/10`), multicast (`ff00::/8`), and NAT64 (`64:ff9b::/96`) are all blocked by construction.

2. **All-Answers-Public DNS Resolution & Pinned Peer-IP Dialer**:
   - Bounded async DNS resolution behind a `tokio::sync::Semaphore` of capacity `8` (cancellable cleanly, replacing detached C pthreads `U-P6-07`).
   - Requires `1 <= addrs.len() <= 128` AND **every** resolved IP passes `is_public_ip` (if even one A/AAAA record is non-public, fail closed with `ErrBlockedDestination`).
   - Dials directly to the validated pinned IP on port `443` while preserving the original hostname for TLS SNI and certificate verification (`rustls`), and re-verifies the connected socket's `peer_addr()` matches the pinned public IP and port `443` before transmitting any HTTP bytes.
   - Transport constraints: `https://` only, port `443` only, no redirects (`RefuseRedirects` in transport; manual redirect loop in `read()`), no proxies (ignoring `HTTP_PROXY`/`HTTPS_PROXY`), no `.netrc`, no cookies, no ambient HTTP auth, connect timeout `min(remaining, 10s)`, overall timeout `1ms..=120s`, body cap `1..=8_000_000` bytes (default `2_000_000`), header cap `65_536` bytes.

3. **Destination Policy, Redirect Loop, Document/Feed Parsing & Mediated Browser Reader**:
   - `parse_destination`: URL `<= 4096` bytes, no control chars, `https` only, no userinfo, port absent or `443`, host `<= 253` bytes of `[A-Za-z0-9-.:]`, not equal to or subdomain of `blocked_hosts` (`<= 20` entries matching `^[a-z0-9.-]+$`), rejects hex/octal/shorthand legacy IPv4 spellings upfront (`0x7f000001`, `127.1`, `2130706433`) and requires canonical IP literals to pass `is_public_ip` (`U-P6-11`).
   - `read()`: allows only conditional headers (`if-none-match`, `if-modified-since`, at most 2, rejecting `\r`/`\n` inside the low-level transport boundary itself), performs at most **3** manual redirect hops (`301`/`302`/`303`/`307`/`308`), re-validating each resolved `Location` (`<= 4096` bytes) against `parse_destination`, `allowed_url_pattern` (bounded `noko-regexpx` wrapped `\A(?:<pat>)\z`, `<= 1024` bytes), and remaining deadline; accepts only HTTP `200` or `304` (clearing body on `304`).
   - **Single XML/HTML Entry Points**: `parse_xml` (`quick-xml`, `<= 8_000_000` bytes) **rejects any `<!DOCTYPE` or internal/external DTD subset** (preventing XXE/billion-laughs) and feeds `feed-rs` for RSS/Atom (`WebFeedDocument`). `parse_html` (`scraper`, `<= 8_000_000` bytes) extracts readable text, metadata, and JSON-LD publication dates.
   - **HTTP-then-Browser Reader with Enforced Egress Mediation (`U-P6-11`, `W7-DES-04`)**:
     - `mode: auto | http | browser` (`min_text_chars = 400`, `wait_ms = 1500`, `timeout_ms = 20_000`, `max_text_chars = 20_000`); browser fallback invokes the embedded Playwright bridge script staged into a `0700` dir (`0400` script) using `NOKO_PUBLIC_WEB_PYTHON` (fallback `RIELA_PUBLIC_WEB_PYTHON`), launched inside `noko-sandbox` with `network_policy = Denied` on the Chromium renderer/browser subprocess (or `offline = True` browser context + OS-level egress mediation) so the browser engine **cannot** perform direct unmediated network I/O.
     - **Exclusive Guarded Mediation**: Browser launches with `headless=True`, `chromium_sandbox=True`, `offline=True`, `service_workers="block"`, `accept_downloads=False`, Chromium flags `--disable-background-networking --disable-component-update --disable-domain-reliability --disable-sync --no-pings --dns-prefetch-disable --force-webrtc-ip-handling-policy=disable_non_proxied_udp`; init script disables `RTCPeerConnection`, `webkitRTCPeerConnection`, and `WebTransport`; `context.route_web_socket("**/*", close)` unconditionally blocks all WebSockets; `context.route("**/*", route_request)` aborts `image`/`media`/`font` and every non-`GET`/`HEAD` method (blocking untrusted page JS `POST`/mutations), strips `Set-Cookie`, and fulfills EVERY navigation, subresource, and redirect hop exclusively through the single guarded `noko-publicweb` fetch contract (identical `is_public_ip` + C1 rule, upfront hex/octal IPv4 rejection, `1..=128` all-answers-public DNS with bounded timeout, pinned port-443 TLS dial with post-connect `getpeername()` verification, `<= 3` redirect hops re-validating every hop, `<= 100` requests, `<= 20 MiB` total, `<= 2 MiB` per response).
   - **Fixed-Origin Discovery POST**: `discovery_exa` targets fixed origin `https://openrouter.ai/api/v1/chat/completions` with no caller-controlled URL/host/headers, no redirects, `<= 50_000` byte JSON body, `<= 500_000` byte response, and token validation (`1..=8192` printable ASCII `33..=126`) wrapped in `zeroize::Zeroizing` (`U-P6-07`).

---

## 4. `herdr`-Style Plugin Host, Catalog, and Adapters (`p6-plugin-host-catalog.md`)

### 4.1 `noko-plugin`: Declarative `noko-plugin.toml` Manifest Schema (`D20`)

Every external or official plugin is a directory containing `noko-plugin.toml` parsed strictly via `toml` + `serde` (rejecting unknown fields at strict schema sections, rejecting duplicate action/event/workflow IDs, and validating semver/platform/path constraints):

```toml
id = "gmail"                            # ^[a-z0-9][a-z0-9-]{0,62}$ ; reserved prefixes/ids rejected
name = "Gmail Official Plugin"          # non-empty <= 128 UTF-8 bytes, no control chars
version = "0.1.0"                       # valid SemVer
min_noko_version = "0.1.0"              # optional SemVer; host_version >= min_noko_version required
description = "Tier-isolated Gmail CLI and plugin actions"  # D12: no "gateway" in official plugins
platforms = ["macos-arm64", "macos-x64", "linux-arm64", "linux-x64"]  # optional; defaults to all

[[build]]                               # optional install/update build steps (skipped with --no-build)
command = "cargo"                       # argv-only executable (never shell)
args = ["build", "--release"]
timeout_seconds = 300                   # bounded 1..=1800

[[actions]]
name = "read"                           # unique within plugin: ^[a-z0-9][a-z0-9-]{0,62}$
executable = "noko-gmail-reader"        # pinned single executable (relative inside plugin root OR shipped noko-* binary name; no .. or shell)
args = ["graphql"]                      # optional fixed prefix argv
workflow_ids = ["noko/gmail-read", "riela/gmail-gateway-read", "riela/gmail-gateway-reader"]
host_scopes = []                        # default-deny empty []; explicit minimal scopes only (e.g. "kv:read", "kv:write", "events:emit:<src>")
sandbox = "auto"                        # mandatory confinement mode: auto | container | seatbelt | bubblewrap ("none" is rejected)
timeout_seconds = 120                   # bounded 1..=3600

[[commands]]                            # optional CLI command entries for `noko plugin exec <name> [args...]` (D23)
name = "gmail-reader"                   # unique within plugin & across enabled plugins: ^[a-z0-9][a-z0-9-]{0,62}$
executable = "noko-gmail-reader"        # pinned single executable; omitting [[commands]] marks plugin as not supporting `plugin exec`
args = []                               # optional fixed prefix argv
description = "Read-only Gmail CLI"     # optional summary for `noko plugin exec --list`
host_scopes = []                        # default-deny empty []
timeout_seconds = 120                   # optional bounded 1..=3600

[[events]]                              # optional reactive host-to-plugin event hooks
name = "on-session-complete"
on = ["session.completed"]              # subscribed host event kinds
mode = "oneshot"                       # default; stream requires source.stream
network = "none"                       # default-deny
env = []                               # explicit environment grants
executable = "noko-gmail-reader"
args = ["on-event"]
host_scopes = []
timeout_seconds = 60

[[events]]                              # webhooky relay stream hook
name = "relay"
on = ["source.stream"]
mode = "stream"
network = "egress"
env = ["WEBHOOKY_BASE_URL", "WEBHOOKY_API_KEY", "WEBHOOKY_API_SECRET"]
executable = "noko-webhooky"
args = ["stream"]
host_scopes = []
timeout_seconds = 3600
```

**Manifest Validation Rules (Formally Specified in `PluginSystem.lean`)**:
1. `id` matches `^[a-z0-9][a-z0-9-]{0,62}$`, never collides with reserved built-in namespaces or excluded prefixes (`apple*`, `kaiba*`, `monja*`, `noko`, `all`, `local`).
2. `platforms` (when present) must be non-empty, contain only valid platform tags, and include the current host platform for activation/execution.
3. `min_noko_version` (when present) must satisfy `host_version >= min_noko_version`.
4. All `[[actions]]`, `[[commands]]`, `[[events]]`, and `[[startup]]` names are unique per section (`^[a-z0-9][a-z0-9-]{0,62}$`); every `executable` is non-empty, contains no control characters, NUL, or `..` traversal, and resolves deterministically within the plugin root or approved binary directory.
5. Every `workflow_ids` entry is a valid single-token `<namespace>/<slug>` identifier and is unique across all enabled plugins. Custom namespaces are allowed (`D-P11-CUSTOM-NAMESPACE`); `noko/`, `riela/`, and `vemna/` remain governed by their canonical and compatibility rules, while `apple/` and `kaiba/` are reserved and rejected. Excluded Apple identifiers (including `noko/apple-*`, `riela/apple-*`, `riela/calendar-*`, and `riela/event-*`) remain forbidden (`D16`). For example, `foo/apple-x` is custom, whereas `apple/x` is reserved.
6. A plugin supports `noko plugin exec` (`cmd` mode) **if and only if** its manifest declares a non-empty `[[commands]]` list (`D23`). Every `[[commands]].name` must be a valid slug (`^[a-z0-9][a-z0-9-]{0,62}$`), unique within the manifest and across enabled/default plugins (duplicates fail closed with `AmbiguousBinding`), and MUST NOT match reserved/excluded prefixes (`apple*`, `kaiba*`, `monja*`) or exact reserved names (`noko`, `all`, `local`). Manifest executable basenames are resolved canonically with `O_NOFOLLOW` strictly within the pinned plugin generation root or approved `noko` binary directory — ambient `PATH` lookup is prohibited. `timeout_seconds` (when present) must be bounded `1..=3600` and caller overrides cannot exceed host limits.

7. Event hooks default to `mode = "oneshot"`, `network = "none"`, and an empty `env`; omitted defaults are not serialized, preserving existing digests. Stream mode requires exactly `on = ["source.stream"]` and a timeout in 1..=86400; oneshot hooks must not subscribe to `source.stream` and use 1..=3600. Environment grants have at most 32 unique names matching `^[A-Z][A-Z0-9_]{0,63}$`, subject to sandbox key validation; `PATH`, `HOME`, `TMPDIR`, `TMP`, `TEMP`, and the prefixes `NOKO_`, `LD_`, `DYLD_`, `RIELA_`, and `VEMNA_` are reserved.

### 4.2 Plugin Storage, Lifecycle State Machine, and CLI (`noko plugin`)

- **Storage Layout** (owner-only `0700` directories, `0600` metadata/logs via `noko-fsafe` + `noko-flock`):
  - Scope root: `<project>/.noko/plugins/` (`project`) or `~/.noko/plugins/` (`user`).
  - `registry.json`: atomic sorted-key JSON index of installed/linked plugins (`id`, `source_kind: Installed | Linked`, `source_uri`, `root_path`, `enabled: bool`, `installed_at`, `updated_at`, `manifest_digest`).
  - `installed/<id>/`: immutable copy for installed plugins (never copied for `Linked` plugins).
  - `config/<id>/` (`0700`): `NOKO_PLUGIN_CONFIG_DIR` (preserved across `update` and `uninstall` unless `--purge-state`).
  - `state/<id>/` (`0700`): `NOKO_PLUGIN_STATE_DIR` (preserved across `update` and `uninstall` unless `--purge-state`).
  - `logs/<id>/plugin.jsonl` (`0600`): bounded structured execution log for `[[startup]]`, `[[actions]]`, and `[[events]]` (tailed via `noko plugin log <id> [--follow] [--limit] [--since]`).
- **Lifecycle Transitions (`PluginLifecycle` in `PluginSystem.lean`)**:
  - `Absent -> Installed { enabled: true }` (`install`: validate manifest + platform + min version -> stage -> optional `[[build]]` -> atomic commit) or `Absent -> Linked { enabled: true }` (`link`: validate manifest at existing directory without copying).
  - `Installed | Linked`: `enable` sets `enabled = true`; `disable` sets `enabled = false` (stopping active `[[startup]]` processes); `update` refreshes `Installed` source, re-validates manifest, re-runs optional `[[build]]`, preserves `enabled` state and config/state dirs (rejected for `Linked` plugins).
  - `Installed -> Absent` (`uninstall`: stops `[[startup]]`, removes `installed/<id>/`, retains config/state unless `--purge-state`).
  - `Linked -> Absent` (`unlink`: stops `[[startup]]`, removes registry entry ONLY, NEVER deletes the linked source directory).

### 4.3 Deterministic Workflow Identifier Resolution & Anti-Escalation

When a workflow plugin node, `noko node run <id>`, or `noko rrun <id>` executes a single-token identifier:

1. **Exclusion & Normalization Gate**:
   - Reject `kaiba/*` and all 39 Apple identifiers (`D16`) immediately with `PluginResolutionError::ExcludedIdentifier` before inspecting manifests.
   - Normalize `riela/<name>` and `vemna/<name>` legacy prefixes and renamed aliases (`mail-gateway[-read]` -> `gmail-read`) into canonical lookup candidates.
2. **Resolution Order (Zero Ambiguity)**:
   - First check the **Built-in Runtime Plugin Table** (66 core/data/git/memory/kv/cache/routine/workflowops/media/publicweb/sdk-worker/persona/time/voice/home-assistant plugins in `noko-plugin`).
   - Otherwise search all **enabled** installed/linked plugins' `noko-plugin.toml` `[[actions]].workflow_ids`:
     - Exactly **1** match -> yields unique `(plugin_id, action_name, pinned_executable, declared_host_scopes)`.
     - **0** matches -> fail closed with `PluginResolutionError::NotFound` (or `Disabled` if present only on a disabled plugin).
     - **`>= 2`** matches -> fail closed with `PluginResolutionError::AmbiguousBinding` (never picks arbitrarily).
3. **Anti-Escalation Invariant**:
   - The resolved `pinned_executable` is fixed by the manifest `[[actions]]` entry BEFORE reading workflow variables, `--config`, `--env`, or `-- [args...]`.
   - Caller arguments can NEVER alter `executable`, select another action/tier binary (e.g., `noko/gmail-read` always spawns `noko-gmail-reader`, never `noko-gmail-sender`), or override reserved `NOKO_*` host variables.

#### 4.3.1 Unified Plugin Package Catalog, CLI Execution (`noko plugin exec`), Search/Download & Config Policy (`D23`)

Default official plugins and custom/third-party plugins share **one unified package management model** (`Available { auto_install_suppressed } | Installed { enabled, generation } | Linked { enabled }`) keyed by `InstallId = (scope, registry_id, plugin_id)` and immutable `ReleaseId = (registry_id, plugin_id, version, target, artifact_sha256)`. Official default plugins differ only in being pre-populated in the built-in `default` catalog (with reserved official IDs that custom registries cannot shadow):

1. **Authenticated Catalog, Search & Atomic Verified Download (`plugin search`, `plugin download`, `plugin install <id>`)**:
   - **Signed release metadata and enrollment**: Phase 7 accepts downloads only from a catalog enrolled in the user's `~/.noko/config.toml` under `[plugin.catalog]`, with a registry ID, URL and Ed25519 publisher keys; a project `[plugin.catalog]` is rejected. `NOKO_PLUGIN_REGISTRY_URL` overrides only the URL. Production downloads use HTTPS without redirects or downgrades (loopback HTTP is permitted for tests). The official embedded root anchor and publisher signing tool await release cutover (IMPL-10/11); shipped binaries are unaffected.
   - **`pluginRelease` statement**: Each package index entry carries `registryId`, `pluginId`, `version`, `target`, `manifestSHA256`, `archiveSHA256`, unsigned `catalogSerial`, the manifest text, and `signatures` with `keyId`, `algorithm`, and `signature`. Digests use `sha256:` followed by 64 lowercase hex digits; a key ID is the hex SHA-256 of the 32-byte enrolled Ed25519 key. At least one enrolled key must verify an Ed25519 signature over UTF-8 `noko-plugin-release-v1\n` followed by registry ID, plugin ID, version, target, manifest digest, archive digest, and decimal serial, each separated and terminated by `\n`. Reject control characters and mismatched registry, package, target, digest or signature. Persist the highest accepted catalog serial after successful installation and reject a lower serial.
   - **Admission before acquisition**: Verify the signed manifest and run command denial and admission checks before requesting the archive. Verify the archive digest, then re-read the materialized `noko-plugin.toml` as a bounded safe regular file, re-pin its digest to the signed manifest and verify its ID and version before committing; after install re-resolve and compare the command and evaluate policy again. Extraction uses `noko-pkg` containment and limits.
   - **Journaled Atomic Commit & Pinned Generation (`noko-dirtxn` + `noko-flock`)**: `plugin download <id>` / `plugin install <id>` stages privately, verifies archive digest AND materialized tree + `noko-plugin.toml` (`manifest.id == catalog.plugin_id`), reacquires the mutation lock to recheck identity/enablement/policy revision, and commits atomically via `noko-dirtxn` into `installed/<id>/generations/<gen>/` alongside `registry.json`. `config/<id>/` and `state/<id>/` record owning `registry_id` (publisher change requires explicit operator migration).
   - **Uninstall, Suppression & Running Processes**: `plugin uninstall <id>` stops `[[startup]]`, revokes active `NOKO_PLUGIN_AUTH_TOKEN`s, removes `installed/<id>/`, and for cataloged plugins (default or custom) returns the entry to `Available { auto_install_suppressed: true }` so implicit on-demand `plugin exec` will not silently reinstall a removed plugin until explicit `plugin download`/`install`. `plugin disable <id>` stops `[[startup]]`, revokes tokens, and blocks new launches.
2. **Manifest Opt-In, Hook-Free On-Demand Install & Deterministic Command Resolution (`noko plugin exec`)**:
   - Only plugins declaring `[[commands]]` in `noko-plugin.toml` support `noko plugin exec`; plugins without `[[commands]]` fail closed (`CommandNotSupported` / `NotFound`).
   - Unified resolution checks enabled installed/linked entries (excluding deleted/disabled records) and non-suppressed `Available` catalog entries across `InstallId` (rejecting ambiguous unqualified selectors with `AmbiguousBinding`, and honoring local `Disabled` records so disabled plugins never fall back to catalog).
   - Implicit on-demand installation on first `noko plugin exec` is **strictly prebuilt and hook-free**: it refuses manifests declaring `[[build]]`, `[[startup]]`, or `[[events]]` before download, with a hint to run explicit `noko plugin download <id>`. `--offline` forbids all network I/O (both catalog refresh and download).
   - The `pinned_executable` is fixed by the matched `[[commands]]` entry inside the pinned generation before inspecting caller `args`; caller arguments can never redirect to another tier binary.
3. **Config Policy (`[plugin.exec]` in owner-controlled `~/.noko/config.toml` and optional `--working-dir` `.noko/config.toml`)**:
   - **Canonical Operation Authorization (`denied_commands`)**: Rules support whole command names (e.g. `"x-writer"`) and subcommand paths (e.g. `"x-reader digest"`), evaluated BEFORE download, hooks, or spawn on the **exact final child argv** (including manifest `[[commands]].args` prefix, stripping outer `--`). A host-owned canonical subcommand extractor bound to the artifact's declared global-flag arity grammar extracts the canonical operation (handling global flags like `--timeout-ms 5000 digest` without bypass); for opaque plugins lacking a declared CLI grammar, whole-command rules are enforced and unsupported subcommand-path rules fail closed. Invalid config fails closed.
   - **Optional flag grammar**: A command may declare `[[commands.flags]]` entries with a slug `name`, a required Boolean `takes_value`, and an optional Boolean `repeatable` (default `false`). Names are unique within the command. An explicitly empty `[[commands.flags]]` table or `flags = []` declares that there are no global flags, allowing exact subcommand-path denials; an absent `flags` declaration fails closed for those rules. This grammar describes global flags preceding the operation and supplies their arity to the canonical extractor; undeclared or malformed leading flags fail closed. Tokens after the operation are compared as path components and do not independently deny unrelated paths.
   - **Monotonic Restriction**: Effective `denied_commands = user.denied_commands ∪ project.denied_commands`. Project `.noko/config.toml` can only add denials and can never relax user denials. Note: `denied_commands` is an `exec`-entry policy (workflow `[[actions]]` are governed by workflow policy, `plugin disable`, and tier pinning).
   - **Sandbox policy**: Commands remain confined; approved unsandboxed execution is not supported and must fail closed. Explicit unavailable sandbox backends also fail closed.

   | Result | Exit |
   |--------|------|
   | Invalid or excluded identifier, unknown command, unsupported command, or unavailable command with offline/auto-install disabled | Usage (2) |
   | Denial, disabled or ambiguous binding, trust, download, confinement, IPC, timeout, or other operational failure; child terminated by signal | Failure (1) |
   | Command exits normally | Child exit code |

### 4.4 Mandatory Confinement, Subprocess Environment & Plugin-Scoped Host Authorization (`D20`, `D23`, `W7-DES-02`)

Because plugin subprocesses run under the host user's UID, `0600` file permissions and environment filtering alone do **not** prevent an unconfined child process from reading host operator secrets or connecting to `control.sock`. Therefore, **mandatory OS/container confinement (`noko-sandbox`)** is the enforced security boundary for every plugin execution:

1. **Mandatory Confinement for All Plugin Processes (`[[actions]]`, `[[events]]`, `[[startup]]`, and `[[build]]`)**:
   - Every plugin `[[actions]]`, `[[events]]`, and `[[startup]]` subprocess — as well as every untrusted `[[build]]` hook during `noko plugin install` / `update` (skipped if `--no-build`) — MUST execute inside `noko-sandbox` (`auto | seatbelt | bubblewrap | container`; `sandbox = "none"` is rejected during manifest validation).
   - **Fail-closed on unavailable isolation**: If `noko-sandbox` cannot establish OS/container confinement on the host (unsupported OS or missing `sandbox-exec`/`bwrap`/container runtime), the launch MUST fail closed with `PluginExecutionError::SandboxUnavailable` (`PolicyBlocked`) before spawning any process — never falling back to unconfined execution under the host UID, and never falling back from plugin token auth to owner or anonymous auth.
   - **Explicit Owner Credential & Control-Socket Exclusion (Even Under Broad Mounts)**: The sandbox filesystem/socket profile for actions, events, startup and build runs under the **Plugin IPC Profile** (§3.1): it mounts ONLY `NOKO_PLUGIN_ROOT` (read-only for actions/events/startup), `NOKO_PLUGIN_CONFIG_DIR`, `NOKO_PLUGIN_STATE_DIR`, explicit workflow read/write roots validated disjoint from all reserved owner paths, and the single dedicated plugin socket `<app_root>/plugin/plugin-api.sock`. Any workflow/plugin mount overlapping `<app_root>/control.sock`, `<app_root>/operator/`, `<app_root>/api-auth/`, or `~/.noko/web-auth/` (including ancestor mounts like `$HOME` or `~/.noko`) is rejected with `PolicyBlocked` before spawn.

   - **Command no-IPC profile**: `noko plugin exec` uses the GeneralCommand profile for empty `host_scopes`: canonical mounts exclude reserved owner paths and any overlap with the plugin socket; the plugin root is read-only and is the working directory, with only the plugin config/state directories writable. No workflow cwd or file grants are supplied. Network is denied, no socket or bearer is injected, and the scrubbed allowlist includes only required plugin identity/root/config/state variables and safe baseline environment, never host credentials, `NOKO_BIN_PATH`, `NOKO_API_URL`, `NOKO_SOCKET_PATH` or `NOKO_PLUGIN_AUTH_TOKEN`. A command declaring host scopes fails closed if no IPC host is available; Phase 7 command launches provide no IPC host.
   - **Command I/O and deadline**: Buffered stdin is limited to 8 MiB before spawn; stream mode forwards input without that buffer limit. Stdout and stderr are forwarded live, and a normal child exit code is passed through. A deadline is enforced using the command timeout subject to a 3600-second host ceiling; timeout or signal is a failure. The manifest accepts buffered, stream and tty stdin modes and read or write cwd access; enforcement and TTY integration remain incomplete. Per-release network approval is required where applicable. The command container backend and project-scope downloads remain unavailable.

   - **Streaming event hooks**: A stream uses PluginIpc and a scoped bearer lease expiring at the run deadline. Effective egress is the operator request AND the manifest grant; an ungranted request fails closed with `GrantDenied`. With egress, Seatbelt permits `(allow network-outbound (remote ip))` and Bubblewrap uses `--share-net`; this includes loopback. Denied egress permits neither. Granted environment values are injected only after launch revalidation. The bounded stdout line framer redacts the bearer and granted values of at least eight bytes, discards stderr and oversized lines, and never delivers an unterminated tail. Command mode remains network Denied.

2. **Single Authoritative Socket Path Ownership (`noko-app-core::HostPaths`)**:
   - Both `noko-app-core` (which binds the sockets) and `noko-plugin` (which injects `NOKO_SOCKET_PATH`) derive paths from one shared `HostPaths` struct rooted at `<app_root>` (default `~/.noko/nokoapp`, `0700`, matching [architecture.md](architecture.md) §3.7 and [command.md](command.md) §4.9):
     - Owner operator socket: `<app_root>/control.sock` (`0600`, strictly filesystem pathname socket — never an abstract Unix socket)
     - Owner operator secret: `<app_root>/operator/control.secret` (`0700` dir, `0600` file; excluded from all plugin sandboxes and environments)
     - Plugin-scoped socket: `<app_root>/plugin/plugin-api.sock` (`0700` dir, `0600` socket; the exact path bound by `noko-app-core`, bind-mounted/allowed by `noko-sandbox` Plugin IPC Profile, AND injected verbatim as `NOKO_SOCKET_PATH`)

3. **Allowlisted Subprocess Environment (`EnvMap`)**: The following applies to Plugin IPC entries; the command no-IPC environment is restricted as stated above.

| Injected Variable | Value & Security Rule |
|-------------------|----------------------|
| `NOKO_BIN_PATH` | Absolute path to active `noko` binary resolved via shared `WorkerExecutable` order (env override -> running binary iff named `noko` -> sibling `noko` -> `PATH`; never bare `current_exe()` under test binaries). |
| `NOKO_SOCKET_PATH` | `HostPaths::plugin_socket_path()` (`~/.noko/nokoapp/plugin/plugin-api.sock`, reachable under Plugin IPC Profile on Seatbelt/Bubblewrap/Container; **NEVER** owner `control.sock`). |
| `NOKO_API_URL` | Optional HTTP/GraphQL endpoint URL when server is active (when `network != "none"`, sandbox egress permits loopback/configured API endpoint; authenticated via Stage 1 `PluginInvocationRegistry` dispatch in §2.2). |
| `NOKO_PLUGIN_AUTH_TOKEN` | Cryptographically random 256-bit per-invocation bearer token with dedicated prefix `noko_plg_<43-char-base64url>` (`Zeroizing`), scrubbed by `noko-redact`, stored as SHA-256 digest in host-memory `PluginInvocationRegistry` bound to `PluginInvocationContext { invocation_id, plugin_id, entry_kind, entry_name, workflow_session_id, effective_scopes, confinement_established: true }`, and revoked immediately upon subprocess exit or timeout. |
| `NOKO_PLUGIN_ID` | Manifest `id`. |
| `NOKO_PLUGIN_ROOT` | Canonical plugin directory path. |
| `NOKO_PLUGIN_CONFIG_DIR` | Owner-only `0700` config directory for `plugin_id`. |
| `NOKO_PLUGIN_STATE_DIR` | Owner-only `0700` state directory for `plugin_id`. |
| `NOKO_PLUGIN_EVENT_JSON` | Compact JSON event payload (injected for `[[events]]` hooks only). |
| `NOKO_WORKFLOW_WORKING_DIR`, `NOKO_ARTIFACT_DIR`, `NOKO_PLUGIN_ALLOWED_READ_ROOTS` | Host-owned workflow file-context roots (reserved; validated disjoint from reserved owner paths; never overridable by workflow `plugin.env`, `config`, or `arguments`). |

4. **Plugin-Scoped Host Authorization Contract (Formally Proved in `PluginSystem.lean` & `ServerAuthSandbox.lean`)**:
   - `effective_scopes = manifest_entry.host_scopes ∩ caller_policy_ceiling` (defaults to empty `∅` when omitted).
   - **Reachable Dual-Transport Auth**: Every request over **both** `NOKO_SOCKET_PATH` (`plugin-api.sock`, accepting ONLY `noko_plg_` tokens from `PluginInvocationRegistry`) and `NOKO_API_URL` (handled by Stage 1 `PluginInvocationRegistry` dispatch in `WebRequestSecurity` BEFORE `ApiKeyStore`, §2.2) MUST present `Authorization: Bearer <NOKO_PLUGIN_AUTH_TOKEN>` (validated constant-time against active non-revoked digests) AND satisfy `required_scope ∈ ctx.effective_scopes` AND target only `ctx.plugin_id` where plugin-scoped. Revoked/unknown `noko_plg_` tokens fail closed (`401`) and NEVER fall through to `ApiKeyStore`, owner, or anonymous auth.
   - **Unconditional Owner-Control Denial**: Owner management operations (`instance.reload`, `instance.cancel`, `instance.run`, `environment.reload`, `plugin.install|uninstall|link|unlink|enable|disable` for any plugin, `auth.*`, `remote.*`, `serve.pairing.*`) are NEVER mounted on `plugin-api.sock` and are unconditionally denied (`403 Forbidden`) for every plugin token on both `NOKO_SOCKET_PATH` and `NOKO_API_URL`.
   - Owner CLI operator commands run directly as the operator binary and authenticate against `<app_root>/control.sock` using `<app_root>/operator/control.secret`.

### 4.5 Complete 95-Identifier Workflow Plugin Partition (Zero Omissions vs. `riela`/`vemna`, `W7-DES-03`)

Upstream `riela` (`RielaAddons.swift`) declares **153** descriptors: `19` `kaiba/*` (excluded `D1`-`D13`) + `39` Apple (excluded as workflow plugins `D16`) = **95** retained upstream workflow identifiers, partitioned cleanly with zero omissions into **66** built-in core/runtime actions + **29** external manifest-backed upstream descriptors (`66 + 29 = 95`):

1. **Built-in Core/Runtime Workflow Plugins in `noko-plugin` (66 identifiers)**:
   - *Workflow & Control (3)*: `noko/private-workflow`, `noko/workflow-create-register-run`, `noko/chat-reply-worker`
   - *Workflow Improvement (2)*: `noko/improve-workflow-context`, `noko/improve-workflow-apply`
   - *Handover (1)*: `noko/handover-request`
   - *Chat Persona (3)*: `noko/chat-persona-router`, `noko/chat-persona-memory-read`, `noko/chat-persona-memory-write`
   - *Memory (4)*: `noko/memory-save`, `noko/memory-load`, `noko/memory-update`, `noko/memory-search`
   - *SDK Workers (4)*: `noko/gemini-sdk-worker`, `noko/codex-sdk-worker`, `noko/claude-sdk-worker`, `noko/cursor-sdk-worker`
   - *Time & Voice (2)*: `noko/time-signal`, `noko/utterance-match`
   - *Home Assistant (2)*: `noko/home-assistant-read`, `noko/home-assistant-write`
   - *Media & Speech (4)*: `noko/audio-segments`, `noko/video-frames`, `noko/speech-to-text`, `noko/text-to-speech` (`apple`, `openai`, `elevenlabs`, `voicevox`, `command` providers)
   - *Deterministic Data, State & PublicWeb (20)*: `noko/json-route`, `noko/page-state`, `noko/collection-checkpoint`, `noko/snapshot-store`, `noko/write-intent-store`, `noko/snapshot-scan`, `noko/array-select`, `noko/progress-tracker`, `noko/command-result`, `noko/durable-queue`, `noko/snapshot-rotate`, `noko/cache-exchange`, `noko/record-manifest`, `noko/public-web`, `noko/public-discovery`, `noko/web-collect`, `noko/json-transform`, `noko/json-compose`, `noko/array-batch`, `noko/array-gather`
   - *KV & Cache (12)*: `noko/kv-{set,get,delete,list}`, `noko/cache-{configure,put,get,delete,prune,protect,reconcile,maintain}`
   - *Git Finalization (3)*: `noko/git-commit` (private index + crash journal + CAS ref update), `noko/git-push`, `noko/git-publish-branch` (default branch allowlist `noko/task/*` + legacy `riela/task/*`)
   - *Routine (6)*: `noko/routine-{create,complete,get,list,update-status,delete}`

**Durable queue contract**: `noko/durable-queue` uses an admitted `memoryId` and the host-bound workflow ID, with optional `nodeId` (defaulting to the host node; explicit null selects no node) and `tag` (default `queue`) as its scope. Authored actions are `enqueue`, `consume`, and `ack`, each with a nonempty `requestId`; `enqueue` additionally requires a JSON `value`. A scope holds at most 256 unacknowledged items, 1024 lifetime enqueue IDs and 1024 lifetime nonempty consume IDs; each value is limited to 256 KiB serialized and request IDs to 128 bytes. Exhaustion fails closed rather than evicting receipts.

Enqueue assigns FIFO order atomically. Reusing an enqueue ID with the same serialized value returns `duplicate`, including after acknowledgement; a different value fails. Consume claims the oldest item and returns it; retrying the same ID returns the same claim, while another ID receives `busy` until acknowledgement. Empty consumes are not recorded and can later claim an item. `ack` uses the consume ID, removes the payload atomically, and retains a receipt; repeated acknowledgements and consumes of that ID return `acknowledged`, while an unknown ID returns `missing`. There is no implicit claim expiration: recovery must retry and acknowledge the same ID. These transitions are atomic in the scoped memory database and expose no new network surface.

2. **Exact 1-to-1 Mapping of All 29 Retained External Upstream Descriptors (`RielaAddons.swift` -> `noko-plugin.toml`)**:

| # | Upstream Descriptor (`riela`) | Canonical `noko/*` ID | Plugin Package (`crates/plugins/*`) | Manifest Action | Pinned Tier Executable (`bins/`) |
|---|-------------------------------|-----------------------|-------------------------------------|-----------------|----------------------------------|
| 1 | `riela/gmail-gateway-read` | `noko/gmail-read` | `gmail` | `read` | `noko-gmail-reader` |
| 2 | `riela/gmail-gateway-reader` | `noko/gmail-read` | `gmail` | `read` | `noko-gmail-reader` |
| 3 | `riela/gmail-gateway-draft` | `noko/gmail-draft` | `gmail` | `draft` | `noko-gmail-draft` |
| 4 | `riela/gmail-gateway-sender` | `noko/gmail-send` | `gmail` | `send` | `noko-gmail-sender` |
| 5 | `riela/gmail-collect` | `noko/gmail-collect` | `gmail` | `collect` | `noko-gmail-reader` |
| 6 | `riela/gmail-digest` | `noko/gmail-digest` | `gmail` | `digest` | `noko-gmail-reader` |
| 7 | `riela/x-gateway-read` | `noko/x-read` | `x` | `read` | `noko-x-reader` |
| 8 | `riela/x-gateway-reader` | `noko/x-read` | `x` | `read` | `noko-x-reader` |
| 9 | `riela/x-collect` | `noko/x-collect` | `x` | `collect` | `noko-x-reader` |
| 10 | `riela/x-digest` | `noko/x-digest` | `x` | `digest` | `noko-x-reader` (`U-P7-03`) |
| 11 | `riela/youtube-gateway-read` | `noko/youtube-read` | `youtube` | `read` | `noko-youtube-reader` |
| 12 | `riela/youtube-collect` | `noko/youtube-collect` | `youtube` | `collect` | `noko-youtube-reader` |
| 13 | `riela/wrike-gateway-read` | `noko/wrike-read` | `wrike` | `read` | `noko-wrike-reader` |
| 14 | `riela/wrike-gateway-write` | `noko/wrike-write` | `wrike` | `write` | `noko-wrike-writer` |
| 15 | `riela/wrike-gateway-admin` | `noko/wrike-admin` | `wrike` | `admin` | `noko-wrike-admin` |
| 16 | `riela/google-service-gateway-read` | `noko/google-service-read` | `google-service` | `read` | `noko-google-service-reader` |
| 17 | `riela/google-service-gateway-write` | `noko/google-service-write` | `google-service` | `write` | `noko-google-service-writer` |
| 18 | `riela/google-analytics-gateway-read` | `noko/google-analytics-read` | `google-analytics` | `read` | `noko-google-analytics-reader` |
| 19 | `riela/google-analytics-gateway-write` | `noko/google-analytics-write` | `google-analytics` | `write` | `noko-google-analytics-writer` |
| 20 | `riela/google-analytics-gateway-admin` | `noko/google-analytics-admin` | `google-analytics` | `admin` | `noko-google-analytics-admin` |
| 21 | `riela/google-docs-gateway-read` | `noko/google-docs-read` | `google-documents` | `docs-read` | `noko-google-docs-reader` |
| 22 | `riela/google-docs-gateway-write` | `noko/google-docs-write` | `google-documents` | `docs-write` | `noko-google-docs-writer` |
| 23 | `riela/google-sheet-gateway-read` | `noko/google-sheet-read` | `google-documents` | `sheet-read` | `noko-google-sheet-reader` |
| 24 | `riela/google-sheet-gateway-write` | `noko/google-sheet-write` | `google-documents` | `sheet-write` | `noko-google-sheet-writer` |
| 25 | `riela/google-drive-gateway-read` | `noko/google-drive-read` | `google-documents` | `drive-read` | `noko-google-drive-reader` |
| 26 | `riela/google-drive-gateway-write` | `noko/google-drive-write` | `google-documents` | `drive-write` | `noko-google-drive-writer` |
| 27 | `riela/notion-gateway-read` | `noko/notion-read` | `notion` | `read` | `noko-notion-reader` |
| 28 | `riela/notion-gateway-write` | `noko/notion-write` | `notion` | `write` | `noko-notion-writer` |
| 29 | `riela/file-markdown-convert` | `noko/file-markdown-convert` | `anydoc` | `workflow-convert` | `noko-anydoc` |

3. **Additional D20 Official Plugin Actions Beyond the 29 Upstream Descriptors (Zero Ambiguity)**:
   - Additional actions on the 9 packages above: `gmail` (`threads` -> `noko-gmail-threads`, `message-box` -> `noko-gmail-message-box`), `x` (`write` -> `noko-x-writer`), `youtube` (`write` -> `noko-youtube`), `google-service` (`delete` -> `noko-google-service-deleter`, `admin` -> `noko-google-service-admin`, `auth` -> `noko-google-service-auth`), `notion` (`publish-blocks` -> `noko-notion-writer`).
   - Additional 11 official dual-mode D20 plugin packages (`google-calendar`, `google-marketing`, `google-document-ocr`, `s3`, `web`, `webhooky`, `resend`, `thread`, `instagram`, `meta-marketing`, `tiktok-business`) register identically via `noko-plugin.toml`, each pinning its own compile-time tier-isolated `bins/noko-*` executable (`design-plugins-google-productivity.md` §1.4 & `architecture.md` §3.4).

### 4.6 `noko-adapter` (Concrete `NodeAdapter` and `FollowUpSender`)

Implements `noko_session::{NodeAdapter, FollowUpSender}` injected into `noko-runner` at composition roots:
- **Dispatching Adapter**: Routes `Agent` -> in-process `noko-ai-agents` ACP adapter (all 7 backends: `codexAgent`, `claudeCodeAgent`, `cursorCliAgent`, `officialOpenAISDK`, `officialAnthropicSDK`, `officialGeminiSDK`, `officialCursorSDK`), `Command`/`Stdio` -> `noko-procrun` (+ optional `noko-sandbox` and `CommandExecutionLockLease`), `Container` -> `noko-sandbox` OCI launcher, `Plugin` (wire alias `"addon"`) -> `noko-plugin` resolver (built-in or `noko-plugin.toml` subprocess), and `Scenario` -> deterministic mock scenario replay adapter.
- **In-Process ACP Agent Adapter (`noko-ai-agents` + `noko-acp`)**:
  - Passes validated node `mcp_servers` on `session/new` (`validate_mcp_servers`, `mcp_environment`).
  - Wraps client transport with `PermissionLifetime` when a `PermissionRequestHandler` is present in execution context. **Critical cleanup ordering**: on turn exit/cancel/deadline, runs `lt.cancel()`, `lt.wait_for_replies(detached_cleanup_timeout)`, THEN `host.close()` so pending permission requests emit their `cancelled` JSON-RPC replies before transport close (never using the already-cancelled turn `CancellationToken` for draining).
  - Supports `FollowUpSender` once a non-empty `backend_session_id` is bound (enabling D18 Stall Watchdog `nudge`).
  - Maps ACP v1 and v2 updates to typed `ActivityUpdate` events (`tool`, `usage`, `lifecycle`, `mode`, `reported_model`, `stop`) and maps ACP `-32602` invalid-params on session open to a non-retryable provider error.
  - Redacts all adapter error diagnostics and emitted text via `noko-redact` before returning to `noko-runner`.

---

## 5. Primary `noko` CLI, Host Support, and Events Runtime (`p7-cli-noko-root.md`)

### 5.1 `noko-app-core` (Shared Host Support)

Shared by the root `noko` package and `bins/noko-app` (Phase 8):
- **Profiles & Settings**: `~/.noko/nokoapp/` without a legacy fallback (AMB-05 ratified), active profile selection, assistant vendor settings (`automatic` resolution order: `codex`, `claude`, `cursor-agent` on configured PATH, then `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`/`CLAUDE_API_KEY`, `CURSOR_API_KEY`).
- **Dual Local Socket Architecture (`U-P7-07`, `W7-DES-02`, macOS + Linux)**:
  - All socket and credential paths are defined once in `noko-app-core::HostPaths` (shared verbatim by both socket binders and `noko-plugin` env injection):
    - **Owner operator socket**: `<app_root>/control.sock` (default `~/.noko/nokoapp/control.sock`, `0700` dir, `0600` socket, matching `architecture.md` §3.7 & `command.md` §4.9) authenticated by `<app_root>/operator/control.secret` (`0700` dir, `0600` file, excluded from every plugin sandbox mount and env). Handles `instance reload|cancel|run`, `environment status|reload`, and daemon control.
    - **Plugin-scoped socket**: `<app_root>/plugin/plugin-api.sock` (default `~/.noko/nokoapp/plugin/plugin-api.sock`, `0700` dir, `0600` socket, injected verbatim as `NOKO_SOCKET_PATH`), accepting ONLY per-invocation `NOKO_PLUGIN_AUTH_TOKEN` bearer auth and scoped plugin endpoints.
- **Daemon & Plugin `[[startup]]` Supervision**: Supervises background event loops, bot job schedulers, and enabled plugins' `[[startup]]` commands under `tokio::task::JoinSet` + `CancellationToken` with restart policies (`never | on-failure | always`) and structured JSONL log sinks.
- **Web Workflow-Editor Runtime**: Host-independent state machine managing editor launches, node settings, definitions, run evidence, and editable copies (omitting removed `/api/v1/workflow-editor/generations`).

### 5.2 Primary `noko` CLI (root package, 32 retained top-level commands)

Typed parsers use `noko_cliargs::Scanner` (AMB-04 ratified) with route registration checked against `noko-surface`. The composition root lives in the root package (AMB-03 ratified). See [command.md](command.md) §1.1 for the exact 32 retained commands (AMB-22 ratified), and extension-wave and superseded surfaces. Hidden modes are `__noko-private-workflow-worker` and `__noko-node-worker`; Ask modes are superseded. Signals trigger bounded cancellation and retention.

1. **Uniform Conventions & Fixes**:
   - `--help` / `-h` prints clean usage on stdout and exits `0` on **every** command including `noko serve --help` (`U-P7-04`, `D15`).
   - Exit codes: `0` Success, `1` Failure, `2` Usage, `3` LoopGateFailed, `4` NoLoopEvidence, `5` HandoverSuspended, `125` ContainerGuardFailed.
   - Refuses removed legacy commands/vars with exit `2` (legacy tool-forwarding commands, `kaiba ...`, `--note-api`, `--note-root`, `NOKO_GC_RETENTION_DAYS`/`RIELA_GC_RETENTION_DAYS`, `APPLE_GATEWAY_BIN`, `ANYDOC_SWIFT_BIN`).
   - `noko voice listen|devices`: macOS implementation (`cpal` + `hound` or macOS Swift helper per `D16` / `dependencies.md` §2.4) with VAD segmenter (16 kHz mono 16-bit PCM, `-45 dB` threshold, `6 dB` hysteresis, pre-roll ring, `min_speech_ms`, `silence_ms`, `max_utterance_ms`, atomic WAV inbox + retention) and clean `unavailable` error on Linux.
   - `noko setup container`: deterministic macOS/Linux container setup planner (`--dry-run`, `--print-script`, `--yes`, `--open-installer`).
   - `noko doctor`, `doctor storage`, `storage compact`, `storage container`, `gc`: unified storage health, compaction, and symlink-safe garbage collection.

### 5.3 `noko-events` (Contracts, Live Serve, Native Chat Sources, and Supervised `webhooky`)

- **Contracts & Validator**: Supports all 11 source kinds (`cron`, `webhook`, `webhooky`, `chat-sdk`, `discord` [legacy `discord-gateway`], `file-change`, `slack` [legacy `slack-gateway`], `telegram` [legacy `telegram-gateway`], `matrix`, `s3-repository`, `sequential-list`, plus open `Custom(String)`). Validates unique source IDs, route conflicts (`/events/<encoded-id>`), `^[A-Z_][A-Z0-9_]*$` env var names, `overlapPolicy` (cron-only), template references (`event.*`, `source.*`, `binding.*`), and envelopes.
- **Live Serve Loop (`noko events serve`)**:
  - Hosts native live sources: `cron` (via `noko-cron` + `noko-routine` overlap policy, skipping paused bots via `bot_paused:<bot_id>`), `file-change` (snapshot polling), **Telegram**, **Discord**, **Slack**, and **Matrix** (plain HTTPS polling clients over `noko-httpx`; no websocket/Socket Mode required).
  - **Chat Source Security Remediation (`U-P7-01`, `U-P7-02`)**:
    - Every chat source (`telegram`, `discord`, `slack`, `matrix`) enforces `event_root_relative` + `noko-fsafe::Root` (`O_NOFOLLOW`) containment on `offset_path`, dedupe stores, and history files — eliminating upstream Finding **F1** path traversal in Telegram and Discord.
    - Discord honors `filters.ignore_bots`, `filters.ignore_self`, and `filters.require_mention` explicitly (failing config validation if `ignore_self`/`require_mention` is enabled without bot/application ID).
    - Bot tokens are scrubbed from all HTTP errors, logs, and telemetry attributes.
    - With an admission gate active, offsets are persisted strictly **after** triggered workflow dispatches settle.
  - **Supervised `webhooky` Plugin Stream (`D20`)**: For configured `webhooky` sources, `noko-events` spawns the enabled `webhooky` official plugin (`noko-webhooky`) via the IPC-hosted `[[events]]` stream hook and `EventPluginHost`, ingests JSONL `{ t, fetched, payload }` records from stdout, drops `record.fetched && !source.include_fetched`, computes source-scoped dedupe key `<source_id>:<sha256(canonical_payload, t)>`, honors `--read-only` / `NOKO_EVENTS_READ_ONLY`, and dispatches workflows via `noko-runner` — with zero Layer 5 compile-time dependency on `crates/plugins/webhooky`.
  - **Stream supervision and custody**: A deadline or unsignaled exit 0 restarts immediately; unsignaled exits 2 or 4 and grant denial fail closed until a runtime-environment generation changes a granted name. Other outcomes retry with 1–60 second exponential backoff, reset after a productive run (a record or at least 60 seconds). Queued records are drained before restart and dropped at shutdown; durable custody across restarts is deferred to P7-H. The composition root supplies an `EventPluginHost` sharing the registry used by the bound `plugin-api.sock` listener; otherwise it supplies `None` and each affected source fails closed.
  - **Outbound Plugin `[[events]]` Hooks**: Dispatches host lifecycle events (`session.*`, `workflow.*`, `bot.*`) to enabled plugins declaring matching `[[events]]` hooks with `NOKO_PLUGIN_EVENT_JSON` and scoped `NOKO_PLUGIN_AUTH_TOKEN`.
  - **Runtime-Environment Pipe Channel**: Detaches stdin/stdout to fds `>= 3` (`F_DUPFD_CLOEXEC`), accepts monotonically increasing generation frames (`<= 1 MiB`, `<= 4096` names, immutable managed-name set), and cleanly restarts generation-sensitive sources (like `webhooky`) on update.

---

## 6. Domain Bots, Chat Integrations, and Model Catalog (`p7-bots-pairing.md`)

### 6.1 Chat Platform Inventory Clarification (Zero Omissions)

Auditing both `/Users/taco/gits/tacogips/riela` and `/Users/taco/gits/tacogips/vemna` confirms the exact set of messaging/bot surfaces:
1. **Domain Bots (`noko-bot`)**: Stateful autonomous agent personas tracked in SQLite with activity journals, 5-lane Kanban boards, permission approvals, Markdown memory, scheduled jobs, and suggestions.
2. **Live Chat Polling Event Sources (`noko-events`)**: **Telegram**, **Discord**, **Slack**, and **Matrix** (plus **Webhooky** relay plugin and `noko/chat-reply-worker` + `noko/chat-persona-router` built-in workflow plugins).
3. **Contract-Level `chat-sdk` Providers (`EventProvider`)**: `slack`, `teams`, `gchat`, `discord`, `telegram`, `github`, `linear`, `whatsapp`, `messenger`, `web`, and open `Custom(String)`.
4. **LINE Status**: Neither `riela` nor `vemna` implements a built-in LINE bot adapter. Per our scope discipline ("keep the design no broader than the accepted intake"), `noko` does not invent a speculative built-in LINE SDK; third-party messaging platforms such as LINE integrate cleanly through `EventProvider::Custom("line")`, `webhook`/`webhooky` sources, or a user-installed `noko-plugin.toml` plugin (`D20`).

### 6.2 `noko-bot` Architecture

Shares the unified runtime SQLite database (`noko-store-sqlite`) via additive schema tables (`bots`, `bot_session_links`, `bot_list_states`, `activity_events`, `activity_state`, `activity_requests`, `bot_memory_changes`, `bot_job_runs`, `bot_suggestions`, `provider_instances`, `provider_reports`):

1. **Bot Records & Run Linkage**:
   - `BotRecord`: `id` (`[a-z0-9][a-z0-9-]{0,62}`, slug trims trailing `-` *after* 63-byte truncation), `name` (1..=200 grapheme clusters, no control chars), `purpose`, `persona`, `backend`, `provider_instance_id`, `model`, `workspace`, `paused: bool`, `memory_upkeep: Off | Nightly | Weekly` (default `Nightly`), `look_around: Off | Nightly | Weekly` (default `Off`), `permission_wait_ms` (`0..=3_600_000`, default `300_000` = 5 min).
   - `RunLinker`: rejects runs against missing (`bot_not_found`) or paused (`bot_paused`) bots; links sessions (`source = run | rerun | routine | job`) and supplies `BotRunContext { memory_block, permission_wait_ms, force_read_only_sandbox }` to `noko-runner`.
   - `DeleteBot` (`U-P7-11`): refuses deletion when any linked session has a pending permission request (`bot_busy`) OR is still non-terminal/running (unless explicit `--force` is passed by operator).

2. **Bounded Activity Journal, Reducer & Permission Requests**:
   - **Reducer (`reduce`)**: Total over 15 `AdapterActivityUpdate` kinds; ignores updates for non-current `execution_id`; switches `source` from `"session"` to `"acp"` on first update; enforces hard 200-tool-call total cap (`U-P7-11`: evicts oldest terminal calls first and bounds non-terminal calls so `state_json` cannot grow unboundedly, never downgrading terminal status); `step_started` resets per-step transient state while preserving `source` and `last_message_line`; `settle` closes open tool calls (`interrupted`), plan entries (`abandoned`), and subagents (`interrupted`), emitting `stepFinished` + `settled`.
   - **Journal**: Strictly monotonic `seq` starting at 1 (never reused); retention caps stored events per session at `2000` (`first_retained_seq` monotonically non-decreasing); oversized payloads (`> 8192` bytes) are rebuilt deterministically with `"truncated": true` and UTF-8 char-boundary truncation (never silently dropped).
   - **Permission Requests (`activity_requests`)**: Created when an agent adapter requests interactive approval; waits up to `permission_wait_ms` (`0` declines immediately with `policy`; default 5 min, 500ms poll, per-session fairness within shared 32-waiter long-poll pool across bots and Ask). **Single-resolution invariant**: a request transitions from `Pending` to `Answered(option_id)` / `Declined` / `Expired` / `Settled` **at most once** inside one SQLite transaction; expired requests (`now >= expires_at`) can never be answered; answering verifies `option_id` is in the request's option list.

3. **Five-Lane Board Projector & Overview List**:
   - Projects a bot's session families (deduped against Work task attempts), Work tasks (all 11 task states, unknown -> `Waiting`), active routines with `next_fire_at`, and accepted unstarted suggestions into **exactly one** of 5 lanes:
     `NeedsYou | InProgress | Waiting | Planned | Closed`.
   - Deterministic strict total order on items: `pinned desc`, `manual_order asc` (unset last), `last_activity_at desc`, `(item_id, item_kind) asc`. Rows tie-break on `(bot_id, origin.remote)`.
   - `Closed` lane retains the 20 most recently terminal items (`closed_total` untruncated); virtual auto-settle triggers at `last_activity_at + 7 days` (`settled_by = "auto"`, never persisted).
   - Bot overview sections: `Active | Working | Snoozed | Settled | Disconnected` (local projection never emits `Disconnected`; remote fanout emits `Disconnected` when a paired server is unreachable). Workspace grouping preserves first-appearance order (`"ungrouped"` default).

4. **Audited Bot Memory (`bot-<bot-id>`)**:
   - Stores `Instruction` and `Note` entries in `noko-memory` under memory ID `bot-<bot_id>` (limits: `4000B` per entry, `500` entries, `16000B` prompt block, history retention `50`).
   - Deterministic lossless Markdown round-trip codec (`parse(render(entries)) == entries`) with sorted topics and unique record IDs.
   - **Authority & Safety Policy**: Only `Source::{User, Correction}` may add/edit/remove `Instruction` entries; automated `upkeep` / `review` / `external` sources are downgraded or ignored on instruction mutations and fail closed (`upkeep_removes_too_much`) if attempting bulk deletion (protecting small note sets of `1..=3` notes from 100% wipe as well as `> 50%` when `notes >= 4`, `U-P7-11`). Every mutation writes an audit `ChangeSet` to `bot_memory_changes` supporting `history`, `diff`, and version-based `undo` (with pending-intent reconciliation across memory/runtime stores). Secrets are redacted via `noko-redact` before persisting or rendering into prompt blocks.

5. **Scheduled Bot Jobs (`upkeep` and `look-around`) & Suggestions**:
   - Pure due evaluator computes canonical period key (`nightly` / `weekly` in local/configured timezone), checks at-most-once period ledger (`bot_job_runs`), and supports bounded catch-up (`<= 30` oldest-first unrecorded periods since last success).
   - Synthesizes one-step in-process workflows (`noko-bot-memory-upkeep` / `noko-bot-look-around`, retaining compatible job IDs where stored).
   - **Static Read-Only Enforcement for `look-around`**: `look-around` runs with `force_read_only_sandbox = true`, `permission_wait_ms = 0`, stripped API keys, and static workflow validation rejecting any mutating plugin/command/write path.
   - Suggestions follow lifecycle `Open -> Accepted -> Started(session_id)` or `Open -> Dismissed(reason)`.

### 6.3 `noko-modelcatalog` (Model & Provider Catalog)

- Compiled-in model manifest per `ExecutionBackend`. Only its Antigravity (`agy`) models list reasoning efforts (`low`, `medium`, `high`, `xhigh`). The merge keeps efforts for Codex, OpenAI and Antigravity entries and clears them for every other backend, so Codex and OpenAI efforts come only from reported or custom entries.
- User-defined `ProviderInstance` validation: rejects reserved built-in backend IDs (`provider_instance_reserved`), enforces ID `^[a-z0-9][a-z0-9/_-]{0,63}$`, env var `^[A-Z_][A-Z0-9_]*$`, and forbids custom model ID `"default"`.
- Deterministic catalog merge (`default` -> `manifest` -> `reported` -> `custom`, deduplicated with sorted source tags, `reported` winning labels/options) and `model_unknown` validation diagnostics.
- Passive provider refresh (`noko provider refresh`): checks binary/credential availability and version without executing paid model completions; changing an instance's `driver` deletes its stale `ProviderReport`.

---

## 7. Pairing, Scope Policy, and Remote Federation (`p7-bots-pairing.md`)

### 7.1 `noko-pairing` (Server-Side Pairing & Hardened Address Validation)

1. **Hardened Pairing Address Validation (`U-P6-02`, Proved in `BotPairingAuth.lean`)**:
   - Rejects control chars, whitespace, userinfo, query, fragment, paths other than `""` or `"/"`, and schemes other than case-insensitive `http` / `https`.
   - Normalizes host (lowercase, strip IPv6 brackets, strip single trailing dot); rejects empty host, `"*"`, `"localhost"`, and any **`*.localhost`** subdomain (RFC 6761, fixing upstream gap).
   - **Unroutable IP Rejection (always `pairing_address_not_routable`, even over HTTPS)**:
     - IPv4 (including legacy numeric/octal/hex `inet_aton` spellings): `0.0.0.0/8` (full `/8`, fixing upstream `0.0.0.1` gap), `127.0.0.0/8`, `169.254.0.0/16` (link-local/metadata), `224.0.0.0/4` (multicast), `240.0.0.0/4` (reserved/broadcast).
     - IPv6 (rejecting zone IDs on non-link-local and stripping `%zone` before check): `::` (unspecified), `::1` (loopback), `fe80::/10` (link-local — no longer permitted over plain HTTP, fixing upstream gap), `ff00::/8` (multicast), and IPv4-mapped `::ffff:0:0/96` delegating strictly to the IPv4 rules (blocking `::ffff:0.0.0.0/104`, `::ffff:127.0.0.0/104`, `::ffff:169.254.0.0/112`, etc.).
   - **TLS Requirement (`pairing_address_requires_tls`)**: Plain `http://` is permitted **ONLY** for strict canonical private literals: RFC1918 (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`), CGNAT (`100.64.0.0/10`), IPv6 ULA (`fc00::/7`), and IPv4-mapped private equivalents. All public IPs, legacy numeric spellings, and DNS hostnames MUST use `https://`.

2. **Pairing Code Lifecycle, Resilient Per-Peer Lockout & Audit-First Commit (`POST /api/v1/pairing/redeem`, `W7-DES-05`)**:
   - Format: `rp1.<base64url(JSON { address, secret, serverId })>` (preserving wire interop with `riela` per `architecture.md` §5.1). Single-use 256-bit CSPRNG bearer secret, default 600s (10-min) TTL, never logged or returned in list calls.
   - Single active pending code slot stored as SHA-256 digest (validated as 64 lowercase hex chars on load); minting a new code replaces any existing pending code and emits an audit entry (`mint` / `mint_replaced`). Expired pending codes are deterministically scrubbed (`U-P7-08`).
   - **Resilient Per-Peer Failure Accounting (No Cross-Client Slot Deletion)**: Because the pairing secret carries 256 bits of entropy, unauthenticated failures NEVER delete the global pending `PairingCodeSlot`. Instead, `POST /api/v1/pairing/redeem` maintains a bounded per-peer failure table (`<= 1024` peer buckets keyed by canonical client IPv4 / IPv6 `/64` with LRU eviction of expired buckets): after **5** failed digest matches within a peer bucket for the active code, **that peer bucket alone** is locked out (`429 pairing_rate_limited`) with backoff for the remainder of the code's TTL, while unrelated legitimate peers can still redeem the valid code. Per-peer throttling also caps `redeem_failed` audit lines (with bounded audit log rotation) to prevent disk-fill DoS.
   - Redeem pre-checks: pre-auth HTTP route requiring **no `Origin` header**, `Content-Type: application/json`, body `<= 4096` bytes, `Cache-Control: no-store`. Client-name validation (`1..=200` trimmed UTF-8 bytes, no control chars) AND secret-leak guard (rejecting names containing `secret` or matching `rp1\.[A-Za-z0-9_-]{58,}`) run **before** consuming the code and without incrementing the peer failure counter.
   - **Three-Phase Provisional-Activation Audit & Store Commit Protocol (Under Exclusive `api-keys.lock`, Shared Across All Readers, Zero Unaudited Active Grants)**:
     - **Shared Activation Gate (`ApiKeyStore::verify`, §2.2)**: Newly written pairing grants enter `api-keys.json` with `activation = Provisional` and are **unusable across every live reader process and across restarts** until flipped to `activation = Active` in Phase 3b (which executes strictly AFTER `redeem_committed` is durably `fsync`ed). No process-local quarantine is relied upon for security.
     - **Durable Audit Creation, Rotation & Unresolved Evidence Retention**: Whenever `pairing-audit.jsonl` is newly created or rotated, it is opened via `noko-fsafe` (`0600`, `O_NOFOLLOW`), `fsync`ed, and its parent directory is `fsync`ed before accepting any redemption intent. Log rotation **always carries forward** every unresolved `intentId`/`grantId` record (any `redeem_intent`, `redeem_uncertain`, or `redeem_committed` referencing a still-`Provisional` grant) into the new active audit file before atomic swap + `fsync` + `dir-fsync`, so unresolved recovery evidence can never be lost across rotation.
     1. Acquire exclusive `noko-flock` (`api-keys.lock`), load `api-keys.json`, verify `code.used_at.is_none() && now < code.expires_at` + constant-time secret match + valid `client_name`, and allocate `(intent_id, grant_id)` and raw token (`Zeroizing`, never persisted).
     2. **Phase 1 — Durable Audit Intent (`redeem_intent`)**: Append `redeem_intent(intentId, grantId, clientName, scope, remoteAddress, time)` (never raw token/secret) to `pairing-audit.jsonl` and `fsync`. If Phase 1 fails -> return `503 pairing_audit_unavailable` (`api-keys.json` untouched; zero grant exists; code remains unused and retryable).
     3. **Phase 2 — Durable Provisional Store Write (`code.used_at = Some(now)` + `grant.activation = Provisional`)**: Write `api-keys.json.tmp`, `fsync` the temp file, call atomic `rename(tmp, api-keys.json)`, and execute `dir-fsync`:
        - **Pre-rename failure** (temp write, temp `fsync`, or `rename` returns an error): unlink `.tmp`, append + `fsync` `redeem_aborted(intentId, grantId)`, and return `503 api_auth_unavailable` (`api-keys.json` untouched; zero grant exists; code remains unused).
        - **Post-rename `dir-fsync` failure**: Because the renamed record carries `activation == Provisional`, **no live reader in any process can authenticate it**. While still holding `api-keys.lock`, execute **Lock-Held Revocation** — atomically write + `fsync` + `rename` + `dir-fsync` `api-keys.json` setting `grant.activation = Revoked`, `grant.revoked_at = Some(now)` (keeping `code.used_at = Some(now)` so single-use holds) and append + `fsync` `redeem_rolled_back(intentId, grantId)`, returning `503 api_auth_unavailable`. If Lock-Held Revocation itself fails (catastrophic I/O error), leave `grant.activation == Provisional` on disk (still denied by **all** readers across all processes and restarts), append best-effort `redeem_uncertain(intentId, grantId)` (NEVER `redeem_aborted`), and return `503 api_auth_unavailable`.
     4. **Phase 3a — Durable Audit Commit (`redeem_committed`)**: Only after Phase 2 `rename` AND `dir-fsync` succeed, append + `fsync` `redeem_committed(intentId, grantId)` to `pairing-audit.jsonl`. If Phase 3a append OR `fsync` fails (even if `redeem_committed` bytes became visible before `fsync` failed): `grant` is still `Provisional` on disk (unusable by all readers) and no token has been returned; execute Lock-Held Revocation + `redeem_rolled_back(intentId, grantId)` (or on catastrophic I/O failure append best-effort `redeem_uncertain(intentId, grantId)` while leaving `grant` `Provisional`) and return `503 pairing_audit_unavailable`.
     5. **Phase 3b — Durable Activation (`Provisional -> Active`) & HTTP `200` Response**: Only after Phase 3a `redeem_committed` + `fsync` succeed, atomically write + `fsync` + `rename` + `dir-fsync` `api-keys.json` flipping `grant.activation = Active`, and THEN return `200 { token, grantId, scope, serverId, serverName }`.
        - If Phase 3b fails pre-rename -> `grant` remains `Provisional` (denied by all readers); execute Lock-Held Revocation + `redeem_rolled_back` (or `redeem_uncertain`) and return `503 api_auth_unavailable`.
        - If Phase 3b `rename` succeeded and `dir-fsync` fails (token NOT delivered) -> execute Lock-Held Revocation (`activation = Revoked`, keeping `code.used_at`, + `redeem_rolled_back`), or on catastrophic I/O failure append `redeem_uncertain(intentId, grantId)` and return `503 api_auth_unavailable` (already audited by durable `redeem_committed`, and revoked on restart by Startup Reconciliation below).
     6. **Startup Reconciliation with Uncertainty Precedence (Boot Gate under `api-keys.lock` Before Serving)**: On startup, scan EVERY `Provisional` grant in `api-keys.json` AND EVERY `intentId` in `pairing-audit.jsonl` (including unresolved records carried forward across rotation), applying strict **Uncertainty-Over-Commit Precedence**:
        - **Rule 1 (`redeem_uncertain` present for `intentId`, EVEN IF `redeem_committed` is also present)**: If `grant` exists and is `Provisional` or `Active` (token was never delivered to client), atomically transition `grant` to `Revoked` (`revoked_at = Some(now)`, preserving `code.used_at` single-use) and append + `fsync` `redeem_rolled_back(intentId, grantId)`.
        - **Rule 2 (`grant.activation == Provisional` on disk, with or without `redeem_committed`)**: Phase 3b never completed and HTTP `200` was never sent -> atomically transition `grant` to `Revoked` (preserving `code.used_at`) and append + `fsync` `redeem_rolled_back(intentId, grantId)`.
        - **Rule 3 (`grant` absent from `api-keys.json` and `redeem_intent` lacks `redeem_aborted` / `redeem_rolled_back`)**: Crash occurred pre-rename -> append + `fsync` `redeem_aborted(intentId, grantId)`.
        - **Rule 4 (`grant.activation == Active`, `redeem_committed` present, and ZERO `redeem_uncertain` records)**: Crash occurred only after Phase 3b durable activation (e.g., during HTTP `200` response write) -> grant is durably audited and active; operators inspect and recover via **`noko serve pairing list`** and **`noko serve pairing revoke --grant <id>`** ([command.md](command.md) §4.11).
     - Concurrent valid redemptions serialize on `api-keys.lock` so exactly one succeeds and any second observes `code.used_at.is_some()` and receives `403 pairing_code_invalid`. No failure or crash boundary can ever expose an unaudited or provisional grant to any reader process, nor emit `redeem_aborted` alongside a usable grant.
   - Stable `server-identity.json` (`{ serverId: uuid_v4, name }`, `0600` atomic via `noko-fsafe`) persists across restarts.

### 7.2 Total Fail-Closed API Scope Policy (`U-P7-05`, Proved in `ServerAuthSandbox.lean`)

Replacing upstream's fail-open mutation deny-list (`RielaAPIScopePolicy.swift`), `noko-pairing::ScopePolicy` defines a **total required-scope map** `required_scope(root, field) -> Option<Scope>` covering every one of the 98 executable GraphQL root fields in §2.1 (plus GraphQL introspection `__schema`, `__type`, `__typename`):
- `Query.pairingGrants` AND `Query.remotes` -> `Some(Admin)` (restricting `Query.remotes` to `Admin` prevents `read`/`operate` keys from enumerating paired remote addresses and `serverId`s, `U-P7-05`); all other 30 cataloged `Query` fields (plus `__schema`, `__type`, `__typename`) -> `Some(Read)`.
- **20 Admin Mutations** (`Some(Admin)`): the 8 pairing/remote/provider/bot-removal mutations (`mintPairingCode`, `revokePairingGrant`, `addRemote`, `removeRemote`, `useRemote`, `saveProviderInstance`, `removeProviderInstance`, `removeBot`) + all 10 configuration mutations (`config_mutation_fields()`) + `enablePlugin`, `disablePlugin`.
- **46 Operational Mutations** (`Some(Operate)`): the remaining 46 mutations across Workflow Registry (6), Execution & Session Control (5), Workflow Definition (7), Routine (5), Task Handover (5), Bots/Activity/Memory/Jobs/Suggestions/Catalog-Refresh (11), Ask (6), and `runPluginAction` (1).
- **Fail-closed default**: Any unknown or unclassified `(root, field)` returns `None` -> **DENIED** (`scope_insufficient`) for every non-local scope (and caught at CI time by an exhaustive SDL bijection test asserting every published `async-graphql` Query and Mutation field appears in the table).
- Authorization predicate: `allows(grant_scope, required_scope) := required_scope <= grant_scope` under `Read < Operate < Admin`, checked across **every** root field of **every** operation in the GraphQL document before execution.

### 7.3 `noko-remote` (Client Registry, Forwarding, Anti-Re-Forwarding & Strict Identity, `W7-DES-06`)

- Credential root: `NOKO_CREDENTIAL_DIR` -> `RIELA_CREDENTIAL_DIR` -> `${XDG_STATE_HOME:-~/.local/state}/noko/credentials` (read fallback `riela/credentials`). Protected by `noko-fsafe` (`0700` dir, `0600` `remotes.json` & `remotes/<name>.token`, owner UID check) and `noko-flock` (`remotes.lock`).
- Remote name validation: `1..=63` bytes of `[a-z0-9-]`, not starting with `-`, not `"local"` or `"unverified"`. Active remote is always `"local"` or an existing remote name; removing the active remote atomically resets `active = "local"`.
- **Total Anti-Re-Forwarding Guard for Paired Callers (`route_selector`, Proved in `BotPairingAuth.lean`)**:
  - When a server handles an inbound request authenticated by a paired client grant (`RequestGrant { targets_local_by_default: true }`):
    - `selector == None` OR `selector == Some("local")` -> resolves strictly to `Target::Local`.
    - **ANY explicit non-local or fanout selector** (`Some(name)` with `name != "local"`, or `Some("*")` / `--all-remotes`) -> **IMMEDIATELY DENIED** (`remote_forwarding_forbidden`) **before** opening or looking up host-held remote credentials! Paired callers can never traverse host-owned remote registrations.
- **Strict Positive Remote Identity Verification Across All Result Shapes (`verify_remote_origin`, Both Bots and Ask, `U-P7-12`, `W7-DES-06`)**:
  - **Server Producer Contract (`noko-server` & `noko-graphql`)**: Every authenticated `POST /graphql` response from `noko-server` carries response header **`X-Noko-Server-Id: <serverId>`** AND GraphQL **`extensions.origin = { serverId, serverName }`** sourced from `server-identity.json`. In addition, `noko-graphql` populates `origin.serverId` on all `BotOrigin`-bearing entities/payloads (including `GraphQLProviderInstance.origin` and Ask payloads) AND adds optional top-level `origin: BotOrigin` to `ProviderListPayload`, `ProviderPayload`, and `ModelCatalogPayload` so even empty `providers: []` carries payload origin on `noko` servers.
  - **Client Verification Contract (`verify_remote_origin`, Never Fabricates Identity from Cached `record.server_id`)**:
    1. Extract ALL received identity signals from the response: (a) envelope signals (`X-Noko-Server-Id` header, GraphQL `extensions.origin.serverId`) when present, and (b) every `origin` object present anywhere in the decoded payload (e.g., top-level `origin`, `bots[*].origin`, `provider.origin`, `providers[*].origin`, Ask `origin`). Any present `origin` object with null/empty/missing `serverId` is an immediate malformed-identity failure.
    2. **All-Signals-Agree Rule**: Every received identity signal (envelope AND payload) MUST be non-empty and strictly equal to `record.server_id`; any mismatch fails closed with `remote_server_mismatch`.
    3. **Non-Empty Positive Evidence Rule (`received_signals.len() >= 1`)**:
       - Against `noko` peers: envelope (`X-Noko-Server-Id` + `extensions.origin.serverId`) and payload `origin` guarantee positive identity for every forwarded Bot, Provider (`providers`, `provider`, `modelCatalog`, `refreshProviders`, `saveProviderInstance`, `removeProviderInstance`), and Ask read or mutation shape.
       - Against legacy upstream `riela` peers (which omit `X-Noko-Server-Id` and `extensions.origin`): responses carrying payload `origin` (such as `BotListPayload`, `BotDetailPayload`, `ProviderPayload.provider.origin`, non-empty `ProviderListPayload.providers[*].origin`, and `Ask` payloads with `origin`) verify positively via payload `origin.serverId`. For legacy `riela` **Query** operations whose payload shape can legitimately contain zero `origin` objects (e.g., empty `ProviderListPayload { providers: [] }` or `ModelCatalogPayload { providers: [] }`), `RemoteGraphQLClient` co-selects a `Read`-scoped peer identity alias in the **same** GraphQL `Query` document (`__nokoPeerOrigin: bots(filter: null) { origin { serverId } }`) so positive server identity arrives in-band.
       - If a peer response supplies **zero** received identity signals (e.g., a legacy `riela` mutation returning empty `providers: []` without envelope identity or payload `origin`): fail closed with explicit error **`remote_identity_unverifiable`**, returning **zero payload data** and **never** calling `touch_last_seen` or `update_last_known`.
- Transport: built on `noko-httpx` (`RefuseRedirects`, no cookies, 30s timeout > 25s max `waitMs`, constant-size bounded responses); authorized owner `--all-remotes` fans out read queries concurrently, returning structured per-remote error/disconnected status while preserving healthy peers (`U-P7-12`).

---

## 8. Conversational Ask Noko (`p7-ask-routing.md`)

### 8.1 `noko-ask` Architecture and Budgets

`noko-ask` provides a bounded, read-only-by-default conversational operator assistant over sessions, workflows, bots, routines, models, and remotes, with explicit human confirmation for all state-changing actions:

1. **Context Binding & Selection**:
   - Single-context binding enum `AskContext`: `None | Session(SessionId) | Bot(BotId) | Workflow(WorkflowId)` (CLI rejects specifying more than one of `--session`, `--bot`, `--workflow`).
   - Selection (`vendor`, `provider_instance_id`, `model`, `effort`) is fixed at conversation creation (`startAsk`) and rejected if supplied on subsequent turns (`sendAskMessage`). `official/cursor-sdk` is unconditionally refused (`ask_provider_unsupported`).
   - Single running turn per conversation (`ask_turn_running`); 5s heartbeat (`touch_turn`), stale-turn takeover as `ask_interrupted` when `runner_id != current_runner_id && heartbeat_at + 30s <= now` (evaluated on parsed UTC instants, never raw string comparison).
   - Outward snapshots always strip `turn.draft_definition` (`Conversation::without_draft()`).

2. **Enforced Numeric Budgets (Proved in `AskRouterPolicy.lean`)**:

| Limit | Default | Enforcement Point |
|-------|---------|-------------------|
| `user_message_bytes` | `16_384` | Turn admission (`ask_message_too_large`) |
| `assistant_message_bytes` | `32_768` | Assistant response persistence (UTF-8 char-boundary truncation + `truncated = true`) |
| `messages_per_conversation` | `200` | Turn admission (`ask_budget_exceeded`) |
| `conversations_per_store` | `200` | Conversation creation (`ask_budget_exceeded`) |
| `history_messages` / `history_message_chars` | `12` / `4_000` | Prompt history window |
| `turns_per_conversation` | `50` | Turn admission (`ask_budget_exceeded`) |
| `tool_calls_per_turn` / `tool_calls_per_conversation` | `24` / `400` | Atomic `reserve_tool_call` before every tool execution |
| `tool_result_bytes` | `16_384` | Deterministic result cap per tool call |
| `tool_bytes_per_turn` / `tool_bytes_per_conversation` | `262_144` / `4_194_304` | Cumulative `add_tool_bytes` accounting |
| `rounds_per_turn` | `12` | Host-run `rounds` transport loop cap |
| `turn_deadline_seconds` / `heartbeat_seconds` | `600` / `5` | Structured Tokio `select!` deadline + heartbeat + stale-turn recovery |
| `draft_definition_bytes` | `524_288` | Workflow draft & `propose_workflow` validation (`workflow_too_large`) |
| `actions_per_turn` / `action_lifetime_seconds` | `5` / `86_400` (24h) | `insert_action` & `decide_action` expiry guard |
| `context_summary_bytes` | `4_096` | Context resolution summary cap |

3. **Exact Fixed 18-Tool Catalog Shared by `mcp` and `rounds` (`W7-DES-07`, verbatim from `AskToolSet.swift`)**:
   - **16 Read-Only Tools (`kind = Read`)**:
     1. `session_list` (`workflowName?`, `status?`, `limit` `1..=50`, default `20`)
     2. `session_status` (`sessionId` req)
     3. `session_progress` (`sessionId` req, `includeChildren?`)
     4. `session_health` (`sessionId` req)
     5. `session_logs` (`sessionId` req, `stepExecutionId?`, `tail` `1..=200`, default `80`, `contains?`)
     6. `ops_overview` ()
     7. `bot_list` ()
     8. `bot_board` (`botId` req)
     9. `bot_activity` (XOR `sessionId` / `botId`, `afterSequence >= 0`, `limit` `1..=100` req)
     10. `routine_list` (`status?`)
     11. `workflow_list` (`query?`)
     12. `workflow_inspect` (`workflowId` req)
     13. `workflow_validate` (`workflowId` req)
     14. `definition_history` (`workflowName` req, `limit` `1..=50` req)
     15. `model_catalog` (`providerInstanceId?`)
     16. `remote_list` ()
   - **2 Proposal Tools (`kind = Propose`)**:
     17. `propose_action` (`kind` req, `target` obj req, `reason?`) — accepting strictly the 4 operational kinds (`stopSession`, `rerunSession`, `answerBotRequest`, `setBotPaused`)
     18. `propose_workflow` (`definition` obj req, `baseWorkflowId?`) — accepting `applyWorkflow` with full `noko-workflow` production validation, `<= 524_288` bytes, nesting policy check, and `<= 20` validation issues
   - **Strict `remote_list` Projection & Host-Authenticated Turn Authority (`W7-DES-07`, Aligned with §7.2 `U-P7-05`)**:
     - When `startAsk` or `sendAskMessage` creates a running turn on the host, the host persists an immutable **`AskTurnAuthority`** (`LocalOwner | Paired(ApiScope)`) directly into the `ask_turns` row from the host's authenticated request principal (NEVER derived from user-controlled tool inputs, `--scope` workflow-scope flags, or child process UID), together with a cryptographically random 256-bit per-turn **`turn_auth_token`** (persisted as SHA-256 digest in `ask_turns`, invalidated immediately when the turn exits `Running`).
     - Both `rounds` (in-process) and `mcp` (`noko ask tool-server`) authenticate against this single `AskTurnAuthority` and invoke the shared `ToolsExecutor::authorize_remote_list_tool(authority)`: `remote_list` is allowed ONLY for `LocalOwner` or `Paired(Scope::Admin)`; `Paired(Operate)`, `Paired(Read)`, or any missing/invalid/expired/non-running turn authority fails closed with a structured `tool_unauthorized` `ToolResult` returning zero remote data.
     - Even for authorized callers, `remote_list` emits strictly the reduced projection `{ name, serverName, connection }` — NEVER exposing `address`, `serverId`, `grantId`, `scope`, `lastSeenAt`, or credentials into LLM context.
   - Every tool output passes through `AskRedactor` (bot memory secret rules + host additional values + adapter sensitive-text redaction) and deterministic `16 KiB` byte capping, returning `ToolResult` (tool failures are returned as structured results, never crashing the turn).
   - **Draft Secret Protection (`$rielaRetain` / `ask-retain-key`)**: Lazy per-store 32-byte key (`0600`, `O_EXCL` + `link(2)` via `noko-fsafe`) projects protected fields in workflow editor drafts into opaque `$rielaRetain` handles (`^[A-Za-z0-9_-]{43}$`) so secrets never enter the LLM prompt context, and substitutes handles safely during validation and confirm-time application.

4. **Confirmed Actions State Machine & Truthful Crash Recovery (`U-P7-06`, `W7-DES-08`, Proved in `AskRouterPolicy.lean`)**:
   - Exactly 5 typed action kinds with exact required target key sets:
     1. `StopSession { session_id }` (resolves & stores `workflow_id`; session must exist and be non-terminal)
     2. `RerunSession { session_id, step_id }` (resolves & stores `workflow_id`; step must exist in pinned/resolved workflow)
     3. `AnswerBotRequest { request_id, option_id | decline: true }` (request must be `Pending`, unexpired, and `option_id` valid)
     4. `SetBotPaused { bot_id, paused }` (bot must exist)
     5. `ApplyWorkflow { mode: Draft | Store, definition, workflow_id, base_workflow_id?, base_origin_id?, expected_definition_revision? }` (all-or-none base triplet with `base_workflow_id == workflow_id`)
   - **Single-Decision, Authority Propagation & Confirm-Time Re-Validation Invariants**:
     - Non-terminal statuses: `Pending`, `Confirming`. Absorbing terminal statuses: **`Confirmed`, `Failed`, `Indeterminate`, `Dismissed`**.
     - Each action transitions `Pending -> Confirming` or `Pending -> Dismissed` via atomic SQLite CAS (`decide_action`), recording `(claimed_at, runner_id, correlation_id)` inside the `Confirming` row. An action can be decided **at most once** and **never** at or after `expires_at` (`created_at + 24h`, checked on parsed UTC instants -> `action_expired`).
     - Confirm NEVER trusts the stored target blindly: it re-validates the target against live store state at confirm time (including live workflow mutability and `expected_definition_revision` for `applyWorkflow` `store` mode) and requires the re-derived canonical target record to equal the stored record (`action_target_invalid` on drift).
     - **Caller Scope Propagation (`U-P7-09`)**: Confirm propagates the caller's effective `ApiScope` into every executed mutation (verifying `caller_scope.allows(required_scope(action.kind))` before invoking registry/session/bot mutations — closing upstream's `isLocallyTrusted: true` scope-escalation bypass in `applyWorkflow`). `applyWorkflow` with `mode == Draft` performs zero workflow-registry mutations.
     - **Truthful Bounded Settlement & Action-Attributable Crash Recovery (`U-P7-06`, `W7-DES-08`)**: Confirm executes the mutation passing a mandatory action-attribution key `correlation_id = "ask-action:<action_id>"` and runs terminal `complete_action` under a bounded detached settlement scope (separate from caller cancellation). If the host crashes while an action is `Confirming`, recovery probes durable read-only operation evidence and settles strictly by **action-attributable** evidence class with **zero automatic replay**:
       - **`Evidence::Committed` -> terminal `Confirmed`**: Permitted **if and only if** durable state carries an explicit, immutable attribution record matching `correlation_id == "ask-action:<action_id>"` proving **this exact Ask action** committed (specifically: `RerunSession` -> rerun session record carries `initiated_by_correlation_id == "ask-action:<action_id>"`; `StopSession` -> session cancellation audit record carries `correlation_id == "ask-action:<action_id>"`; `AnswerBotRequest` -> `activity_requests[request_id]` resolution record carries `resolved_by_correlation_id == "ask-action:<action_id>"`; `SetBotPaused` -> bot state change record carries `correlation_id == "ask-action:<action_id>"`; `ApplyWorkflow(Store)` -> workflow revision entry carries `change_correlation_id == "ask-action:<action_id>"`; `ApplyWorkflow(Draft)` -> Ask turn draft record carries `applied_action_id == action_id`). Never misreported as `Failed`.
       - **`Evidence::NotApplied` -> terminal `Failed(ask_interrupted)`**: Permitted **if and only if** an authoritative, non-pruned durable target record **positively proves** the mutation could not have committed AND no record carrying `ask-action:<action_id>` exists (specifically: `activity_requests[request_id]` is still `Pending` — single-resolution invariant rules out prior commit; `ApplyWorkflow(Store)` target still sits unchanged at `expected_definition_revision` or absent with zero matching revision history entry; `StopSession` target session is still `Running` with zero cancellation request; `ApplyWorkflow(Draft)` Ask turn draft is unchanged). **Retention Qualification (`design-workflow-runner.md` §5.2 `delete_family_tx`)**: absence of a correlated record from a **prunable** store (such as `RerunSession` finding no correlated child session in `workflow_runtime_sessions`, which existing family retention may have pruned after completion, or `StopSession` finding the target session already deleted by retention) is **NEVER** conclusive negative evidence and MUST NOT be classified as `Evidence::NotApplied` (without disabling existing retention).
       - **`Evidence::Uncertain` -> terminal `Indeterminate(ask_outcome_indeterminate)`**: Covers both (a) **any** matching state or timestamp **without** explicit `ask-action:<action_id>` attribution (unrelated operator cancel, unattributed permission answer, concurrent workflow edit, remote/non-correlated mutation boundary) AND (b) **any incomplete negative lookup against a prunable store** (e.g., `RerunSession` finding no correlated child session in prunable `workflow_runtime_sessions`, or `StopSession` target session already pruned by retention). Every such case MUST settle as absorbing terminal **`Indeterminate(ask_outcome_indeterminate)`** with **zero automatic replay** and an explicit operator diagnostic instructing live inspection before taking further action.

5. **Dual Tool Transports (`mcp` vs. `rounds`, `W7-DES-07`)**:
   - **Selection (`select_transport`)**: Selects `ToolTransport::Mcp` **if and only if** `backend ∈ {CodexAgent, ClaudeCodeAgent}` AND `executable_path` is absolute (resolved via `WorkerExecutable`) AND `NOKO_ASK_TOOL_TRANSPORT` (fallback `RIELA_ASK_TOOL_TRANSPORT`) `!= "rounds"` AND `NOKO_ASK_SCRIPTED_BACKEND` (fallback `RIELA_ASK_SCRIPTED_BACKEND`) is unset; otherwise selects `ToolTransport::Rounds`.
   - **Stdio MCP Tool Server (`noko ask tool-server`)**: Hidden subcommand launched by vendor CLIs with `--session-store`, `--working-dir`, `--conversation`, `--turn`, `--handoff <file|fd>` (carrying redaction values + ephemeral `turn_auth_token`, backward-compatible alias `--redaction-values`), optional `--scope` (workflow scope metadata only — NEVER used as API authorization). Receives a **secret-free** child environment constructed from a strict allowlist (never propagating secret-named or bound-secret values). The handoff payload (redaction values + `turn_auth_token`) is delivered via an inherited pipe fd where supported or an `noko-fsafe` `0700` dir / `0600` `O_EXCL|O_NOFOLLOW` JSON file deterministically cleaned on exit and scrubbed on host startup (`U-P7-13`), and `ask-retain-key` is created via `noko-fsafe` (`0700` dir, `O_NOFOLLOW`, `fsync` before `link`). Implements sequential newline-delimited JSON-RPC 2.0 (`initialize`, `tools/list`, `tools/call`, silent notifications; MCP server name `"riela-ask"` preserved on wire for vendor allow-list compatibility `mcp__riela-ask__<tool>`). On **every** `tools/call`, verifies `(conversation_id, turn_id)` is `Running` AND validates `turn_auth_token` constant-time against the `ask_turns` row's SHA-256 digest to load the immutable host-authenticated `AskTurnAuthority` (failing closed with `tool_unauthorized` if missing, invalid, expired, or non-running — never trusting child UID or tool inputs).
   - **Host-Run `rounds` Transport**: Text-protocol loop (`<= 12` rounds, max `8` tool calls parsed per round) executing the exact same `ToolsExecutor` in-process with the host's `AskTurnAuthority` for API vendors, Cursor, or hosts without a self-executable binary, plus `ScriptedBackend` for deterministic testing.

---

## 9. Formal Verification Architecture (`formal/NokoSpec/Services/`, D17 & D21)

Five new Lean 4.36.0 specification and proof modules live under `formal/NokoSpec/Services/`, aggregated by `formal/NokoSpec/Services.lean` and imported in `formal/NokoSpec.lean`. All modules use Lean core + `Std` only (zero Mathlib), compile under `-DwarningAsError=true`, contain **zero `sorry` and zero `admit` tactics** (and avoid naming functions `admit`), and reuse existing `NokoSpec.Common.{AssocMap, ListLemmas, Rel}` where applicable.

| Lean 4 Module (`formal/NokoSpec/Services/`) | Modeled Rust Crates & Owning Plan | Core Executable Definitions | Mandatory Substantive Proved Theorems |
|---|---|---|---|
| `PluginSystem.lean` | `noko-plugin`, `noko-app-core`, `noko-server` (`p6-plugin-host-catalog.md`, `D16`, `D20`) | `PluginId`, `SemVer`, `Platform`, `HostScope`, `SandboxMode` (`auto \| seatbelt \| bubblewrap \| container`), `ActionSpec`, `PluginManifest`, `validateManifest`; `PluginRecord`, `LifecycleOp`, `applyLifecycle`; `resolveWorkflowId` (governed `noko/<name>` / legacy `riela/<name>` or valid custom `<namespace>/<slug>` -> unique `(pluginId, action, pinnedExecutable)`; reserved prefixes remain excluded or governed under `D-P11-CUSTOM-NAMESPACE`); `HostPaths`, `SandboxIpcProfile` (`generalCommand \| pluginIpc`), `ConfinementState`, `launchPlugin`, `BearerTokenKind` (`pluginToken \| clientKey \| missing`), `dispatchHttpBearer`, `PluginInvocationContext`, `HostTransport` (`pluginSocket \| apiHttp`), `HostOperation` (`scoped \| ownerControl`), `authorizeHostCall`. | 1. **Manifest validity & mandatory confinement**: Accepted manifest has valid non-excluded ID, non-Apple/non-kaiba workflow IDs, unique action names, valid non-`"none"` sandbox mode, host platform compatibility, and `hostVersion >= minNokoVersion`.<br>2. **Lifecycle safety**: `unlink` never deletes linked source directories; `disable` prevents workflow resolution; `update` rejects `Linked` plugins.<br>3. **Deterministic resolution & anti-escalation**: `resolveWorkflowId` rejects all excluded Apple/kaiba IDs, fails closed on disabled/missing/ambiguous bindings, returns a unique manifest-pinned executable, and is invariant to caller arguments/variables.<br>4. **Confinement, dual-transport reachability & owner isolation (`W7-DES-02`)**: `launchPlugin` fails closed whenever OS/container confinement is unavailable, rejects any mount overlapping reserved owner paths (`control.sock`, `operator/`, `api-auth/`, `web-auth/`), mounts and allows ONLY `HostPaths.pluginSocketPath` under `pluginIpc` (making scoped calls reachable on Seatbelt, Bubblewrap, and Container while keeping `control.sock` unreachable), and `dispatchHttpBearer` routes `noko_plg_` tokens strictly to `PluginInvocationRegistry` (never falling through to `ApiKeyStore`/owner/anonymous on revocation). Effective scopes equal `declared ∩ policyCeiling`; **every `ownerControl` op is unconditionally denied for every plugin token on BOTH `pluginSocket` and `apiHttp`**. |
| `ServerAuthSandbox.lean` | `noko-server`, `noko-graphql`, `noko-sandbox` (`p6-server-http-graphql.md`, `p6-sandbox-publicweb.md`) | `ApiScope` (`read < operate < admin`), `ScopePolicy.requiredScope` (exhaustive over all 98 roots), `authorizeDocument` (all operations, fail-closed on unknown field, `Query.remotes` + `Query.pairingGrants` admin-only); `EnvelopeLimitCheck` (selected-operation-only `reportAttempt` check: `5 MiB` iff selected op is `reportAttempt`-only, `2 MiB` for all other selected ops including mixed roots and unselected `reportAttempt`, `4 MiB` decoded `reportAttempt` cap); `BearerDispatch` (Stage 1 `noko_plg_` -> `PluginInvocationRegistry`, Stage 2 `ApiKeyStore`, no fallthrough); `PasskeyState`, `beginCeremony`, `finishCeremony`, `beginDevice`, `revokeUser`, `revokeCredential`, `isSessionValid`; `RequestGate` (Host/Origin/CSRF/Content-Type precedence, percent-decoded NUL path rejection); `SandboxBackend`, `selectBackend`, `SandboxIpcProfile`, `SandboxPaths`, `validateSandboxPolicy` (disjoint credentials/writes, reserved owner path exclusion even under ancestor mounts, env allowlist, no `LD_*`/`DYLD_*`, no silent unsandboxed fallback, cBPF seccomp socket/io_uring soundness). | 1. **Scope order & fail-closed monotonicity**: `read < operate < admin` is a strict total order; `authorizeDocument` never grants unknown/unclassified fields; `read` never authorizes mutations, `pairingGrants`, or `remotes`; `operate` never authorizes admin mutations; higher scope monotonically permits everything a lower scope permits.<br>2. **Selected-operation envelope & report-size soundness (`W7-DES-01`)**: An unselected operation containing `reportAttempt` or a mixed-root selected operation NEVER widens the `2 MiB` cap; a valid `<= 4 MiB` `reportAttempt`-only selected operation within `5 MiB` HTTP envelope is accepted; `> 4 MiB` decoded report or `> 5 MiB` HTTP envelope is rejected.<br>3. **Passkey single-use, isolated rate buckets & immediate revocation**: Every ceremony is consumed at most once; pending ceremonies (`<= 256`), device codes (`<= 256`), and sessions (`<= 1024`) stay bounded independently; revoking a user or credential immediately makes `isSessionValid = false`.<br>4. **CSRF/Host/Origin/path gate, bearer dispatch & sandbox confinement soundness (`W7-DES-02`)**: Non-GET/HEAD browser requests require valid Host, Origin, CSRF, and JSON media type; decoded NUL/`.`/`..` paths are rejected; revoked/unknown `noko_plg_` tokens never fall through to `ApiKeyStore`/owner; validated sandbox excludes `/` and all reserved owner paths (including ancestor mounts), keeps credentials disjoint from writable roots, blocks `LD_*`/`DYLD_*`, never falls back unsandboxed, rejects `io_uring` (`425..427`), and permits `AF_UNIX` `SOCK_STREAM` only under `pluginIpc` targeting `plugin-api.sock`. |
| `PublicWebPolicy.lean` | `noko-publicweb` (`p6-sandbox-publicweb.md`) | `Ipv4Addr` (4 octets / `UInt32`), `Ipv6Addr` (`UInt128` / 8 `UInt16`), `IpAddr`, `isPublicIpv4` (blocking all 15 CIDRs with exact C1 `192.0.0.9`/`192.0.0.10` RFC 6890 exceptions), `isPublicIpv6`, `isPublicIp`; `checkResolvedAddrs` (`1 <= len <= 128` and all public -> pinned IP); `RedirectState`, `stepRedirect` (`<= 3` hops, re-validates destination & pattern); `BrowserChannel` (`guardedRoute \| directSocket \| webSocket \| webRtc \| webTransport \| serviceWorker`), `BrowserMethod`, `allowBrowserEgress`; `validateXmlBytes` (DOCTYPE/DTD rejection); `validateFetchRequest`. | 1. **IPv4 blocklist completeness & C1 parity**: `isPublicIpv4` returns `false` for every address in the 15 blocked CIDRs except `192.0.0.9` and `192.0.0.10`, and returns `true` for `192.0.0.9` and `192.0.0.10` identically across HTTP and Browser modes.<br>2. **IPv6 & IPv4-mapped soundness**: `isPublicIpv6` rejects `::`, `::1`, `fc00::/7`, `fe80::/10`, `ff00::/8`, `2001::/23`, `2001:db8::/32`, `2002::/16`, `3fff::/20`, and delegates `::ffff:0:0/96` identically to `isPublicIpv4`.<br>3. **All-answers-public & pin integrity**: `checkResolvedAddrs` rejects empty lists, lists `> 128`, and any list containing a single non-public IP; whenever it returns `ok pinned`, `isPublicIp pinned = true` and `pinned ∈ addrs`.<br>4. **Mediated browser egress & redirect soundness**: `allowBrowserEgress` rejects direct sockets, WebSockets, WebRTC, WebTransport, service workers, blocked resource types, and non-`GET`/`HEAD` methods; every allowed navigation/subresource/redirect hop passes `isPublicIp`, `checkResolvedAddrs`, and `stepRedirect` (`<= 3` hops).<br>5. **XML DTD rejection**: Any XML input with a DOCTYPE/DTD subset is rejected. |
| `BotPairingAuth.lean` | `noko-pairing`, `noko-remote`, `noko-bot`, `noko-modelcatalog` (`p7-bots-pairing.md`) | `validatePairingAddress` (URL + hardened IPv4/IPv6 + TLS rule); `PeerBucketTable`, `PairingCodeSlot`, `GrantActivation` (`provisional \| active \| revoked`), `isGrantUsable` (`activation == active`), `AuditRecord` (`redeemIntent \| redeemCommitted \| redeemAborted \| redeemRolledBack \| redeemUncertain`), `RedeemFailureBoundary` (`auditIntentFail \| preRenameFail \| postRenameDirSyncFail \| commitAuditFail \| activatePreRenameFail \| activateDirSyncFail`), `mintCode`, `redeemCode`, `rotateAuditLog` (preserving unresolved records), `reconcileStartup` (uncertainty-over-commit precedence); `RemoteRegistry` (`add`, `remove`, `use`, `routeSelector` denying ALL explicit non-local selectors for paired grants, `ReceivedIdentityEvidence`, `verifyRemoteOrigin` requiring >=1 positive received signal and all signals matching `record.serverId`); `BoardGroup` (5 lanes), `classifySessionItem`, `classifyTaskItem`, `itemLt`; `PermRequestState`, `answerPermRequest`; `BotJobLedger`, `decideBotJob`, `validateLookAroundReadOnly`. | 1. **Pairing address security (`U-P6-02`)**: Accepted address is never `localhost`, `*.localhost`, `*`, `0.0.0.0/8`, `127.0.0.0/8`, `169.254.0.0/16`, multicast, `::`, `::1`, `fe80::/10`, or mapped equivalents; plain `http` is accepted iff the host is a canonical private literal (`10/8`, `172.16/12`, `192.168/16`, `100.64/10`, `fc00::/7`).<br>2. **Resilient per-peer lockout, shared provisional-activation gate & uncertainty-precedence reconciliation (`W7-DES-05`)**: Failed attempts from peer `p₁` lock out only `p₁` without deleting or mutating `PairingCodeSlot` for unrelated peer `p₂`; a code is redeemed at most once and never at/after `expiresAt`; invalid/secret-leaking `clientName` does not consume code or increment peer count; `isGrantUsable` returns `false` for every `provisional` or `revoked` grant across ALL readers; `active` activation occurs strictly after durable `redeemCommitted`; `rotateAuditLog` preserves all unresolved records; `reconcileStartup` gives `redeemUncertain` strict precedence over any earlier `redeemCommitted` and revokes any `provisional` or uncertain grant while keeping `code.used_at` set, so **zero unaudited or provisional grant is ever usable by any live reader or after restart, and no `redeemAborted` ever coexists with a usable grant**.<br>3. **Total anti-re-forwarding & positive multi-shape peer identity (`W7-DES-06`)**: Paired `RequestGrant` routes `none`/`some "local"` to `Local` and **denies every explicit non-local or `"*"` selector** before credential lookup; `verifyRemoteOrigin` accepts iff >=1 positive received identity signal (envelope `X-Noko-Server-Id` / `extensions.origin` and/or payload `origin`) is present and ALL received signals equal `record.serverId`, rejecting zero-signal (`remote_identity_unverifiable`), malformed, or mismatched responses with zero returned data and zero metadata mutation.<br>4. **Bot board partition & total order**: Every session/task maps to a unique lane; `itemLt` is irreflexive and transitive, with every pinned item preceding every unpinned item.<br>5. **Permission single-resolution & job idempotency**: A permission request resolves at most once and never after expiry; an already-recorded job period key is never re-dispatched; `look-around` rejects any writable/mutating policy. |
| `AskRouterPolicy.lean` | `noko-ask` (`p7-ask-routing.md`) | `AskContext`, `validateContextFlags`; `selectTransport` (`mcp \| rounds`, refusing `official/cursor-sdk`); `AskTurnAuthority` (`localOwner \| paired ApiScope`), `McpHandoffToken`, `resolveMcpTurnAuthority`; `AskToolName` (exact 16 read + 2 proposal tools), `authorizeRemoteListTool` & `projectRemoteListItem` (`{name, serverName, connection}` only); `AskBudgets`, `AskUsage`, `checkTurnAdmission`, `reserveToolCall`, `addToolBytes`; `ActionKind` (5 kinds), `validateProposal` (exact key sets), `ActionStatus` (`pending \| confirming \| confirmed \| failed \| indeterminate \| dismissed`), `RecoveryEvidence` (`attributedCommitted \| conclusiveNotApplied \| prunableLookupIncomplete \| unattributedOrUncertain`), `decideAction`, `confirmAction`, `recoverConfirming`; `DraftProjection`, `projectDraft`. | 1. **Transport selection, exact 18-tool catalog & MCP/rounds authority equivalence (`W7-DES-07`)**: `selectTransport = .mcp` iff backend is `codexAgent` or `claudeCodeAgent`, executable path is absolute, override `!= "rounds"`, and unscripted; `official/cursor-sdk` always refused; `resolveMcpTurnAuthority` fails closed on missing/invalid/non-running turn tokens (never falling back to child UID or workflow scope); for every principal (`localOwner`, `paired .admin`, `paired .operate`, `paired .read`), `mcp` and `rounds` yield identical `authorizeRemoteListTool` decisions and identical `{name, serverName, connection}` projections.<br>2. **Budget conservation invariants**: Admitted turns `<= 50`, messages `<= 200`, tool calls `<= 24`/turn & `<= 400`/conv, bytes within caps.<br>3. **Proposal, caller-scope & confirm-time re-validation soundness**: `propose_action` rejects `applyWorkflow` and unknown kinds; `confirmAction` requires `callerScope.allows(requiredScope action.kind)` AND live re-derived record equality (including live mutability/revision for `applyWorkflow` `store` mode), while `mode = .draft` produces zero registry mutations.<br>4. **Single-decision, 24h expiry & retention-aware action-attributable crash recovery (`W7-DES-08`)**: Every action transitions out of `Pending` at most once and never at/after `createdAt + 86400`; terminal states `{confirmed, failed, indeterminate, dismissed}` are absorbing; `recoverConfirming` settles as `confirmed` **only** on `attributedCommitted` (carrying `ask-action:<action_id>`), `failed` only on `conclusiveNotApplied` (authoritative non-pruned target proving non-execution), and settles BOTH `prunableLookupIncomplete` (e.g., absent rerun child in prunable session history under `design-workflow-runner.md` §5.2) AND `unattributedOrUncertain` as `indeterminate` with **zero automatic replay**.<br>5. **Draft secret non-exposure**: Every protected field in `projectDraft` is replaced by a retain handle or `<redacted>`. |

**Hub Wiring Verification Command**:
```bash
rg -qx 'import NokoSpec\.Services' formal/NokoSpec.lean \
  && (for m in PluginSystem ServerAuthSandbox PublicWebPolicy BotPairingAuth AskRouterPolicy; do \
        rg -qx "import NokoSpec\.Services\.${m}" formal/NokoSpec/Services.lean || exit 1; \
      done) \
  && (cd formal && lake build && ! grep -rnE '\bsorry\b' NokoSpec NokoSpec.lean && ! grep -rnE '\badmit\b' NokoSpec/Services NokoSpec/Services.lean)
```

---

## 10. Phase 6 & Phase 7 Implementation Plan Partitioning

All Phase 6 and Phase 7 work maps cleanly onto the **6 target Rust implementation plans** under `impl-plans/active/`:

| # | Implementation Plan (`impl-plans/active/`) | Rust Crate(s) | Lean 4 Module(s) | Primary Scope |
|---|---|---|---|---|
| 1 | `p6-server-http-graphql.md` | `noko-graphql`, `noko-server`, `noko-telemetry`, `noko-hook` | `ServerAuthSandbox` | `async-graphql` unified executable schema (zero dead stubs), `axum` HTTP server, connection/body limits, CSRF/Host/Origin security gate, scoped `ApiKeyStore` (`U-P6-01`), `webauthn-rs` passkeys, `noko-fsafe` static SPA resolver (no `/note`), distributed worker router, serving controller/admission, OTLP telemetry, vendor hooks. |
| 2 | `p6-sandbox-publicweb.md` | `noko-sandbox`, `noko-publicweb` | `ServerAuthSandbox`, `PublicWebPolicy` | Unified strict Seatbelt (macOS), Bubblewrap + direct-fd-3 BPF seccomp (Linux, zero `/bin/sh`), OCI container launcher, cross-process admission pool, credential projection, hidden node worker; pure-Rust SSRF IP guard, all-answers-public DNS + pinned TLS dialer, 3-hop redirect reader, DOCTYPE-rejecting XML/RSS/HTML parser, browser bridge, zeroized Exa discovery POST. |
| 3 | `p6-plugin-host-catalog.md` | `noko-plugin`, `noko-adapter` | `PluginSystem` | `D20` `herdr`-style `noko-plugin.toml` manifest parser/validator, owner-only plugin registry & lifecycle (`install`..`log`), deterministic workflow ID resolution (`noko/*` + legacy `riela/*`, excluding Apple `D16` and `kaiba/*`), subprocess runner with `NOKO_PLUGIN_*` env + per-invocation `NOKO_PLUGIN_AUTH_TOKEN` host authorization, 66 built-in core/data/git/memory/kv/cache/routine/workflowops/media/publicweb/worker/persona/time/voice/HA plugins, and concrete `NodeAdapter`/`FollowUpSender` (in-process ACP with drained permission lifetime, stdio, command, container, plugin, scenario). |
| 4 | `p7-cli-noko-root.md` | `noko-app-core`, `noko-events`, root `noko` package | `PluginSystem`, `ServerAuthSandbox` | Host profiles, separated `control.sock` + `plugin-api.sock` (macOS + Linux), daemon & `[[startup]]` supervision, web workflow-editor runtime, `noko-events` contracts/serve/receipts/replays/native sources (`cron`, `file-change`, `telegram`, `discord`, `slack`, `matrix` with `U-P7-01`/`U-P7-02` fixes, supervised `webhooky` plugin stream, outbound `[[events]]` hooks), and all 32 retained `noko` CLI subcommands (`noko-cliargs` + `noko-surface` bijection, `serve --help` exit 0, `voice`, `setup container`, `doctor`/`storage`/`gc`). |
| 5 | `p7-bots-pairing.md` | `noko-bot`, `noko-modelcatalog`, `noko-pairing`, `noko-remote` | `BotPairingAuth`, `ServerAuthSandbox` | Domain bots store/linker, bounded activity journal/reducer/permission requests, 5-lane board projector & list state, audited Markdown memory codec (`bot-<id>`), scheduled jobs (`upkeep`, static read-only `look-around`) & suggestions; model/provider catalog & passive probe; hardened pairing address validator (`U-P6-02`), single-use pairing codes & pre-auth redeem route, total fail-closed `ScopePolicy` (`U-P7-05`), server identity & audit log; remote registry, anti-re-forwarding routing, and `--remote`/`--all-remotes` fanout. |
| 6 | `p7-ask-routing.md` | `noko-ask` | `AskRouterPolicy` | Ask Noko domain models/budgets/SQLite store, 16 read-only tools + 2 proposal tools, `AskRedactor`, lazy `ask-retain-key` & `$rielaRetain` draft projection, 5 confirmed action kinds with atomic CAS / 24h expiry / confirm-time live re-validation / bounded detached settlement (`U-P7-06`), dual tool transports (hidden `noko ask tool-server` stdio MCP server vs host-run `rounds` loop), 5s heartbeat & stale-turn recovery, remote Ask routing, scripted backend, and `noko ask` CLI subcommands. |

---

## 11. Upstream Defect Remediation Ledger (D21)

Per binding decision `D21`, `noko` does **NOT** port buggy, fragile, or insecure upstream behavior from `riela` or `vemna`. Every defect below is remediated directly in this design and mirrored into `design-docs/specs/design-verification-cutover.md`:

| ID | Upstream Source (`riela` / `vemna`) | Upstream Defect / Weakness | `noko` Remediation | Owning Plan / Lean Spec |
|---|---|---|---|---|
| `U-P6-01` | `riela/Sources/RielaServer/RielaAPIKeyStore.swift:46` | `effectiveScope` defaults missing `scope` to `.admin` (fail-open privilege escalation on malformed/legacy records). | Require explicit `scope` on all newly issued keys; default legacy records lacking `scope` fail-closed to `Scope::Read` unless explicitly migrated by operator. | `p6-server-http-graphql.md` / `ServerAuthSandbox.lean` |
| `U-P6-02` | `riela/Sources/RielaServer/RielaPairingAddress.swift:25,39-61` | Accepts `*.localhost`, `0.0.0.1` (`0.0.0.0/8` non-zero), `::ffff:0.0.0.1`, `169.254.169.254` (link-local/cloud metadata) over HTTPS, multicast `224.0.0.0/4`, and `fe80::/10` link-local IPv6 over plain HTTP. | Reject `localhost`, `*.localhost`, `*`, full `0.0.0.0/8`, `127.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/4`, `240.0.0.0/4`, `::`, `::1`, `fe80::/10`, `ff00::/8`, and mapped IPv4 equivalents; allow plain HTTP strictly for RFC1918, CGNAT, and ULA literals. | `p7-bots-pairing.md` / `BotPairingAuth.lean` |
| `U-P6-03` | `riela/Sources/RielaServer/RielaWebRequestSecurity.swift:18,25`; `RielaPasskeyService.swift:43` | Uses non-constant-time string equality (`==`) for CSRF tokens and case-sensitive `Host` header comparison without duplicate-`Host` rejection. | Enforce constant-time comparison for CSRF and bearer tokens, normalize ASCII hostname case in `Host`, and reject duplicate `Host` headers before routing. | `p6-server-http-graphql.md` / `ServerAuthSandbox.lean` |
| `U-P6-04` | `riela/Sources/RielaServer/RielaStaticAssetResolver.swift:3-9,53-62,103-109` | Exposes `/note` and `GET /note/register` (kaiba leak) and resolves static assets via non-atomic `resolvingSymlinksInPath()` + `fileExists` + `Data(contentsOf:)` (TOCTOU symlink race). | Remove `/note` and `/note/register` completely (`D1`-`D13`) and serve static files exclusively through `noko-fsafe::Root` (`openat(O_NOFOLLOW)` per component). | `p6-server-http-graphql.md` |
| `U-P6-05` | `riela/Sources/RielaServer/RielaAPIKeyStore.swift:286-299` | `withStoreLock` creates/opens store roots via `FileManager.createDirectory` without `O_NOFOLLOW` or `fstat` owner/mode checks on root dir or lockfile. | Route API key, passkey, server identity, pairing audit, and remote credential stores through `noko-fsafe::Root` (`0700` dir, `0600` regular owner-only atomic writes) + `noko-flock`. | `p6-server-http-graphql.md`, `p7-bots-pairing.md` |
| `U-P6-06` | `riela/Sources/RielaAdapters/NativeProcessSandbox.swift:78-83`; `SeatbeltSandbox.swift:168,181,209-212` | Linux Bubblewrap launches `/bin/sh -c` to bind seccomp fd 3; legacy `SeatbeltSandbox` silently falls back to **unsandboxed** execution under `auto` when `sandbox-exec` is absent and grants blanket `(allow file-read*)` + `(allow mach-lookup)`. | Pass seccomp BPF directly on `fd 3` via `noko-procrun` `ExtraFiles` (zero `/bin/sh`); unify strict confinement so sandboxed runs never fall back to unsandboxed execution and never emit blanket `(allow file-read*)` or unrestricted `(allow mach-lookup)`. | `p6-sandbox-publicweb.md` / `ServerAuthSandbox.lean` |
| `U-P6-07` | `riela/Sources/CRielaPublicWeb/CRielaPublicWeb.c:158-203,289-303` | C FFI (`libcurl` + `libxml2`), detached non-cancellable DNS pthreads, and compiler-optimizable `memset` on Exa/OpenRouter auth header buffer. | Pure-Rust `noko-publicweb` over `noko-httpx` (`reqwest`/`hyper`/`rustls`, `quick-xml`, `feed-rs`, `scraper`), cancellable Tokio DNS semaphore (`<= 8`), and `zeroize::Zeroizing` on auth buffers. | `p6-sandbox-publicweb.md` / `PublicWebPolicy.lean` |
| `U-P6-08` | `riela/Sources/RielaAddons/NativeBundleAddonResolver.swift`; `vemna/impl-plans/active/p6-addon-catalog.md` | Heavy `dlopen` C ABI / custom long-lived JSON-RPC addon worker process and `kaiba/*` / Apple workflow plugin coupling. | Replace with `D20` `herdr`-style `noko-plugin.toml` manifest + bounded subprocess runtime with per-invocation `NOKO_PLUGIN_AUTH_TOKEN`, zero custom RPC/ABI, zero core-to-plugin coupling, excluding `kaiba/*` and Apple (`D16`). | `p6-plugin-host-catalog.md` / `PluginSystem.lean` |
| `U-P7-01` | `riela/Sources/RielaCLI/EventLiveServe+{Telegram,Discord}.swift`; `vemna/design-docs/user-qa/qa-upstream-findings.md` (F1) | Telegram and Discord `offsetPath` config values are joined without containment checks, allowing `../` path traversal and absolute file writes outside `eventRoot`. | Enforce `event_root_relative` + `noko-fsafe::Root` (`O_NOFOLLOW`) containment across ALL event sources (`telegram`, `discord`, `slack`, `matrix`, `webhooky`, `file-change`, `cron`). | `p7-cli-noko-root.md` |
| `U-P7-02` | `riela/Sources/RielaCLI/EventLiveServe+Discord.swift`; `vemna/impl-plans/active/p7-cli1-events-sources.md:43-44` | Discord decodes `filters.ignoreSelf` and `filters.requireMention` but silently ignores them during message filtering. | Enforce `filters.ignore_self` and `filters.require_mention` explicitly in `noko-events` Discord source (failing config validation if enabled without resolved bot/application identity). | `p7-cli-noko-root.md` |
| `U-P7-03` | `riela/Sources/RielaCLI/ProductionNodeAdapter+XDigest.swift`; `vemna/design-docs/user-qa/qa-upstream-findings.md` (F5) | `x-digest` hardcodes personal default account `"@tacogips"` when no account is configured. | Require explicit account configuration (config field or `NOKO_X_DIGEST_ACCOUNT`), failing closed with `INVALID_CONFIG` when absent. | `p6-plugin-host-catalog.md` |
| `U-P7-04` | `riela/Sources/RielaGraphQL/GraphQLSchemaGenerator.swift`; `vemna/impl-plans/active/{p6-graphql-schema,p7-cli3-serve}.md` | Publishes 17 dead unexecutable GraphQL root fields in the SDL; `serve --help` exits `1` with raw JSON usage error. | Omit dead unexecutable GraphQL stub fields (`async-graphql` guarantees every schema field has a resolver); make `noko serve --help` print clean usage on stdout and exit `0` (`D15`). | `p6-server-http-graphql.md`, `p7-cli-noko-root.md` |
| `U-P7-05` | `riela/Sources/RielaServer/RielaAPIScopePolicy.swift:3-15` | Runtime scope check uses a mutation **deny-list** (`adminMutationFields`) that fails **open** (allows `operate`) for any newly added or unrecognized mutation. | Replace with a total fail-closed `required_scope(root, field) -> Option<Scope>` table where unknown/unclassified fields are denied at runtime and caught by SDL bijection tests. | `p7-bots-pairing.md`, `p6-server-http-graphql.md` / `ServerAuthSandbox.lean` |
| `U-P7-06` | `riela/Sources/RielaCLI/Ask/Actions/`; `vemna/impl-plans/active/p7b-ask-actions.md:38-40` | Cancelling caller context or crashing after CAS-claiming an Ask action leaves the action permanently stuck in `confirming`, and blindly marking it `Failed` (or treating unattributed state changes / absent records in prunable stores as definitive) risks duplicate replays or false attribution. | Run mutation with mandatory `ask-action:<action_id>` correlation + terminal `complete_action` under a bounded detached settlement scope, and reconcile crash-interrupted `Confirming` rows strictly by retention-aware, action-attributable evidence into `Confirmed` (explicit `ask-action:<action_id>` attribution), `Failed(ask_interrupted)` (authoritative non-pruned target conclusively proving non-execution), or absorbing `Indeterminate(ask_outcome_indeterminate)` (any unattributed match or incomplete negative lookup in a prunable store such as `workflow_runtime_sessions` under `design-workflow-runner.md` §5.2) with zero automatic replay. | `p7-ask-routing.md` / `AskRouterPolicy.lean` |
| `U-P7-07` | `riela/Sources/RielaCLI/AppControl/`; `vemna/impl-plans/active/p7-cli3-serve.md:63-66` | Local Unix control socket is macOS-only and lacks OS-enforced confinement and separated plugin-scoped transport/auth isolation. | Support owner-only Unix domain sockets on both macOS and Linux via one shared `noko-app-core::HostPaths` layout (`control.sock` pathname-only + `operator/control.secret` vs `plugin/plugin-api.sock`), enforcing mandatory `noko-sandbox` Plugin IPC Profile (allowing `plugin-api.sock` reachability on Seatbelt/Bubblewrap/Container while excluding all reserved owner paths even under broad mounts) plus Stage 1 `noko_plg_` HTTP bearer dispatch before `ApiKeyStore`. | `p7-cli-noko-root.md`, `p6-plugin-host-catalog.md` / `PluginSystem.lean` |
| `U-P7-08` | `riela/Sources/RielaServer/{RielaAPIKeyStore,RielaPairingHTTP,RielaPairingAudit}.swift` | Unauthenticated `POST /api/v1/pairing/redeem` uses a global 5-attempt slot-deletion counter (enabling cross-client pairing DoS), lacks per-IP throttling (audit disk-fill DoS), logs `remoteAddress: nil`, swallows audit errors (`try?`), silently overwrites unexpired pending codes, and has no durable audit-before-grant commit boundary. | Replace global slot burn with bounded per-peer 5-attempt lockout, enforce three-phase provisional-activation commit under `api-keys.lock` (`redeem_intent` + `fsync` -> `Provisional` store write unusable by ALL readers -> `redeem_committed` + `fsync` -> `Provisional -> Active` flip, with pre-rename `redeem_aborted`, post-rename lock-held revocation `redeem_rolled_back` / `redeem_uncertain`, audit rotation carry-forward of unresolved records, uncertainty-over-commit Startup Reconciliation, and operator recovery via `noko serve pairing list` / `noko serve pairing revoke --grant <id>`), record peer IP and `mint_replaced`, validate `pairingCode` digest on load, scrub expired digests, and zeroize raw secrets. | `p7-bots-pairing.md`, `p6-server-http-graphql.md` / `BotPairingAuth.lean` |
| `U-P6-09` | `riela/Sources/RielaServer/RielaHTTPRequestParser.swift:62-85,120-134`; `WorkflowDefinitionGraphQL.swift:373-375` | HTTP parser checks NUL before percent-decoding (allowing `/%00foo`), allows bare CR/LF in headers, re-parses O(N^2) per chunk; GraphQL `workflowDefinitionHistory(limit:)` only matches `Double` and silently drops integer literals. | Use `axum`/`hyper` with pre-routing normalized-path NUL/traversal guard and `async-graphql` typed integer arguments. | `p6-server-http-graphql.md` / `ServerAuthSandbox.lean` |
| `U-P6-10` | `riela/Sources/RielaServer/RielaPasskeyStore.swift:119-128`; `RielaPasskeyService.swift:94-97` | Passkey store writes atomically before `chmod 0600` (world-readable window), skips `O_NOFOLLOW`/`fsync`; `admitStart()` shares one 60/min quota and cap across unauthenticated `device/start` and passkey login/registration (cross-endpoint DoS). | Persist `credentials.json` via `noko-fsafe` (`0700` dir, `0600` temp + `fsync` + rename + dir `fsync`, `O_NOFOLLOW`) and isolate `device/start` rate/capacity buckets from login/registration ceremonies. | `p6-server-http-graphql.md` / `ServerAuthSandbox.lean` |
| `U-P6-11` | `riela/Sources/RielaCLI/PublicWebHTTP.swift:134-136`; `Resources/PublicWebBrowser.py:37-39,94-104` | Pre-transport IP check (`^[0-9.]+$`) misses hex IPv4 literals (`0x7f000001`); Playwright bridge lacks 128-address DNS cap, bounded DNS timeout, and `getpeername()` pin check, and allows untrusted page JS cross-origin `POST`s. | Reject hex/octal/legacy numeric IPv4 spellings upfront in `parse_destination`, enforce offline/sandboxed Chromium egress mediation (`service_workers="block"`, WebRTC/WebTransport/WebSocket blocked, `GET`/`HEAD` only) routing every navigation/subresource/redirect through the single guarded `is_public_ip` + 128-address DNS + `getpeername()` fetch contract. | `p6-sandbox-publicweb.md` / `PublicWebPolicy.lean` |
| `U-P7-09` | `riela/Sources/RielaCLI/Ask/Actions/{AskWorkflowMutation.swift:44-47,AskActionProposer.swift:59-63}`; `APIKeyGraphQLAuthorization.swift:20-25` | `applyWorkflow` executes registry mutations with `isLocallyTrusted: true` (bypassing caller API key scope) and skips live mutability/revision re-validation at confirm time; `requireClientKey == false` silently grants full local trust. | Propagate caller effective `ApiScope` through `AskActionService::confirm` into every mutation, re-validate live workflow mutability and `expected_definition_revision` on confirm, and constrain anonymous local requests explicitly. | `p7-ask-routing.md`, `p6-server-http-graphql.md` / `AskRouterPolicy.lean` |
| `U-P7-10` | `riela/Sources/RielaCLI/{RielaClientFamilyArguments.swift:142-146,ScopedParityCommands.swift:571-585}`; `RielaHook/RielaHook.swift:3-7` | CLI `hook` accepts `codex\|claude\|cursor` while `RielaHook.HookVendor` only allows `claude-code\|codex\|gemini` (crashing `hook claude`/`hook cursor`) and synthesizes dummy payload instead of reading stdin. | Unify `HookVendor` (`codex`, `claude`/`claude-code`, `cursor`, `gemini`) and read hook JSON from stdin by default (explicit `--dry-run` for synthetic test payloads). | `p6-server-http-graphql.md`, `p7-cli-noko-root.md` |
| `U-P7-11` | `riela/Sources/RielaCore/BotActivity/ActivityReducer.swift:181-189`; `BotMemoryWriter.swift:60-109`; `vemna/internal/bot/store/bots.go:210-231` | `trimToolCalls` only evicts terminal calls (unbounded `state_json` growth); `upkeep` allows wiping 100% of 1-3 notes; `DeleteBot` allows deleting bots with running sessions; `BotRecord.slug` can end with trailing `-`; `ParsedBotOptions` silently ignores inapplicable flags. | Enforce hard total `toolCalls` cap, protect `1..=3` notes from total wipe in `upkeep`, block `DeleteBot` on active running sessions unless `--force`, trim trailing `-` after 63-byte truncation, and use typed per-subcommand `noko_cliargs::Scanner` parsers. | `p7-bots-pairing.md`, `p7-cli-noko-root.md` / `BotPairingAuth.lean` |
| `U-P7-12` | `riela/Sources/RielaCLI/Remotes/{RemoteBotsProvider.swift:148-203,RemoteRouting.swift:11-25,BotsGraphQLProvider+RemoteRouting.swift:17-30}`; `RemoteAskProvider.swift:29-41` | Paired callers can pass explicit non-local selectors to reach host-held remote credentials; remote `serverId` mismatch (or missing origin) is silently tagged `"unverified"` instead of rejected and still mutates `lastSeenAt`; `--all-remotes` aborts all healthy remotes on one bad peer. | Deny ALL explicit non-local/fanout selectors from paired grants before credential lookup; emit `X-Noko-Server-Id` + `extensions.origin` + payload `origin` on `noko` servers (and co-select read-only peer origin alias against legacy `riela` queries), requiring >=1 positive received identity signal with all signals matching `record.server_id` (failing closed with `remote_identity_unverifiable` / `remote_server_mismatch`, zero data, and zero metadata mutation otherwise); return structured per-remote status on owner `--all-remotes` fanout. | `p7-bots-pairing.md` / `BotPairingAuth.lean` |
| `U-P7-13` | `riela/Sources/RielaCLI/Ask/{Engine/AskToolServerHandoff.swift:56-83,Tools/AskRetainKey.swift:18-33}` | MCP handoff writes plaintext secret values to disk (orphaned on `SIGKILL`) and uses substring env filtering; `ask-retain-key` omits `0700` dir, `O_NOFOLLOW`, and `fsync` before `link`. | Deliver redaction values via inherited pipe fd (or `noko-fsafe` `0600` file scrubbed on startup) with strict env allowlist, and harden `ask-retain-key` via `noko-fsafe` (`0700`, `O_NOFOLLOW`, `fsync`). | `p7-ask-routing.md` / `AskRouterPolicy.lean` |

---

## 12. Inline Design Clarifications and Resolved Questions

Per wave constraints (no external `design-docs/qa/*` files required), all clarifications resolved during Wave 7 design authoring are recorded inline here:

- **C1 (RFC 6890 `192.0.0.9` / `192.0.0.10` in `noko-publicweb`)**: Upstream `CRielaPublicWeb.c:35` and `PublicWebBrowser.py:24` allow the two IANA RFC 6890 globally-reachable anycast addresses (`192.0.0.9` PCP Anycast, `192.0.0.10` Traversal Using Relays around NAT Anycast) inside `192.0.0.0/24`. Binding decision: `noko-publicweb` (both HTTP mode and Browser mode) and `PublicWebPolicy.lean` block all of `192.0.0.0/24` **except** `192.0.0.9` and `192.0.0.10`, while blocking every other address in all 15 non-public IPv4 CIDRs and every non-global-unicast/reserved IPv6 range, matching upstream `testdata/publicweb/ip-classification.json`.
- **C2 (Chat Platform Scope — LINE vs. Upstream Sources)**: Confirmed by exhaustive inspection of `/Users/taco/gits/tacogips/riela/Sources/RielaEvents/EventContracts.swift` and `/Users/taco/gits/tacogips/vemna/impl-plans/active/p7-cli1-events-sources.md` that live polling chat sources are strictly **Telegram, Discord, Slack, and Matrix** (plus **Webhooky**), and `chat-sdk` contract providers are `slack`, `teams`, `gchat`, `discord`, `telegram`, `github`, `linear`, `whatsapp`, `messenger`, `web`, and `custom`. LINE is absent upstream and therefore supported via `custom` / `webhook` / `webhooky` / `noko-plugin.toml` without adding unrequested vendor SDK bloat.
- **C3 (Wire Compatibility vs. `noko` Naming)**: Following [architecture.md](architecture.md) §5.1 and `D12`/`D14`/`D15`/`D20`, user-facing CLI names, help text, error prose, SDL comments, plugin manifests, and new tokens/headers use `noko` (`noko`, `noko-*`, `noko/<name>`, `NOKO_*`, `X-Noko-CSRF`, `noko_<secret>`), while wire/persisted interoperability contracts preserve required aliases (`rp1.*` pairing envelopes, `riela-ask` MCP server name for vendor allow-lists `mcp__riela-ask__<tool>`, `$rielaRetain` draft retain key, `_rielaInput` workflow input key, legacy `riela/<name>` workflow IDs, legacy `riela_<secret>` tokens, legacy `X-Riela-CSRF` / `X-Riela-Manager-Session-Id` headers, and `RIELA_*` env fallbacks at composition roots).
- **C4 (Existing `formal/NokoSpec/` Interaction Boundaries)**: The 5 new `formal/NokoSpec/Services/*` modules depend only on Lean core/`Std` and reusable `NokoSpec.Common.*` primitives (`AssocMap`, `ListLemmas`, `Rel`) and do **not** modify any existing `Foundation`, `Protocol`, `Agents`, `Plugins`, or `Core` modules. Only `formal/NokoSpec/Services.lean` (new hub) and `formal/NokoSpec.lean` (single added `import NokoSpec.Services` line) are wired at the root.

---

## 13. References

- [decisions.md](decisions.md) — Binding owner decisions `D1`-`D21`
- [architecture.md](architecture.md) — Workspace crate graph, security invariants, and phased plan
- [command.md](command.md) — 32 retained `noko` CLI subcommands, `noko plugin` surface, exit codes, and environment variables
- [dependencies.md](dependencies.md) — Rust crate selections (`axum`, `async-graphql`, `webauthn-rs`, `quick-xml`, `feed-rs`, `scraper`, `zeroize`, `noko_cliargs::Scanner`)
- [design-lean-verification.md](design-lean-verification.md) — Lean 4.36.0 verification rules and zero-`sorry` gate
- [design-workflow-runner.md](design-workflow-runner.md) — Phase 4 runner, session store, distributed controller, and surface catalog contracts
- [design-plugins-google-productivity.md](design-plugins-google-productivity.md) — Layer 3 official plugin dual-execution and tier-isolation contracts

## Phase 7 serving and admission closeout

The local CLI and serve share the production execution factory. Instance execution assemblies are built per launch; native node keys are workflow-qualified. Apple Container admission and D24 workspace shadowing follow D31. Instance/environment commands support remote server selection, and GraphQL exposes manager controls. External fanout and inbound persona routing require trusted resolver and grant authority and fail closed when unavailable.
