# Phase 6 Plugin Host and Catalog Implementation Plan

**Status**: In Progress
**Design Reference**: `design-docs/specs/design-server-cli-bots-ask.md` §4, §9, §11; `decisions.md` D12, D16, D19–D21
**Created / Last Updated**: 2026-11-28 / 2026-11-30

## Scope and dependencies

Implement `noko-plugin` and `noko-adapter` after the foundation, session/runner, sandbox, and app-core HostPaths interfaces exist. This plan defines implementation work; it does not claim Rust implementation or Lean proof completion. The binary composition root supplies dependencies and environment; service crates do not depend on official plugin crates. No Apple or kaiba workflow plugins; no dynamic loading or custom addon RPC. Compatibility identifiers below are internal input aliases, never user-facing help or errors (D12).

## Tasks and modules

| Task | Deliverables | Dependency | Completion |
|---|---|---|---|
| P6-1 | manifest, storage, lifecycle | fsafe, flock, sandbox | validation and lifecycle matrix passes |
| P6-2 | resolution, catalog | P6-1 | 66 built-ins and 29 descriptor mappings verified |
| P6-3 | invocation, authorization | P6-1, HostPaths, server auth | both transports and sandbox tests pass |
| P6-4 | adapter and ACP | P6-2, P6-3, session and agents | dispatch, cancellation and follow-up tests pass |

```text
crates/services/noko-plugin/src/{lib,manifest,registry,lifecycle,resolution,catalog,invocation,auth}.rs
crates/services/noko-adapter/src/{lib,dispatch,agent,process,follow_up}.rs
```

Representative public contracts; implementation types use project error and context types:
```rust
pub struct PluginManifest { pub id: String, pub name: String, pub version: Version, pub min_noko_version: Option<Version>, pub description: String, pub platforms: Vec<Platform>, pub build: Vec<BuildHook>, pub actions: Vec<Action>, pub events: Vec<EventHook>, pub startup: Vec<StartupHook> }
pub enum SandboxMode { Auto, Seatbelt, Bubblewrap, Container }
pub enum PluginSource { Installed, Linked }
pub struct ResolvedAction { pub plugin_id: PluginId, pub action_name: String, pub pinned_executable: PathBuf, pub declared_host_scopes: ScopeSet }
pub enum PluginResolutionError { ExcludedIdentifier, NotFound, Disabled, AmbiguousBinding }
pub enum PluginExecutionError { SandboxUnavailable, PolicyBlocked, InvalidManifest, ProcessFailed }
pub struct PluginInvocationContext { pub invocation_id: InvocationId, pub plugin_id: PluginId, pub entry_kind: EntryKind, pub entry_name: String, pub workflow_session_id: Option<SessionId>, pub effective_scopes: ScopeSet, pub confinement_established: bool }
pub trait PluginRegistry { fn resolve(&self, id: &str) -> Result<ResolvedAction, PluginResolutionError>; }
pub trait PluginLauncher { async fn launch(&self, action: ResolvedAction, caller: CallerPolicy) -> Result<InvocationResult, PluginExecutionError>; }
pub struct DispatchingNodeAdapter { pub dependencies: AdapterDependencies }
pub struct BoundFollowUpSender { pub backend_session_id: NonEmptyString, pub session: AcpSession }
```

## Contracts and invariants

- Strict TOML/serde `noko-plugin.toml` top-level metadata (`id`, `name`, `version`, `min_noko_version`, `description`, `platforms`) and `[[build]]`, `[[actions]]`, `[[events]]`, `[[startup]]`. Reject unknown fields, invalid IDs, semver, platforms, traversal/control characters or paths outside plugin root/approved binary directory, duplicate section names and workflow IDs, excluded namespaces and `sandbox = "none"`. Check platform and minimum host version at activation.
- User `~/.noko/plugins/` and project `.noko/plugins/` roots use `noko-fsafe::Root` and `noko-flock`; directories 0700, metadata/logs 0600. Atomic `registry.json`; `installed/<id>/`, `config/<id>/`, `state/<id>/`, bounded `logs/<id>/plugin.jsonl`. Preserve config/state on update/uninstall except explicit purge.
- Owner lifecycle: install, uninstall, update, link, unlink, enable, disable, list, config-dir, action, log. Unlink removes registry entry only, never linked source; update rejects Linked; disable stops startup and excludes resolution. Install/update stage, validate, optionally execute build hooks (`--no-build` skips), then atomically publish; failure preserves prior state.
- Normalize legacy `riela/` and `vemna/` aliases silently, including `mail-gateway[-read]` to `gmail-read`; excluded IDs fail first. Built-ins win, then enabled external declarations: zero -> NotFound or Disabled, one -> binding, multiple -> AmbiguousBinding. Alias rows mapping to one canonical action do not create multiple bindings. Pin executable and scopes from manifest before variables, config, env or trailing arguments; none may change tier/executable or reserved `NOKO_*` values.
- Every action, event, startup and untrusted build hook uses `noko-sandbox` Plugin IPC Profile, including read-only plugin root for runtime hooks. `PluginExecutionError::SandboxUnavailable` maps to PolicyBlocked before spawn. Validate every allowed mount including ancestors against `<app_root>/control.sock`, `<app_root>/operator/`, `<app_root>/api-auth/`, and `~/.noko/web-auth/`; reject overlap. Only validated workflow roots, plugin config/state, root and dedicated plugin socket are mounted.
- Derive `NOKO_SOCKET_PATH` only from shared `HostPaths::plugin_socket_path()` (`<app_root>/plugin/plugin-api.sock`), never control.sock. Allowlist `NOKO_BIN_PATH`, `NOKO_API_URL`, `NOKO_PLUGIN_ID`, `NOKO_PLUGIN_ROOT`, `NOKO_PLUGIN_CONFIG_DIR`, `NOKO_PLUGIN_STATE_DIR`, `NOKO_PLUGIN_EVENT_JSON`, workflow roots and `NOKO_PLUGIN_AUTH_TOKEN`; inject only appropriate values. Resolve worker executable through override, named running binary, sibling, then PATH; do not trust test executable.
- Each invocation gets random 256-bit `noko_plg_<43-char-base64url>` token in `Zeroizing`; retain only SHA-256 digest and bound context in `PluginInvocationRegistry`, redact logs, revoke immediately on exit or timeout. Effective scopes are manifest entry scopes intersected with caller ceiling, default empty. Both socket and HTTP require active token, scope and same-plugin target. Stage 1 HTTP dispatch handles the prefix before API keys: unknown/revoked yields 401 without fallthrough; owner-control operations always yield 403 on both transports regardless of scopes. Never mount owner operations on plugin socket.
- Adapter dispatches Agent to in-process ACP for `codexAgent`, `claudeCodeAgent`, `cursorCliAgent`, `officialOpenAISDK`, `officialAnthropicSDK`, `officialGeminiSDK`, `officialCursorSDK`; Command/Stdio to procrun, sandbox and lock lease; Container to sandbox; Plugin (legacy wire alias `addon`) to resolver; Scenario to deterministic replay. Validate MCP servers. ACP `PermissionLifetime` cleanup is `lt.cancel()` then `lt.wait_for_replies(detached_cleanup_timeout)` then `host.close()` outside cancelled turn token. Bind `FollowUpSender` only to nonempty backend session ID; map ACP -32602 to non-retryable; redact errors and output. Preserve D18 watchdog overrides/events.

## Catalog and tier binding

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


U-P7-03: X digest must derive the account from configuration and never hardcode an account handle. Catalog aliases are compatibility data, not names for user-facing help.

## Test matrix and pitfalls

| Area | Required cases |
|---|---|
| Manifest | Unknown fields, duplicate names/IDs, invalid versions/platforms/path, excluded identifiers, `none`, invalid executable; valid sections round-trip |
| Lifecycle | Install/build failure atomicity; `--no-build`; linked update rejection; unlink preserves source; disable stops startup; config/state retention and purge; permissions and concurrent lock |
| Resolution | All 66 built-ins and 29 upstream rows, aliases, disabled, zero and duplicate enabled bindings, pinned reader/draft/sender despite hostile args/env |
| Isolation and authorization | Unsupported sandbox no spawn; ancestor mount rejection; all four entry kinds confined; secret/control socket inaccessible; scope intersection; token expiry/revocation, 401 with zero fallthrough, unconditional 403 owner operations on both transports |
| Adapter | Seven backends and all node kinds; nonempty follow-up, cancellation with pending permission reply before close, deadline and timeout, ACP -32602 no retry, redaction, watchdog |
| Architecture | No Layer 5 to Layer 3 compile dependency; environment injection at composition root; file size below 1000 lines |

Pitfalls: checking only leaf mounts permits an ancestor to expose secrets; authorization after fallback elevates a revoked bearer; using a cancelled token for ACP cleanup loses permission replies. Keep package tier pins immutable even when caller supplies arguments.

## Lean traceability and verification

`formal/NokoSpec/Services/PluginSystem.lean` models manifest validity, lifecycle, deterministic resolution, confinement and scoped authorization; `ServerAuthSandbox.lean` covers HTTP dispatch and sandbox boundaries. Map each applicable theorem to corresponding positive and negative Rust test when implemented; Lean proof does not replace runtime integration tests.

After implementation, run `CARGO_TERM_QUIET=true cargo test -p noko-plugin -p noko-adapter`, `CARGO_TERM_QUIET=true cargo clippy -p noko-plugin -p noko-adapter --all-targets -- -D warnings`, and the relevant standalone Lean modules with `cd formal && lake env lean -DwarningAsError=true NokoSpec/Services/PluginSystem.lean`. Use `NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1` if nextest is used.

## Completion criteria

- [ ] Implement P6-1 through P6-4 with contracts and catalog above.
- [ ] Execute matrix and verification; record results and Lean theorem mapping.
- [ ] Review integration and update progress before completion.

## Progress log

### 2026-11-28
Plan authored; Rust implementation and verification are future work.

### 2026-11-30

- Implemented strict typed manifest parsing and activation checks in `noko-plugin`. Locked offline Nextest passed all 7 contract tests, which include all 20 shipped manifests. Scoped formatting, compilation, and strict Clippy passed.
- Added private plugin registry storage with typed installed and linked records. Independent locked offline Nextest passed 14 tests, including eight-process updates without lost records and fault injection before and after publication. Scoped formatting and strict Clippy passed.
- Added linked-plugin admission with no-follow executable pinning, enable and disable registry updates, and unlink that preserves source and data. The independent package gate passed 20 tests, including six linked lifecycle cases. Installed publication and supervised startup teardown remain in progress. Catalog resolution, invocation, authorization, and the adapter remain pending.

- The independent installed lifecycle recheck passed all 30 tests after directory preparation moved under the publication lock. The pending-purge reinstall regression verifies that new private config and state directories exist and logs are retained.

- P6-4 continuation: created the scoped `noko-adapter` crate manifest and library facade. ACP agent and follow-up implementation and offline verification remain pending: the explicitly enumerated root workspace does not include the new crate, and this item cannot modify the root manifest or lockfile. Resume after the workspace owner registers the crate; verify permission replies are written before host closure.

- P6-4 continuation: workspace registration is now present. The agent adapter has partial backend selection and ACP host integration; same-session follow-up, redacted activity delivery, permission-reply quiescence, and their offline behavioral tests remain incomplete. Deterministic host tests require a direct `noko-clock` dev-dependency and corresponding root `Cargo.lock` update by the lockfile owner before this item can complete. No completion criteria are checked.

- P6-4 agent verification: introduced typed `AgentHostConfig` and exported it. Activity redaction, production-host fixtures, scoped formatting, and offline package verification remain incomplete. Fixtures require a direct `noko-clock` dev-dependency and a corresponding root `Cargo.lock` update outside this item’s authorized scope; resume when the lockfile owner supplies that update or scope is amended. No completion criteria are checked.

- P6-4 ACP runtime continuation: the workspace owner supplied the clock dependency and lockfile update. Added activity redaction and production in-process fixtures covering same-vendor follow-up identity, deadline, ACP -32602, redacted output and activity, and cancellation with a pending permission reply written before host close. Scoped format check and offline adapter all-targets strict Clippy passed; offline adapter all-targets tests passed 5/5. Other node kinds remain separately assigned; cross-plan completion and formal review remain pending.

- P6-4 ACP review fixes blocked: the foundation redactor exposes whole-value replacement but no streaming prefix or secret-length metadata; safe bounded causal stream redaction with ordinary activity requires a streaming-safe API or an explicit adapter secret-metadata contract. This foundation path is outside the assigned write scope. ACP-01 through ACP-05 corrections and their regressions remain pending. The ACP session exposes vendor identity to the adapter only after prompt completion; Cursor SDK discards resume identity, and Anthropic and Gemini lack prior-conversation delivery. Live D18 follow-up requires upstream integration. Resume after the streaming redaction dependency and ownership are resolved; run the assigned frozen-source offline gates.

- P6-4 native execution blocked before source edits: process and OCI cleanup can fail without confirmed shutdown, while dropping AdmissionLease releases cross-process capacity and monitored runner teardown accepts a joined adapter error. Resume after the owning upstream components provide shutdown proof and lease retention on unconfirmed cleanup, and runner replacement remains blocked without proof; then implement and run the assigned offline gates.

- P6-4 ACP streaming review continuation: added bounded streaming redaction with fail-closed overlap and cancellation behavior, and regressions for split activity, identity rejection, permission cancellation, and invalid parameters. Live D18 follow-up is not complete: ACP exposes vendor identity only after prompt completion; Cursor SDK discards resume identity, while Anthropic and Gemini do not deliver prior conversation. The adapter rejects follow-ups before remote work until a live, exact-session upstream path is available. Final source-matched verification and independent review remain pending.
- P6-4 ACP verification: locked offline Nextest passed 20 tests; locked offline strict Clippy and package formatting passed with matching pre/post source hashes. The split-delta regression reproduced the leak before its envelope-path correction. Pre-correction negative controls for the other findings and supported live same-session continuation remain unverified; the latter requires the upstream live-identity and driver capabilities described above. Formal review remains pending.

- P6-4 native teardown continuation: added deterministic scenario selection and usage forwarding, an additive process shutdown-proof report, and an opt-in runner proof fence. These are partial: retaining ownership and admission on unverified shutdown, OCI cleanup, native command/stdio/container adapters, and final required verification remain pending. Existing completion criteria remain unchecked.

- P6-4 ACP live follow-up continuation: added a typed thread/turn identity and default-unsupported concurrent session capability in `noko-ai-agents`. Codex `turn/steer`, live host/adapter observation, cancellation and dispatch fencing, subprocess fixtures, and final behavioral verification remain incomplete. Evidence: `target/IMPL-06/adapter-acp-live-followup/evidence/P6-P6-4-ACP-LIVE-FOLLOWUP/`. Existing completion criteria remain unchecked.

- P6-4 ACP live follow-up continuation 1: added a preliminary Codex `turn/steer` capability, in-process host lookup, monitored identity publication, and a redacted activity observer. These changes require race review and subprocess and adapter regression fixtures before completion. The locked offline adapter check stopped before compilation because the shared workspace lockfile requires an update; the manifest/lockfile owner must reconcile it before the required checks can run. Evidence is under `target/IMPL-06/adapter-acp-live-followup/evidence/P6-P6-4-ACP-LIVE-FOLLOWUP/`; completion criteria remain unchecked.

- P6-4 native teardown continuation: added admission fail-stop markers, OCI cleanup ownership, and process ownership seams. Native adapter integration and lifecycle retention remain incomplete. Locked offline Nextest is blocked at Cargo metadata because the shared root Cargo.lock requires updating; final source-matched checks remain pending. Existing completion criteria remain unchecked.

- P6-4 ACP live follow-up continuation 1 update: the shared lockfile mismatch cleared on retry. A local Codex subprocess fixture exercised delivery to two turn identities and stale denial; the adapter package passed 10 tests. Required cancellation-race and monitored redaction regressions remain pending. Strict scoped Clippy stopped on the sibling-owned `crates/services/noko-adapter/src/native.rs:322` collapsible-if diagnostic; resume after its owner fixes that file, then rerun final-source tests and Clippy. Existing completion criteria remain unchecked.

- P6-4 workflow plugin continuation: added a registry-backed adapter and exact authorized launcher binding, retaining manifest commitment and executable identity through preparation. Focused macOS sandbox tests passed 6/6 including in-flight cancellation; a deterministic post-preparation manifest mutation test passed 1/1. Final source-matched locked offline Nextest passed 77 tests, including the focused 6 adapter and 1 preparation-race tests; scoped formatting passed. Strict adapter Clippy encountered sibling-owned `crates/services/noko-adapter/src/native.rs` collapsible-if diagnostics; its owner must repair it before the gate can pass. Evidence: `target/IMPL-06/adapter-workflow-plugin/evidence/P6-P6-4-WORKFLOW-PLUGIN/`. Existing overall completion criteria remain unchecked.

- P6-4 ACP live review: added local Codex app-server regressions for mismatched identities and monitored redacted ordinary activity. A queued steer cancellation regression reproduced delivery after cancellation: `noko-acp` queues requests independently of its writer, outside this item's authorized paths. Resume after the SDK owner provides cancellation-safe queued dispatch or scope is amended, then rerun the regression, scoped format and locked offline strict Clippy. Lifecycle-only providers without a live channel cannot establish D18 follow-up. Evidence: `target/IMPL-06/adapter-ACP-live-review/evidence/P6-P6-4-ACP-LIVE-REVIEW/`. Overall P6-4 completion remains unchecked.

- P6-4 queued ACP cancellation: request admission now skips cancelled or dropped queued calls and removes their pending entries; started frames retain peer cancellation and framing. Generic bounded-pipe and response-order regressions were added. Locked offline Nextest passed 283 tests across ACP, agents and adapter; strict Clippy and ACP-scoped formatting passed. The existing Codex queued-steer and monitored redaction regressions each passed on the final source. Workspace-wide formatting identified unrelated shared files; overall P6-4 criteria and independent review remain pending. Evidence: `target/IMPL-06/adapter-acp-queued-cancel/evidence/P6-P6-4-ACP-QUEUED-CANCEL/`.

### 2026-12-01 — P6-4 ACP writer admission

- Reproduced a canceled queued Codex steer reaching the wire when the caller future stayed unpolled. Writer admission now observes caller and turn cancellation directly. The fake app-server regression holds the canceled request until its barrier is delivered, checks absence on the wire, and checks the caller cancellation result.
- A bounded duplex stream fixture cancels after the peer observes a partial frame, then checks the complete frame payload, cancellation ID, response correlation, and subsequent traffic. Final scoped Nextest passed 284 tests without skips, and strict Clippy, formatting, and the source LOC checks passed. Independent recheck remains downstream. Evidence is in `target/IMPL-06/adapter-acp-admission-repair/evidence/P6-P6-4-ACP-ADMISSION-REPAIR/`.

### 2026-12-01 — P6-4 turn retirement and built-in execution

- Authoritative turn retirement now cancels the exact activation's writer-admission token. The fake app-server regression reproduces stale delivery before the fix and verifies no delivery after natural completion with the outer token still active. The final 285-test locked offline Nextest run, strict Clippy and formatting passed. Astra's test-integrity gate accepted the source and logs. Evidence: `target/IMPL-06/adapter-acp-turn-expiry/`.
- The fresh catalog fixture passed all seven tests, including the 66 built-in IDs and 29 retained external descriptor mappings. Its resolver tests establish the catalog, not workflow execution. The only `BuiltinWorkflow` implementation previously found was a test fixture, so production wiring for the deterministic data family is now assigned in Riela. That work remains open along with the other built-in families and external command translation.

### 2026-12-01 - P6-4 built-in data runtime
- Added composable host-configured json-route, json-compose, and unbound array-batch execution with bounded validation and authorized adapter reach-through. Bound receipts fail closed; json-transform, array-gather, and array-select remain incomplete. Runner delivery of validated config/version/template context, authenticated fanout provenance, and Swift-compatible canonical receipt encoding remain required.
- Locked offline adapter Nextest passed 32 tests; strict adapter Clippy and selected-file formatting passed. Independent review and overall P6-4 completion remain pending. Evidence: `target/IMPL-06/builtin-data-runtime/evidence/P6-P6-4-BUILTIN-DATA-RUNTIME/`.

### 2026-12-01 — P6-4 configured built-in data runtime
- [x] Connected validated authored configuration through the authorized workflow plugin adapter to data built-ins, with typed one-pass input rendering, literal schemas, whole-input compose filtering, and legacy executor compatibility. Caller input remains independent of configuration.
- [x] Authorized adapter regressions cover rendered route, compose and batch, hostile input config, single-pass values, projections, unsupported expressions and provider fallback. Locked offline adapter Nextest passed 33 tests; strict Clippy and selected-file formatting passed.
- [ ] Independent integrity, adversarial and integration review remain downstream. Optional json-transform and array-select and authenticated gather provenance remain separate work. Evidence: `target/IMPL-06/builtin-configured-runtime/evidence/P6-P6-4-BUILTIN-CONFIGURED-RUNTIME/`. Overall P6-4 criteria remain unchecked.

### 2026-12-01 — P6-3 confined action stdin

- [x] Added source-compatible action stdin methods with a 1 MiB pre-resolution limit and unchanged default EOF; approved bytes pass through the existing confined process path.
- [x] The local Seatbelt fixture verifies exact binary bytes and EOF, default EOF, fixed action arguments, and oversized rejection without child spawn. Scoped pinned tests and checks are recorded under `target/IMPL-06/plugin-workflow-stdin/evidence/P6-P6-3-PLUGIN-STDIN/`.
- [ ] Independent integrity, adversarial, and integration review remain downstream; overall P6 completion criteria remain unchanged.

### 2026-12-01 — P6-4 built-in version and bounds repair

- [x] Propagated borrowed authored version and configuration through runner and adapter without changing manifest commitments or legacy executor defaults. Unsupported data versions fail before rendering or provider fallback.
- [x] Charged a shared bounded rendering budget before cloning, filtered whole-input reserved fields before cloning, and bounded batch output construction. Regressions cover version with and without configuration, repeated substitutions, reserved fields, and aggregate output.
- [x] Pinned locked offline package tests passed 142 tests; strict Clippy, selected-file formatting, and PluginSystem Lean passed. Formal integrity, adversarial, and integration reviews remain downstream. Evidence: `target/IMPL-06/builtin-version-bounds/evidence/P6-P6-4-BUILTIN-VERSION-BOUNDS/`. Overall P6-4 completion remains unchecked.

### 2026-12-01 — P6-4 external workflow stdin dispatch

- [x] Added an additive trusted workflow command projection carrying authored context, arguments and optional bounded stdin through the pinned authorized confined action; legacy no-input and built-in paths remain intact.
- [x] The local manifest fixture covers exact bytes and EOF, fixed control arguments, authored context, digest mismatch, oversized input and cancellation without network access. Pinned locked offline package tests passed 87 tests; strict Clippy, selected-file formatting and PluginSystem Lean passed. Evidence: `target/IMPL-06/plugin-workflow-stdin-dispatch/evidence/P6-P6-4-EXTERNAL-STDIN-DISPATCH/`. Formal review and overall P6-4 completion remain downstream.

### 2026-12-01 — P6-3 confined stdin compatibility

- The confined action launcher now transports bounded stdin separately from argv and environment. Legacy calls still send no input. Its cap is 8 MiB, matching the X SDK reader transport, while individual commands retain their limits. A real Seatbelt fixture counted the exact cap, checked EOF, and rejected the next byte before the child ran. All seven launcher tests, exact formatting and scoped strict Clippy passed. Evidence: `target/IMPL-06/plugin-stdin-8mib/`.
- The built X reader accepted a synthetic `no-digest-output` request via its real stdin contract with networking denied. Its command projection and the workflow adapter's confined path are being completed. Evidence: `target/IMPL-06/phase6-regression-audit/official-x-command/`.

### 2026-12-01 — P6-4 X workflow command projection

- [x] Added the X read, collect and digest command projection with fixed reader arguments, bounded JSON input and strict opaque envelope handling. Synthetic tests cover tier boundaries and malformed output.
- [x] Locked offline focused tests passed 5 tests and package tests passed 92; scoped formatting, strict Clippy and PluginSystem Lean passed. Evidence: `target/IMPL-06/plugin-x-workflow-commands/evidence/P6-P6-4-X-WORKFLOW-COMMANDS/`.
- [ ] Independent integrity, adversarial and integration review remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 data transform and selection

- [x] Added configured json-transform and array-select dispatch with bounded typed operations, strict pointers, cancellation, and schema validation. Synthetic adapter tests cover chains, selection, invalid input, and amplification.
- [x] Locked offline plugin and adapter tests passed 102 tests; strict Clippy, selected-file formatting, and PluginSystem Lean passed. Evidence: `target/IMPL-06/builtin-data-transform-select/evidence/P6-P6-4-DATA-TRANSFORM-SELECT/`.
- [ ] Independent integrity, adversarial, and integration review remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 X reader launch smoke

- [x] Added an opt-in macOS arm64 smoke test linking the unmodified X manifest and real approved reader and writer pins, then dispatching synthetic no-digest-output through the confined workflow adapter. A mismatched digest is rejected before dispatch.
- [x] Locked offline opt-in smoke passed 1 test; default adapter package passed 50 tests; strict Clippy, selected-file formatting, and 134-line LOC check passed. Evidence: `target/IMPL-06/plugin-x-reader-launch-smoke/evidence/P6-P6-4-X-READER-LAUNCH-SMOKE/`.
- [ ] Independent integrity, adversarial, and integration review remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 Resend API test policy

- [x] Added authorized loopback CLI request and response coverage, exact opt-in gating tests, and a documented bounded read-only live smoke with a dedicated credential. The live request was not run.
- [x] Locked offline Resend Nextest passed 32 tests; scoped strict Clippy and formatting passed. Evidence: `target/IMPL-06/resend-api-test-policy/evidence/P6-P6-4-RESEND-API-TEST-POLICY/`.
- [ ] Independent integrity, adversarial and integration review remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 X writer runtime entry point

- [ ] Added writer-specific CLI dispatch, four post mutation decoders, bounded authenticated single-attempt transport, response projection and synthetic loopback CLI regressions. Full GraphQL grammar, social identity resolution, remaining mutation catalog, provider error mapping and broader compatibility remain incomplete; no live writes were performed.
- [ ] Final scoped locked offline verification and independent review remain pending. Evidence: `target/IMPL-06/plugin-x-writer-runtime-entrypoint/evidence/P6-P6-4-X-WRITER-RUNTIME/`. Overall P6-4 criteria remain unchecked.

### 2026-12-01 — P6-4 X workflow review repairs

- [x] Addressed X-AR-01 and X-AR-02: preserve the read gateway payload and reject effective runtime redirection of authored state files. Offline focused and real-reader tests passed 11 each; package tests passed 117; strict Clippy, selected formatting and PluginSystem Lean passed. Evidence: `target/IMPL-06/plugin-x-workflow-commands/evidence/P6-P6-4-X-WORKFLOW-COMMANDS/ar-final-check-*`.
- [ ] Independent integrity, adversarial and integration review remain downstream. Launcher capture-limit ownership remains with integration.

### 2026-12-01 — P6-4 Threads API test policy

- [x] Exercised the real reader request and transport against loopback with a synthetic credential and exact request assertions; retained the canonical production authority and redirect policy. Added an exact opt-in read-only live smoke using a dedicated injected credential; no live request was run.
- [x] Locked offline reader/core Nextest passed 15 tests; scoped strict Clippy, selected-file formatting, and LOC checks passed. Evidence: `target/IMPL-06/thread-api-test-policy-injection/evidence/P6-P6-4-THREAD-API-TEST-POLICY/`.
- [ ] Independent integrity, adversarial, and integration reviews remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 Codex teardown investigation

- [ ] Historical `agent host close failed` remains unclassified: the recorded error omits the underlying close outcome. A controlled fake process held beyond the one-second shared cleanup budget reproduced a host close timeout, but does not establish the historical cause; 20 instrumented adapter aggregate runs passed. No production or fixture repair is claimed. Resume with a representative captured close outcome or a deterministic reproduction, then preserve strict teardown and rerun final gates. Evidence: `target/IMPL-06/adapter-codex-teardown-reliability/evidence/P6-P6-4-CODEX-TEARDOWN-RELIABILITY/`.

### 2026-12-01 — P6-4 X writer variables and parity

- [x] Added bounded positional JSON request envelopes, declared-variable validation and four direct-message operations with typed projections and synthetic loopback CLI coverage. The envelope is an extension: upstream provides no variables flag or envelope. Independent review found and rechecked a corrected nullable-variable compatibility issue.
- [x] Scoped locked offline Nextest passed 28 tests; strict Clippy, selected formatting and LOC checks passed. Evidence: `target/IMPL-06/plugin-x-writer-variables-and-parity/evidence/P6-P6-4-X-WRITER-RUNTIME/`.
- [ ] Full mutation parity remains incomplete: list follow/unfollow/pin/unpin, compatible OpenAPI mutations including hideReply and DM blocking, article/media operations, attachments, and broader GraphQL grammar remain. Attachment uploads require multiple provider requests and conflict with this pass's single-attempt constraint. Formal review and overall P6-4 completion remain downstream.

### 2026-12-01 — P6-4 transform/select Unicode repair
- Added integral JSON limit decoding and canonical Unicode transform comparisons, retaining authored output; local Swift reference confirms canonical pointer lookup and object-key equality.
- Locked offline plugin and adapter Nextest passed 111 tests; adapter strict Clippy, selected-file formatting and LOC checks passed. Evidence: `target/IMPL-06/builtin-data-transform-select-unicode/evidence/P6-P6-4-DATA-TRANSFORM-SELECT/`.
- [ ] Resolve object equality for duplicate canonically equivalent keys and bound its worst-case comparison work; add isolated regressions and rerun final-source gates. Independent review remains downstream. Overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 X writer parity continuation

- [x] Added list follow/unfollow/pin/unpin and ten compatible OpenAPI mutations, including hideReply and DM blocking, with synthetic CLI coverage; this supersedes those gaps in the preceding X writer entry. Empty successful responses normalize to an empty JSON object.
- [x] Locked offline scoped Nextest passed 34 tests; strict Clippy, selected formatting and LOC checks passed. Independent bounded review found no new material defect. Evidence: `target/IMPL-06/plugin-x-writer-variables-and-parity/evidence/P6-P6-4-X-WRITER-RUNTIME/continuation1-*`.
- [ ] Remaining gaps include other OpenAPI, article and media commands, attachments, broader GraphQL grammar, and upstream-compatible nonnumeric list IDs. Overall P6-4 completion remains unchecked.

### 2026-12-01 — P6-4 Threads environment isolation repair

- [x] Moved the opt-in live readiness smoke to the reader integration test, preserving the synthetic in-crate loopback test and production canonical HTTPS routing. No live request was made.
- [x] Locked offline architecture Nextest passed 28 tests; all six Threads packages passed 26 tests; scoped strict Clippy, selected-file formatting, and LOC checks passed. Evidence: `target/IMPL-06/thread-live-smoke-env-isolation/evidence/P6-P6-4-THREAD-API-ARCHITECTURE/`.
- [ ] Independent integrity, adversarial, and integration review remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 canonical object equality repair

- [x] Implemented bounded one-to-one canonical object-key comparison, recursive collision rejection, and controls for nested equality, mismatched values, duplicate-key reuse, and repeated comparisons. Existing value spelling is retained.
- [x] Locked offline shared Nextest passed 114 tests; selected formatting and LOC checks passed. Evidence: `target/IMPL-06/builtin-data-canonical-object-equality/evidence/P6-P6-4-DATA-TRANSFORM-SELECT/`.
- [ ] Strict adapter Clippy is blocked by concurrent shared module changes; rerun after the missing `workflow_plugin/kv` module and session trait integration settle. Exact Swift collision precedence still requires order-preserving upstream ingestion because `serde_json::Value` has already discarded authored order and exact duplicate keys. Independent reviews remain downstream.

### 2026-12-01 — P6-4 X writer second continuation

- [x] Added fourteen compatible single-request OpenAPI mutations, schema-aware variable typing and escaped nonnumeric list identifiers; synthetic CLI tests cover canonical requests, optional values and exactly-once dispatch.
- [x] Locked offline scoped Nextest passed 41 tests; selected formatting and LOC checks passed. Independent code review identified and rechecked the optional-string correction. Evidence: `target/IMPL-06/plugin-x-writer-variables-and-parity/evidence/P6-P6-4-X-WRITER-RUNTIME/continuation2-final-*`.
- [ ] Strict locked offline Clippy stopped before compilation because the shared Cargo.lock requires an update; resume after the workspace owner reconciles it and rerun the gate. Remaining contract gaps include updateStreamRules, article and media operations, attachments, dot-segment IDs and broader GraphQL grammar. Overall P6-4 criteria remain unchecked.

### 2026-12-01 — P6-4 trusted workflow KV binding

- [x] Added validated runner workflow forwarding, host-bound SQLite KV operations, bounded legacy-compatible storage, and real runner isolation tests. Locked offline Nextest passed 133 tests; strict scoped Clippy, selected formatting and LOC checks passed. Evidence: `target/IMPL-06/builtin-kv-trusted-workflow-binding/evidence/P6-P6-4-BUILTIN-KV/`.
- [ ] Production host composition still must construct a private owner/workflow KV binding and install the adapter in its dispatch factory; GraphQL launch and runner execution paths are outside this assignment. Template interpolation compatibility remains to be completed. Independent reviews and overall P6-4 completion remain downstream.

### 2026-12-01 — P6-4 X writer articles and media

- [x] Added article draft/publish and three host-admitted single-request media mutations, with synthetic Wiremock tests and no live writes. Locked offline scoped Nextest passed 49 tests; strict Clippy, selected-file formatting and LOC checks passed. Evidence: `target/IMPL-06/plugin-x-writer-articles-media/evidence/P6-P6-4-X-WRITER-RUNTIME/`.
- [ ] Chunked attachment orchestration, duplicate attachment preflight and partial-stage failures remain incomplete. Production host population of `NOKO_PLUGIN_ALLOWED_READ_ROOTS` is not found in the adapter/server and requires its owner; writer fails closed without admission. Other remaining gaps include updateStreamRules, broader GraphQL grammar and other unproven mutations. Overall P6-4 completion remains unchecked; independent reviews are downstream.

### 2026-12-01 — P6-4 durable routine adapter

- [x] Added host-bound routine built-ins through the authorized workflow adapter, SQLite-backed routine service, bounded record/origin reads, schedule effects and trusted optional workflow deactivation. Scoped locked offline tests passed 7; strict scoped Clippy, selected formatting and LOC checks passed. Evidence: `target/IMPL-06/builtin-routine-durable-runtime/evidence/P6-P6-4-BUILTIN-ROUTINES/`.
- [ ] Production host composition must construct the owner-private SQLite store and trusted event root, install `RoutineBuiltinWorkflow` in the workflow dispatch chain, and provide an activator when workflow deactivation is permitted. Exact template interpolation parity for floating-point values is unverified. Independent integrity, adversarial and integration reviews remain downstream; overall P6-4 completion remains unchecked.

### 2026-12-01 — P6-4 X writer stream rules

- [x] Implemented updateStreamRules validation, app-preferred credentials, single provider submission, flags and nested projection in the real writer; synthetic loopback tests cover dispatch and pre-network failures. No live request was sent.
- [x] Locked offline focused package tests passed 54 tests and strict scoped Clippy passed. Evidence: `target/IMPL-06/plugin-x-writer-stream-rules-runtime/evidence/P6-P6-4-X-WRITER-STREAM-RULES/`.
- [ ] Independent integrity, adversarial and integration reviews remain downstream; overall P6-4 criteria remain unchecked.

### 2026-12-01 — Independent X Reader and Writer integration

- [x] Integrated the X Reader, SDK, and provider bug fixes from `5d2290e` into the Phase 6 worktree alongside the new X Writer commands. Linked real Reader and Writer executables in the loopback-only API suite. All 231 tests passed and four live tests were skipped.
- [x] Reconciled the X package lockfile offline, removed the unused Writer binary dependency, and verified the feature-unification manifest requires no dependency updates.
- [ ] X writer integrity review and the remaining attachments and GraphQL contract coverage are still open.

### P6-P6-4-BUILTIN-CACHE-STORE progress (2026-12-01)

- [x] Drafted owner-rooted SQLite cache operations and synthetic tests in `crates/core/noko-memory`.
- [ ] Complete Swift-compatible revision encoding and Unicode key behavior, secure maintenance file lifecycle, legacy permissions, and comprehensive verification before acceptance.
- [ ] Connect the eight built-ins through the adapter using trusted owner context; adapter ownership is separate.
- Formal review and finalization remain downstream.

### 2026-12-01 — Independent X and cache follow-up verification

- [x] The revised X suite passed 233 tests under loopback-only isolation, with four live tests skipped. Verified the narrower X core dependency set using locked offline Clippy with zero warnings. Hakari reported no dependency edits.
- [x] The memory package passed all 23 locked offline tests, including SQLite cache transaction, reopen, scope and owner cases. Clippy exited successfully with Cargo unused-dependency warnings.
- [ ] Cache revision and maintenance parity and workflow adapter wiring remain open. Logs are in `target/IMPL-06/phase6-regression-audit/`.

### 2026-12-01 — P6-4 built-in cache workflow runtime

- [x] Added owner-bound cache workflow dispatch, bounded templates, scope checks and validated SQLite integration coverage. Locked offline adapter Nextest passed 65 tests; strict Clippy and selected-file formatting passed. Evidence: `target/IMPL-06/builtin-cache-workflow-runtime/evidence/P6-P6-4-BUILTIN-CACHE-RUNTIME/`.
- [ ] Runtime maintenance of reserved `x-gateway-` cache IDs remains blocked: `noko-memory::cache::CacheStore` rejects these IDs for all operations, including maintenance; a separately authorized core API is required. Overall P6-4 completion and independent reviews remain pending.

### P6-P6-4-BUILTIN-CACHE-PARITY progress (2026-12-01)

- [x] Added NFC matching for reopened cache keys, Foundation-compatible JSON revision encoding, whitespace validation and synthetic Unicode, golden revision and atomic conflict regressions.
- [x] Locked offline noko-memory tests passed 26; strict package Clippy and scoped formatting passed. Evidence: `target/IMPL-06/builtin-cache-store-parity/evidence/P6-P6-4-BUILTIN-CACHE-PARITY/`.
- [ ] Secure maintenance remains blocked: SQLite reopens the pathname independently of the checked descriptor, leaving a replacement race. Provide an approved inode-pinned SQLite opening mechanism or amend the safety design and scope, then complete and verify the lifecycle fix. Exact serialization parity remains subject to broader reference-vector verification. Adapter wiring and formal reviews are downstream.

### P6-P6-4-BUILTIN-CACHE-ADMITTED-MAINTENANCE progress (2026-12-01)

- [x] Denied the reserved `x-plugin-` namespace in core cache operations and workflow cache IDs/scopes; retained legacy denial. Focused locked offline memory and adapter tests passed 15 and 1 tests; scoped Clippy and formatting passed.
- [ ] Implement the approved IMPL-04A-DR-07 cache admission sequence, deterministic replacement and drift regressions, and maintenance-only reserved cache access with actual-adapter coverage. The earlier claim that a bespoke inode-bound VFS is required is superseded by the approved design.
- [ ] Repeat final-source verification after completing this work. Independent review and finalization remain downstream. Evidence: `target/IMPL-06/builtin-cache-admitted-maintenance/evidence/P6-P6-4-BUILTIN-CACHE-ADMITTED-MAINTENANCE/`.

### 2026-12-01 — P6-4 trusted workflow launch options

- [x] Added an opt-in host policy keyed by validated workflow identity and pinned action, forwarding trusted roots, session and network to the confined launcher without changing caller scope ceiling or timeout. Legacy callers remain isolated.
- [x] Native launcher focused tests passed 10/10; strict locked offline Clippy, selected formatting and LOC checks passed. Synthetic tests exercise loopback, filesystem admission, workflow isolation, attribution and cancellation.
- [ ] Aggregate locked offline Nextest ran 122 tests with two failures in sibling-owned builtin cache tests; their owner must resolve or classify them before the required aggregate gate can pass. Independent reviews and overall P6-4 completion remain downstream. Evidence: `target/IMPL-06/plugin-trusted-workflow-launch-options/evidence/P6-P6-4-TRUSTED-WORKFLOW-LAUNCH-OPTIONS/`.

### P6-P6-4-BUILTIN-MEMORY-RUNTIME progress (2026-12-01)

- [ ] Partial additive workflow record API drafted in `crates/core/noko-memory/src/store.rs` and `store/records.rs`; it remains unverified and requires bounded reads, legacy compatibility and exact search behavior.
- [ ] Swift v1 search requires regular expressions; neither package declares a regex engine and their manifests are outside this item's authorized paths. Resume after the central owner supplies an approved compatible direct dependency; then implement the adapter, synthetic reopened SQLite and actual adapter tests, and required verification.
- [ ] Independent review and finalization remain downstream. Evidence: `target/IMPL-06/builtin-memory-workflow-runtime/evidence/P6-P6-4-BUILTIN-MEMORY-RUNTIME/`.

### 2026-12-01 — Independent macOS cache and adapter verification

- [x] The Darwin handoff retains the owner coordination lock and pinned descriptors while using default SQLite locking. All 19 scoped cache tests and both workflow-cache integration tests passed. The tests cover contention and maintenance of the reserved runtime cache without exposing rows.
- [x] The locked offline adapter suite passed all 69 tests, including both previously failing cache tests and native launch policy regressions. Strict adapter and memory Clippy passed, with the existing memory unused-dependency warning. Evidence is under `target/IMPL-06/phase6-regression-audit/`.
- [ ] Independent review and final combined-tree verification remain open.

### P6-P6-4-CACHE-DARWIN-LOCK-HANDOFF progress (2026-12-01)

- [x] Retained the private root, coordination lock and pinned descriptors across the Darwin leaf-flock handoff; revalidated target identity and contents under normal SQLite writer locking. Linux retains the leaf flock. Updated Rule 5 with the verified platform boundary.
- [x] Added contention and locked drift regressions; existing reopen, legacy, foreign and reserved-maintenance coverage remains. Locked offline Nextest passed 24 memory and 2 adapter tests; scoped strict Clippy, formatting and LOC checks passed. Evidence: `target/IMPL-06/builtin-cache-darwin-lock-handoff/evidence/P6-P6-4-CACHE-DARWIN-LOCK-HANDOFF/`.
- [ ] Independent integrity, adversarial and integration review and overall P6-4 completion remain downstream.

### P6-P6-4-X-WRITER-ATTACHMENT-PREFLIGHT progress (2026-12-01)

- [x] Added confined descriptor-pinned bounded attachment preflight, hard-link duplicate rejection, input validation, OAuth2 and OAuth1 upload orchestration, status and alt-text stages, and post/DM media references. Synthetic loopback regressions cover provider stages, failure boundaries, authentication and final writes; no live requests were made.
- [x] Locked offline scoped serial tests passed 118 tests; strict scoped Clippy, selected-file formatting and file-size checks passed. Evidence: `target/IMPL-06/plugin-x-writer-attachment-preflight/evidence/P6-P6-4-X-WRITER-ATTACHMENT-PREFLIGHT/`.
- [ ] Independent integrity, adversarial and integration review and overall P6-4 completion remain downstream.

### 2026-12-01 — Independent write-intent verification

- [x] Repaired the tests to let the store create a private child directory with its documented mode. Both core write-intent cases and the workflow adapter case passed under the default umask. The tests exercise reopen, slot alternation, owner isolation, release, tampering, and unchanged literal data.

### P6-P6-4-CACHE-CLEAN-WAL-REOPEN progress (2026-12-01)

- [ ] CACHE-TI-02 remains open: clean WAL reopen returns ForeignDatabase. A reserved WAL alone is unsafe because SQLite deletes by pathname on DELETE transition; a replacement can be removed. Establish an identity-safe transition and deterministic replacement coverage before enabling it.
- [ ] Added non-empty WAL and zero-byte journal controls. Full memory/adapter Nextest ran 112 tests: 110 passed, clean WAL and non-empty WAL failed. Memory Clippy, selected formatting and LOC passed; combined Clippy is blocked by a sibling-owned adapter diagnostic. Evidence: `target/IMPL-06/builtin-cache-clean-wal-reopen/evidence/P6-P6-4-CACHE-CLEAN-WAL-REOPEN/`.
- [ ] Independent reviews and finalization remain downstream.

### P6-P6-4-BUILTIN-MEMORY-BOUNDED-SEARCH progress (2026-12-01)

- [x] Added owner-bound memory save/load/search/update, bounded compiled regex queries, safe templates and file references, legacy preservation, and reopened SQLite and linked workflow tests. Focused locked offline tests passed 4. The shared engine rejects the ICU grapheme pattern `\X`.
- [ ] Strict final Clippy is blocked by a sibling-owned `crates/services/noko-adapter/src/write_intent.rs` diagnostic; rerun after its owner corrects it. Independent reviews and finalization remain downstream. Evidence: `target/IMPL-06/builtin-memory-bounded-search/evidence/P6-P6-4-BUILTIN-MEMORY-BOUNDED-SEARCH/`.

### P6-P6-4-BUILTIN-WRITE-INTENT progress (2026-12-01)

- [x] Added scoped two-slot write-intent store, host-bound workflow adapter, and synthetic contention, reopen, tampering, owner and release coverage. Focused locked offline tests passed 5.
- [ ] KV admission remains incomplete: existing per-operation path reopen and unbounded CAS read require an owner-scoped repair; strict combined Clippy is blocked by sibling runner diagnostics. Re-run final verification after repair.
- [ ] Independent reviews and finalization remain downstream. Evidence: `target/IMPL-06/builtin-write-intent-runtime/evidence/P6-P6-4-BUILTIN-WRITE-INTENT/`.

### P6-P6-4-MEMORY-BOUNDED-SEARCH-VERIFY progress (2026-12-01)

- [x] Focused locked offline memory-record and built-in adapter fixtures passed 1 and 3 tests; strict scoped Clippy passed.
- [ ] Search work remains unbounded inside SQLite before LIMIT: the plan scans entries and sorts before returning rows. Repair requires `crates/core/noko-memory/src/store/records.rs`, outside this assignment's write paths. Re-run focused verification after scope is amended.
- [ ] Trusted-root path binding requires review of symlink and replacement handling; fixture canonicalization does not establish that guarantee. Independent review and finalization remain downstream. Evidence: `target/IMPL-06/builtin-memory-bounded-search-verify/evidence/P6-P6-4-MEMORY-BOUNDED-SEARCH-VERIFY/`.

### P6-P6-4-CACHE-WAL-BOUND-TRANSITION progress (2026-12-01)

- [ ] CACHE-TI-02 remains blocked: current clean and committed WAL reopen tests both fail with ForeignDatabase. SQLite creates or changes sidecars before the current pinned fingerprint check, and the bundled SQLite 3.54.1 PersistWal probe shows a swapped WAL growing from 5 to 4152 bytes during DELETE. Relaxing the check would permit mutation of a replacement.
- [ ] A reviewed, authorized SQLite boundary that binds sidecar open/create/write/delete to verified directory entries is needed before implementing the transition; ordinary reopen must remain free of ExclusiveRootAuthority. Re-run the focused and required regression gates after that boundary is available. Evidence: `target/IMPL-06/builtin-cache-wal-bound-transition/evidence/P6-P6-4-CACHE-WAL-BOUND-TRANSITION/`.
- [ ] Independent integrity, adversarial and integration reviews and finalization remain downstream.

### P6-P6-4-WRITE-INTENT-VERIFY progress (2026-12-01)

- [x] Audited native no-expiry and selected-owner semantics, alternating slots, reopen, renderer and validated dispatch fixture. Focused locked offline memory and adapter tests each passed 2 tests; source hashes and logs are in `target/IMPL-06/builtin-write-intent-verify/evidence/P6-P6-4-WRITE-INTENT-VERIFY/`.
- [ ] KV admission remains blocked: write-intent uses unbounded reads and compare-exchange on a reopened pathname; bounded identity-safe KV operations require the owner of `crates/core/noko-memory/src/kvstore.rs`. Resume after that dependency is repaired or scope amended, then address renderer/context and fixture parity, cap regression, and rerun final-source gates. Independent reviews and finalization remain downstream.

### P6-P6-4-WRITE-INTENT-KV-ADMISSION progress (2026-12-01)

- [ ] Admission remains blocked on a reviewed SQLite boundary that binds sidecar open, creation, recovery and mutation to verified directory entries before SQLite can mutate. The existing cache transition investigation records this missing boundary; copying its post-open checks would not establish it. A durable host binding is also needed to retain root and leaf identity across dispatches.
- [ ] Bounded read and compare-exchange, renderer and real-dispatch parity regressions, and final locked verification remain incomplete. Resume once the boundary is available and rerun all required checks. Evidence: `target/IMPL-06/builtin-write-intent-kv-admission/evidence/P6-P6-4-WRITE-INTENT-KV-ADMISSION/`.

### P6-P6-4-MEMORY-INDEXED-QUERY progress (2026-12-01)

- [x] Added transactional one-time rich-record lookup backfill and ordered workflow and workflow/node index plans. Legacy entries remain intact; indexed SQL plans and pre-index reopening are covered by focused tests. Locked offline memory tests passed 11 and strict memory Clippy passed.
- [ ] Trusted-root binding is not established: adapter storage reopens a pathname rather than using the runner's pinned root; production composition and a descriptor-bound SQLite boundary require their owners. Independent review and finalization remain downstream. Evidence: `target/IMPL-06/builtin-memory-indexed-query/evidence/P6-P6-4-MEMORY-INDEXED-QUERY/`.

### Phase 6 independent integration verification (2026-12-01)

- [x] Removed unused direct dependencies from the X writer crate, binary, and memory crate. Locked offline metadata and both Hakari checks passed. X writer strict Clippy passed without warnings. All 71 X writer tests passed against local mocks.
- [x] The cache lock subprocess now receives the fixture through its working directory. The architecture suite and both targeted cache admission tests passed (30 tests total).
- [x] Verified the indexed workflow and workflow/node search plans and four memory/adapter reopen tests. Added an SQL-side byte gate to write-intent KV reads and compare-and-exchange. Six targeted KV/write-intent tests and strict memory Clippy passed.
- [ ] Cache WAL recovery and descriptor-bound memory/write-intent storage remain open. Evidence is in `target/IMPL-06/phase6-regression-audit/`.

### Bounded memory materialization and cache trace (2026-12-01)

- [x] Ordered workflow and workflow/node candidate queries now return only IDs and octet lengths with the caller's row limit. Record payloads are loaded in the same transaction only after the byte checks, and the stored workflow, node, and timestamp must agree with the lookup entry. Six targeted memory and adapter tests passed, including oversized rows and a mismatched lookup owner. Strict memory Clippy and formatting passed.
- [ ] The memory/adapter aggregate passed 117 of 119 tests. Both failures are cache WAL reopen cases. A bundled SQLite VFS trace with synthetic data located the additional WAL open inside the DELETE-mode transition. FileControl PersistWal alone does not bind that open to the admitted descriptor. Riela is checking feasible descriptor-bound I/O designs. Evidence: `target/IMPL-06/phase6-regression-audit/`.

### Memory search formal model and host verification (2026-12-01)

- [x] Added `NokoSpec.Core.MemorySearch` to model the indexed-scope gate, exact row and byte charging, and the equality check against the authoritative record. The local SQLite tests independently cover the execution path. Full `lake build` passed 158 jobs.
- [x] Rechecked the plugin host, sandbox, and PublicWeb packages, including D22 tests. 161 passed and one opt-in test was skipped. A leak notice in the initial run did not recur in five isolated reruns or the subsequent aggregate run.
- [ ] The bundled-SQLite rollback-journal probe also confirms that the default filesystem interface can act on a substituted journal during open or deletion. Descriptor-bound feasibility is under review. Evidence: `target/IMPL-06/phase6-regression-audit/` and `target/IMPL-06/sqlite-pinned-io-feasibility/evidence/`.

### P6-P6-4-SQLITE-DESCRIPTOR-VFS feasibility progress (2026-12-01)

- [x] Bundled SQLite synthetic control converted WAL to DELETE and reopened with the row and application ID intact. Injected WAL xOpen and journal xDelete replacement produced SQLite errors while leaving replacements intact. Evidence: `target/IMPL-06/sqlite-descriptor-vfs-feasibility/evidence/P6-P6-4-SQLITE-DESCRIPTOR-VFS/`.
- [ ] Descriptor-bound I/O is not demonstrated: the scratch VFS checks pinned identities but delegates pathname operations, leaving a check/use race. A narrow audited boundary, actual descriptor-backed I/O, race-safe sidecar lifecycle, native locking and WAL recovery require further investigation and verification; no production change was made. Independent review remains downstream.

### P6-P6-4-X-ATTACHMENT-FINAL-REVIEW progress (2026-12-01)

- [x] Bounded adversarial review found no material defect in attachment descriptor ownership, preflight request boundaries, bearer/OAuth1 multipart, or DM polling. No Rust source was changed.
- [x] Locked offline four-package all-targets tests passed 123 top-level tests with identical scoped source digests before and after. Evidence: `target/IMPL-06/x-attachment-final-review/evidence/P6-P6-4-X-ATTACHMENT-FINAL-REVIEW/`.
- [ ] Workflow-level independent review and overall P6-4 completion remain downstream.

### P6-P6-4-SQLITE-RETAINED-DESCRIPTOR-PROBE progress (2026-12-01)

- [x] Bundled SQLite 3.54.1 scratch VFS exercised retained-descriptor WAL reads, writes and sync, clean and abrupt-stop committed WAL recovery, row and application ID, and observed DELETE mode. A direct journal callback smoke exercised descriptor read/write/truncate/sync.
- [x] Replacement after a WAL descriptor read left opaque bytes stable; the later sidecar open returned SQLITE_CANTOPEN. Sidecar deletion was deliberately refused; SQLite can still report DELETE mode, so this does not prove a safe transition.
- [ ] Production adoption remains unproven: identity-safe creation/deletion, main and SHM binding, locking, concurrency, durability and crash semantics require a separately reviewed boundary. Independent reviews remain downstream. Evidence: `target/IMPL-06/sqlite-retained-descriptor-probe/evidence/P6-P6-4-SQLITE-RETAINED-DESCRIPTOR-PROBE/`.

### SQLite retained sidecar probe and CLI smoke gates (2026-12-01)

- [x] The bundled SQLite retained-sidecar probe closed and reopened a clean WAL database with initially absent WAL and SHM, and one with an uncheckpointed committed WAL. Both retained their rows and application ID, converted to DELETE, and persisted another write. A substituted WAL stayed byte-for-byte intact. Logical deletion used truncate and sync on the retained descriptor. The synthetic crash comparison reopened with the old row set before the logical delete and the committed row set after it.
- [ ] This probe uses native pathname operations for the main database and shared-memory callbacks. It does not establish production root, main-file, or shared-memory admission, or persistent handling across all supported platforms. Evidence: `target/IMPL-06/phase6-regression-audit/sqlite-retained-logical-delete-probe/`.
- [x] Marked Resend and Threads CLI smoke tests ignored by default and required exact provider opt-in for explicit selection. The loopback package tests passed eight and skipped both live checks. Explicit selection with cleared flags stopped both cases at their opt-in assertions. The full default loopback task passed 1,105 tests and skipped 34 live checks.

### Phase 6 SQLite lock interoperability and safe Rust registration (2026-12-01)

- [x] On macOS and Linux ARM64, the SQLite 3.54.1 descriptor-sidecar probe used exclusive locking, refused a competing process running the default VFS, converted the clean and abrupt WAL fixtures, and reopened both with committed rows. The clean case did not create SHM. Logs: `target/IMPL-06/phase6-regression-audit/sqlite-retained-logical-delete-probe/`.
- [x] A scratch crate with `unsafe_code = "forbid"` registered a VFS through the pinned `sqlite-plugin` 0.11.0 safe API and exercised it through bundled rusqlite 0.43.0. Building that dependency requires libclang. The scratch loader used Xcode's libclang and the product Rust dependency graph remains unchanged. Sources and logs: `target/IMPL-06/phase6-regression-audit/sqlite-safe-vfs-probe/`.
- [ ] The scratch Rust probe validates registration only. Verify full retained main/sidecar behavior, native byte-range lock compatibility, and failure cleanup before adopting a VFS. Riela's safe Rust interoperability run is in progress.
- [x] X attachment adversarial review reported no material findings for the current implementation. Independent locked offline strict Clippy passed for the writer crate and binary. Riela integration review remains in progress.

### P6-P6-4-SQLITE-SAFE-RUST-VFS progress (2026-12-01)

- [x] Built a scratch safe Rust SQLite VFS using retained descriptors, safe nix POSIX byte-range exclusion, logical sidecar deletion, zero device characteristics, exclusive SQLite mode and rejected SHM callbacks. Locked offline independent behavioral verification passed both clean and abruptly terminated committed-WAL cases, including native writer exclusion and durable post-close writes. Direct sidecar delete replacement checks preserved synthetic bytes. Evidence: `target/IMPL-06/sqlite-safe-rust-vfs/evidence/P6-P6-4-SQLITE-SAFE-RUST-VFS/`.
- [ ] Production integration requires audited descriptor-rooted admission and durable sidecar creation, single-process lock/descriptor lifecycle enforcement, SQLite callback and error-policy review, crash durability and supported-platform verification. Replacement was tested directly at the delete callback, not injected during a SQLite-driven transition; general SQLite lock transitions and shared concurrency are not established. Independent reviews remain downstream.

### Phase 6 scoped dependency cleanup and cache integration dispatch (2026-12-01)

- [x] Removed 33 unused direct dependency declarations across nine Instagram, Resend, Threads and Webhooky manifests. Locked offline metadata, Hakari generation and dependency checks, 95 loopback tests, strict scoped Clippy, and all 28 architecture tests passed. Five live tests were skipped. Other unused-dependency warnings remain. Evidence: `target/IMPL-06/phase6-regression-audit/api-tier-unused-deps-*.log`.
- [ ] Dispatched cache admission integration using the safe Rust retained-descriptor prototype. Production verification must establish the connection and registrar lifetimes, rooted admission, crash behavior, and platform lock interoperability. Evidence: `target/IMPL-06/cache-descriptor-vfs-integration/`.

### P6-P6-4-CACHE-DESCRIPTOR-VFS-INTEGRATION progress (2026-12-01)

- [ ] CACHE-TI-02 remains open. The current clean WAL regression fails with `ForeignDatabase`; no production VFS was integrated.
- [ ] `sqlite-plugin` 0.11.0 retains each registered VFS for process lifetime and exposes no unregister handle; per-open registration would leak. A single owned bridge and scoped leases remain to be implemented and verified, including SQLite-driven substitution, crash recovery, native contention, and post-close release. Evidence: `target/IMPL-06/cache-descriptor-vfs-integration/evidence/P6-P6-4-CACHE-DESCRIPTOR-VFS-INTEGRATION/`.

### Scoped SQLite registration verification (2026-12-01)

- [x] The safe Rust prototype now uses a single registration with an explicit descriptor lease. In one macOS process, eight alternating clean and abrupt WAL conversions reopened with the expected rows, and weak descriptor witnesses expired after every connection closed. Eight rejected opens also released the lease and writer lock. Native writers could run after each closure and could not enter during admission.
- [ ] Production cache wiring remains open. The prior attempt stopped on process-lifetime registration leakage. The follow-up uses the passing lease proof and must retain native locking, admission checks, crash behavior and cleanup. Evidence: `target/IMPL-06/phase6-regression-audit/sqlite-vfs-lease-proof/` and `target/IMPL-06/cache-bound-wal/`.
- [x] Cross-built and ran the same Rust lease suite on an ARM64 Linux guest. All eight successful and eight rejected opens released their leases. Evidence: `target/IMPL-06/phase6-regression-audit/sqlite-vfs-lease-proof/linux-lease.log`.

### P6-P6-4-CACHE-BOUND-WAL progress (2026-12-01)

- [x] Read the scoped VFS lease proof and reproduced both original WAL failures on the current tree. Evidence: `target/IMPL-06/cache-bound-wal/evidence/P6-P6-4-CACHE-BOUND-WAL/current-wal.log`.
- [ ] Initial scoped descriptor bridge in `crates/core/noko-memory/src/cache/bound_vfs.rs` is uncompiled and unwired. Production admission, durable rooted sidecars, runtime injection, duplicate-inode handling across all paths, behavioral tests, aggregate verification and dependency checks remain incomplete. Do not treat this bridge as production-ready.

### Production cache WAL integration verification (2026-12-01)

- [x] Wired the descriptor VFS into the existing WAL admission path with scoped file descriptors, a single SQLite bridge, and native POSIX exclusion reserved by admitted inode. Ordinary DELETE-format opens still use the existing admission route. Canonicalized the private replay directory to support no-follow SQLite opens on Darwin.
- [x] Both historical production WAL failures now pass. A new deterministic regression substitutes a WAL after locked revalidation and confirms that the operation fails while leaving the substitute and main file unchanged. The initial combined memory, adapter and architecture run passed all 147 tests. Strict memory Clippy, locked metadata, and both Hakari checks passed. Focused logs: `target/IMPL-06/phase6-regression-audit/cache-bound-wal-*.log`.
- [x] Added the Lean model `NokoSpec.Core.CacheBoundIO` for lease release, descriptor-bound deletion and modeled journal commit states. Full `lake build` passed 160 jobs.
- [ ] Production cross-platform verification, build tool setup, and independent cache review remain open. Review must specifically address same-process inode aliasing, races around sidecar creation, and crash behavior. Broader adapter Clippy was interrupted by an in-flight rerun receipt type error.

### P6-P6-4-CACHE-BOUND-WAL-REVIEW progress (2026-12-01)

- [ ] Review identified an unresolved same-process inode substitution race: closing a newly opened alias can release another active cache's POSIX locks. Reservation and all admission opens, including SQLite's internal pathname opens, need coordinated ownership and descriptor lifetime protection; deterministic process-lock and release regressions remain required.
- [ ] Preserve non-mutating hot-journal rejection and verify native DELETE, WAL substitution, crash behavior and fair release on the final source. No production repair is claimed. Evidence: `target/IMPL-06/cache-bound-wal-review/evidence/P6-P6-4-CACHE-BOUND-WAL-REVIEW/`.

### Production cache Linux and build-tool verification (2026-12-01)

- [x] Cross-built the production `noko-memory` cache tests and ran both WAL regressions on an ARM64 Linux guest. Both passed. This run precedes the latest cache review edits. Evidence: `target/IMPL-06/phase6-regression-audit/cache-bound-wal-linux-nextest.log`.
- [x] Configured host bindgen to load libclang through its runtime loader. Both WAL cases passed through `mise run test` on macOS with `LIBCLANG_PATH` and `DYLD_LIBRARY_PATH` unset. The README records the libclang prerequisite. Evidence: `target/IMPL-06/phase6-regression-audit/cache-build-from-mise-task.log`.
- [ ] The cache review added descriptor quarantine and tests, then stopped after a provider session error. Current-source verification of those edits and the remaining native-path cases is underway.
- [x] Removed ambient environment reads from the cache quarantine subprocess fixture and release unidentified quarantined descriptors when the last reservation closes. Current locked memory and architecture rerun passed 77 tests, including the raced-alias and WAL replacement regressions, with no leaks reported. Evidence: `target/IMPL-06/phase6-regression-audit/cache-current-no-loader-env-recheck.log`.

### P6-P6-4-CACHE-BOUND-ROLLBACK progress (2026-12-01)

- [x] Routed existing DELETE and new cache operations through retained descriptors and the bound VFS; coordination opens use checked admission. Added synthetic retry and concurrent creation coverage.
- [ ] Safe recovery from interruption before the initial SQLite identity commit remains unresolved: the created empty file is subsequently rejected as foreign. Complete an ownership-safe publication or recovery mechanism and verify it before claiming completion. Independent review and finalization remain downstream. Evidence: `target/IMPL-06/cache-bound-rollback/evidence/P6-P6-4-CACHE-BOUND-ROLLBACK/`.

### P6-P6-4-CACHE-ATOMIC-SEED progress (2026-12-01)

- [ ] Atomic first publication is incomplete: the partial seed implementation passes 2 crash-boundary tests and 26 cache integration tests but has unresolved root and staging-entry replacement races. `Container::create` reopens the root before mkdir; `Root::rename_exclusive` resolves the staged source by name after identity verification. Obtain an approved descriptor-rooted creation and identity-bound publication primitive or an explicit owner-authority contract, then repair and verify before use.
- [ ] Strict memory Clippy failed on an unused mutable binding in `cache/admission/seed.rs`; aggregate cache verification and final-source checks remain pending. The partial changes are not production-ready. The abstract publication model passed Lean. Evidence: `target/IMPL-06/cache-atomic-first-publication/evidence/P6-P6-4-CACHE-ATOMIC-SEED/`. Independent reviews and finalization remain downstream.

### 2026-12-01 — Descriptor publication feasibility and D20 release inventory

- Native probes verified no-replace publication from retained descriptors. On macOS the clone used the opened source after its pathname was replaced and also worked after unlinking the original inode. Linux ARM64 published an unnamed temporary file as UID 501 through the retained descriptor and verified the published inode and original bytes. Both refused an existing destination. Production integration is pending. Evidence: `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/`.
- Locked Cargo workspace metadata resolved all 20 official manifests and 62 actions to 52 unique executable targets in the dual-mode release catalog, with 104 distinct workflow IDs. Each executable is outside the narrowed default build. All 34 architecture and release-unit tests passed. The formal workspace built all 160 jobs. Evidence: `official-plugin-validation/current-d20-workspace-inventory.tsv`, `phase6-current-architecture-release.log`, and `phase6-current-lean.log` in the same audit directory.

### P6-P6-4-CACHE-DESCRIPTOR-PUBLICATION progress (2026-12-01)

- [ ] Drafted Linux retained-root, anonymous-descriptor publication and in-memory SQLite seed serialization. Production integration remains incomplete and is not review-ready.
- [ ] Fresh macOS publication currently fails closed: safe clone destination durability, temporary-source crash and substitution handling remain unresolved. Existing crash tests remain enabled. Linux source binding, no-overwrite, root custody, crash boundaries and cross-platform behavior require final verification.
- [ ] Scoped test and strict Clippy, formatting, LOC and Lean gates remain outstanding or failed; see `target/IMPL-06/cache-descriptor-seed-publication/evidence/P6-P6-4-CACHE-DESCRIPTOR-PUBLICATION/`. Independent review and finalization remain downstream.

### 2026-12-01 — Linux seed implementation and Darwin synchronization

- A locked build of the Linux descriptor-seed implementation passed 26 cache integration tests, 16 memory unit tests, and 11 filesystem unit tests in the ARM64 guest. Source fingerprints matched across the build and test run. These checks include interruption retry, no-overwrite, pinned-directory behavior and both WAL transitions. Evidence: `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-production-all-summaries.log`.
- Separate macOS probes verified that an owner-only, unlinked temporary source can be cloned from its retained descriptor on this APFS volume. The published clone accepted read-only file sync, retained-directory sync, and `F_FULLFSYNC`. This is primitive verification, and production macOS seed publication is in progress. Evidence: `darwin-tmpfile-seed-probe.log`, `darwin-clone-sync-probe.log`, and `darwin-seed-source-contract.md` in the same directory.

### P6-P6-4-CACHE-DARWIN-SEED progress (2026-12-01)

- [ ] Partial Darwin anonymous-source and clone implementation remains fail-closed before destination creation. `fclonefileat` supplies no clone descriptor or identity; post-publication name lookup cannot prove a substituted entry is the published clone. Establish an identity-bound durability method or approved design boundary before enabling it. The admission candidate uses checked-open quarantine and reports unsupported capability distinctly, but is not complete or review-ready.
- [ ] Fresh creation, foreign empty file preservation, crash boundaries, root replacement, concurrent destination integrity, macOS WAL, Linux ARM64, scoped host tests, strict Clippy, formatting, LOC and formal verification remain required on the completed source. Evidence and edit intentions: `target/IMPL-06/cache-darwin-descriptor-publication/evidence/P6-P6-4-CACHE-DARWIN-SEED/`. Independent reviews and finalization remain downstream.

### P6-P6-4-CACHE-APFS-SYNC progress (2026-12-01)

- [x] Enabled no-replace Darwin descriptor cloning from a vetted same-device anonymous scratch file; checked the destination bytes, metadata, root and name before and after durable synchronization, and retained its reservation and descriptor through ordinary admission. Linux publication remains in place.
- [x] Final host fsafe, memory and architecture Nextest passed 125 tests; scoped strict Clippy, formatting, LOC and full Lean build passed. Evidence and source digests: `target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/`.
- [ ] Deterministic injection precisely during sync and the handoff is not covered by the added tests; independent integrity and adversarial review and workflow finalization remain downstream. Linux final-source validation was not run.

### 2026-12-01 — APFS production seed verification

- The macOS production cache and fsafe implementation now publishes a prepared seed through descriptor-bound APFS cloning, verifies and synchronizes its read-only destination, then retains the admitted inode reservation through normal open. The scoped macOS suite passed 125 tests, including fresh creation, subprocess interruption, foreign seed rejection, and existing WAL/cache behavior. Evidence: `target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-final.log`.
- The locked ARM64 Linux rerun of the integrated sources passed all 53 cache, memory and fsafe tests, with build and test source fingerprints agreeing. Hakari generation reported no diff. Evidence: `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log` and `final-apfs-hakari-diff.log`.

### P6-P6-4-CACHE-NONBLOCKING-LEAF progress (2026-12-01)

- [x] Forced nonblocking checked leaf opens and rejected nonregular entries before and after open, retaining reserved-inode descriptor quarantine and reservation behavior. Synthetic regular, FIFO and synchronized FIFO substitution tests were added.
- [x] Locked offline noko-memory package tests passed 61 tests; strict package Clippy, selected-file formatting, source diff review and per-crate LOC checks passed. Evidence: `target/IMPL-06/cache-nonblocking-leaf-admission/evidence/P6-P6-4-CACHE-NONBLOCKING-LEAF/`.
- [ ] Independent integrity, adversarial and integration reviews and workflow finalization remain downstream.

### 2026-12-01 — Orphan sidecar and checked-open review

- Fresh SQLite cache creation now rejects orphan WAL, SHM, and rollback journal entries before seed publication. The APFS tests also exercise byte drift after synchronization and inode substitution during normal admission. The combined host run passed 132 tests across 15 binaries without skips. Riela accepted the repaired tests and adversarial review. Evidence: `target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-ar01.log` and the corresponding workflow events.
- The shared cache leaf opens are nonblocking and reject special files. Riela accepted the scoped test and adversarial review, including tests that exercised a regular leaf changing type during admission. Combined-tree review remains open. Evidence: `target/IMPL-06/cache-nonblocking-leaf-admission/events.jsonl`.

### 2026-12-01 — Canonical time signal

- Implemented the bound `noko/time-signal` adapter with explicit scheduled time, IANA timezone, authored interval and version validation; unrelated built-ins retain injected dispatch. The focused authorized-adapter test covers DST, default and explicit intervals, invalid inputs, and cancellation.

### 2026-12-01 — PublicWeb authored actions and provider discovery

- The authorized adapter implements PublicWeb response, parse, and HTTP page actions with bounded projection, one rendering pass for authored configuration, and distinct cancellation and response failures. Raw and normalized URL policy is checked before DNS or HTTP. Browser page projection and application composition remain open.
- Discovery dispatches all five providers through host-approved capabilities. The guarded Exa sender uses pinned TCP and TLS and refuses redirects. Three local TLS fixtures cover the request, exact response limit, and refusal to send a second request.
- The egress-isolated run passed 64 PublicWeb tests and six authorized adapter tests, independently of the four ignored live provider checks. Scoped adapter Clippy passed. Evidence is in `target/IMPL-06/phase6-regression-audit/publicweb-authored-qualification-e43ba9b/`.

### 2026-12-01 — Canonical utterance matching

- The authorized `noko/utterance-match` adapter matches normalized wake phrases and ordered intents without a network or model. It keeps original extended grapheme boundaries in the command remainder and returns explicit workflow branch labels.
- Ordinary regexes retain their fast engine. Advanced lookbehind and backreferences use checked program, repetition, delegate, and backtracking limits. Authored syntax outside the supported Regexpx dialect remains invalid. The matcher checks cancellation between individual patterns.

### 2026-12-01 — Trusted built-in host composition

- Added a per-validated-workflow adapter composition with explicit host-supplied state grants, clock, PublicWeb and discovery ports, credentials, and an unavailable terminus. The authorized runner fixture exercises data, KV and cache, authored configuration, identity and scope rejection, cancellation, local PublicWeb parsing and discovery provider denial without network access.
- Locked offline Rust 1.100 adapter check, strict all-targets Clippy, focused runner fixture and scoped formatting passed. Complete logs and exit statuses: `target/IMPL-06/builtin-composition-verification/final-{check,clippy,test,format}.{log,exit}`.
- Application factory wiring and remaining unimplemented built-ins remain open; this composition is constructible by a host through `WorkflowPluginAdapter`.

### 2026-12-01 — Canonical progress tracker

- Implemented the authorized `noko/progress-tracker` action with identity sweeps, decreasing counters, and round-robin scheduling. It validates opaque state, preserves literal identifiers, and applies the authored turn budget.
- Focused unit and authorized integration tests cover replay, limits, incompatible modes, and complete state chains using synthetic data. This is a pure scheduling action.
