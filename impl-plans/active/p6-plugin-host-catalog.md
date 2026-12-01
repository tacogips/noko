# Phase 6 Plugin Host and Catalog Implementation Plan

**Status**: In Progress — catalog security and parity residuals need owner ratification; see p6-closeout-ledger.md.
**Design Reference**: `design-docs/specs/design-server-cli-bots-ask.md` §3.1, §4, §9, §11; `decisions.md` D12, D16, D19–D24
**Created / Last Updated**: 2026-11-28 / 2026-12-01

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
pub struct PluginManifest { pub id: String, pub name: String, pub version: Version, pub min_noko_version: Option<Version>, pub description: String, pub platforms: Vec<Platform>, pub build: Vec<BuildHook>, pub actions: Vec<Action>, pub commands: Vec<CommandSpec>, pub events: Vec<EventHook>, pub startup: Vec<StartupHook> }
pub struct CommandSpec { pub name: String, pub executable: String, pub args: Vec<String>, pub description: Option<String>, pub host_scopes: ScopeSet, pub timeout_seconds: Option<u64> }
pub struct PluginExecConfig { pub denied_commands: Vec<Vec<String>>, pub sandbox: bool, pub auto_install: bool }
pub enum SandboxMode { Auto, Seatbelt, Bubblewrap, Container }
pub enum PluginSource { Installed, Linked }
pub struct ResolvedAction { pub plugin_id: PluginId, pub action_name: String, pub pinned_executable: PathBuf, pub declared_host_scopes: ScopeSet }
pub enum PluginResolutionError { ExcludedIdentifier, NotFound, Disabled, AmbiguousBinding, CommandNotSupported }
pub enum PluginExecutionError { SandboxUnavailable, PolicyBlocked, InvalidManifest, ProcessFailed, ChecksumMismatch, OfflineInstallBlocked }
pub struct PluginInvocationContext { pub invocation_id: InvocationId, pub plugin_id: PluginId, pub entry_kind: EntryKind, pub entry_name: String, pub workflow_session_id: Option<SessionId>, pub effective_scopes: ScopeSet, pub confinement_established: bool }
pub trait PluginRegistry { fn resolve(&self, id: &str) -> Result<ResolvedAction, PluginResolutionError>; fn resolve_command(&self, cmd_name: &str) -> Result<ResolvedAction, PluginResolutionError>; }
pub trait PluginLauncher { async fn launch(&self, action: ResolvedAction, caller: CallerPolicy) -> Result<InvocationResult, PluginExecutionError>; }
pub struct DispatchingNodeAdapter { pub dependencies: AdapterDependencies }
pub struct BoundFollowUpSender { pub backend_session_id: NonEmptyString, pub session: AcpSession }
```

## Contracts and invariants

- Strict TOML/serde `noko-plugin.toml` top-level metadata (`id`, `name`, `version`, `min_noko_version`, `description`, `platforms`) and `[[build]]`, `[[actions]]`, optional `[[commands]]` (`D23`), `[[events]]`, `[[startup]]`. Reject unknown fields, invalid IDs, semver, platforms, traversal/control characters or paths outside plugin root/approved binary directory, duplicate section names and workflow IDs, excluded namespaces/command prefixes (`apple*`, `kaiba*`, `monja*`) and `sandbox = "none"`. A plugin supports `noko plugin exec` (`cmd` mode) if and only if `[[commands]]` is non-empty. Check platform and minimum host version at activation.
- User `~/.noko/plugins/` and project `.noko/plugins/` roots use `noko-fsafe::Root` and `noko-flock`; directories 0700, metadata/logs 0600. Atomic `registry.json`; `installed/<id>/`, `config/<id>/`, `state/<id>/`, bounded `logs/<id>/plugin.jsonl`. Preserve config/state on update/uninstall except explicit purge.
- Owner lifecycle: search, download, install, uninstall, update, link, unlink, enable, disable, list, config-dir, config (`show|deny|allow|set-sandbox|set-auto-install`), action, exec (`D23`), log. Default official plugins and custom/third-party plugins share ONE unified package model (`Available | Installed { enabled } | Linked { enabled }`); default plugins differ only in being pre-registered in the built-in default catalog so they appear in `list`/`search` out of the box. Unlink removes registry entry only, never linked source; update rejects Linked and Available; disable stops startup and excludes resolution. Download/install/update stage, validate manifest and SHA-256 digest, optionally execute build hooks (`--no-build` skips), then atomically publish; failure preserves prior state; uninstalling a cataloged plugin returns it cleanly to `Available`.
- `noko plugin exec <command> [args...]` (`D23`): resolves `<command>` deterministically across enabled installed/linked plugins' `[[commands]]` and `Available` entries in the unified catalog (failing closed on `NotFound`/`Disabled`/`AmbiguousBinding`/`CommandNotSupported`). Enforces `[plugin.exec].denied_commands` (matching both whole command names like `"x-writer"` and subcommand paths like `"x-reader digest"`) BEFORE download or spawn; project config may only add denials (union with user config) and can never relax user denials. When a resolved catalog package is `Available` and neither `--offline` nor `auto_install = false` is set, invokes the unified verified download/install pipeline into `~/.noko/plugins/installed/<id>/` (failing closed on checksum mismatch or network failure). Runs under `noko-sandbox` by default (`sandbox = true`) with stdio/exit-code passthrough; only user/operator config may set `[plugin.exec].sandbox = false` (project config can never disable sandboxing; `[[actions]]`/`[[events]]`/`[[startup]]`/`[[build]]` remain unconditionally sandboxed).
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
| Resolution | All 66 built-ins and 29 upstream rows, aliases, disabled, zero and duplicate enabled bindings, pinned reader/draft/sender despite hostile args/env; `[[commands]]` opt-in (`supportsCmd`), `plugin exec` resolution, ambiguous command rejection |
| `plugin exec` & config (`D23`) | Canonical subcommand extraction over final child argv (global flags before subcommand, `--`, manifest `args` prefix); whole-command and subcommand-path `denied_commands` blocking before download/spawn; publisher trust-anchor & rollback serial checks + `ReleaseId` binding; `noko-dirtxn` journaled atomic generation commit & crash/interleaving recovery; `auto_install_suppressed` after uninstall; hook-free implicit install; user-only `unsandboxed_releases` opt-out (never project/linked/new artifacts, never issuing `NOKO_PLUGIN_AUTH_TOKEN` when unconfined); per-target packaged manifest + dual-tier CLI smoke test gate |
| Isolation and authorization | Unsupported sandbox no spawn; ancestor mount rejection; all four entry kinds confined; secret/control socket inaccessible; scope intersection; token expiry/revocation, 401 with zero fallthrough, unconditional 403 owner operations on both transports |
| Adapter | Seven backends and all node kinds; nonempty follow-up, cancellation with pending permission reply before close, deadline and timeout, ACP -32602 no retry, redaction, watchdog |
| Architecture | No Layer 5 to Layer 3 compile dependency; environment injection at composition root; file size below 1000 lines |

Pitfalls: checking only leaf mounts permits an ancestor to expose secrets; authorization after fallback elevates a revoked bearer; using a cancelled token for ACP cleanup loses permission replies. Keep package tier pins immutable even when caller supplies arguments.

## Lean traceability and verification

`formal/NokoSpec/Services/PluginSystem.lean` models manifest validity, lifecycle, deterministic resolution, confinement and scoped authorization; `ServerAuthSandbox.lean` covers HTTP dispatch and sandbox boundaries. Map each applicable theorem to corresponding positive and negative Rust test when implemented; Lean proof does not replace runtime integration tests.

After implementation, run `CARGO_TERM_QUIET=true cargo test -p noko-plugin -p noko-adapter`, `CARGO_TERM_QUIET=true cargo clippy -p noko-plugin -p noko-adapter --all-targets -- -D warnings`, and the relevant standalone Lean modules with `cd formal && lake env lean -DwarningAsError=true NokoSpec/Services/PluginSystem.lean`. Use `NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1` if nextest is used.

## Completion criteria

- [ ] Disposition: OPEN — Implement P6-1 through P6-4 with contracts and catalog above. Remaining implementation gaps are listed below and proposed for IMPL-07 or IMPL-11 in the ledger; owner ratification is pending.
- [ ] Disposition: OPEN — Execute matrix and verification; record results and Lean theorem mapping. P6C-12b passed; a complete Lean theorem-to-test mapping remains unverified (proposed IMPL-09, ledger).
- [ ] Disposition: OPEN — Review integration and update progress before completion. Independent integration review is deferred to IMPL-09 (ledger).

## Progress log

### Session: 2026-12-01 — speech projection dispatch binding

- [x] Bind production speech projection to the origin-authorized catalog driver. The host supplies per-node artifact references and a speech-only projector; other plugin targets retain their existing projection route. The catalog driver loopback test covers a transcript, oversized result, in-flight cancellation, and fallback isolation; existing artifact admission tests remain in place.
- Focused speech tests passed (3 tests, `target/speech-dispatch-final-test-rerun.log`, exit 0). Touched-file Clippy, formatting, and line-count checks passed (`target/speech-dispatch-final-clippy-rerun.log`, `target/speech-dispatch-final-fmt-rerun.log`, and `target/speech-dispatch-final-loc.log`, each exit 0). No live providers were used.

### Session: 2026-12-01 — speech-to-text integration

- [x] Disposition: superseded by the speech projection dispatch session above — Complete production speech-to-text admission and verify the full runner path. The host now binds provider, model, credential and artifact roots to a workflow and origin. A typed attachment projector and a bounded no-follow artifact reader feed the existing transcription transport; authored configuration selects an attachment index only. The synthetic loopback test passed via validated catalog binding, projection, and adapter dispatch (`target/speech-test-final.log`, exit 0); independent server speech tests, including confinement, size, cancellation, and command capability checks, passed (`target/speech-final-server-test.log`, exit 0).
- The subsequent speech projection dispatch session above completed automatic projector binding and exercised the full catalog `DispatchDriver`. Live provider requests remain opt-in and were not made.

### Session: 2026-12-01 — production catalog inventory (historical; superseded by P6C-03–07)

- **Historical inventory (2026-12-01):** A static audit traced the 66 official IDs through the production host. It found 40 reachable implementations, two adapter-only handlers (`array-gather` and `command-result`), and 24 IDs with declarations only. JSON Transform and Array Select are reachable through the data handler. See the final event in `target/IMPL-06/phase6-regression-audit/d20-production-catalog-blockers-opus-42106ec/` for the inventory and source references.
- [x] Compose Command Result with trusted host grants, effective timeouts, admission and teardown. The synthetic catalog and runner tests passed, along with all five independent adapter tests. The independent log is `target/command-result-r1/verify-adapter-independent.log`. Real process-tree shutdown through the catalog path remains unverified.
- Independent process-runner verification passed 10 tests, including real process-group cleanup after cancellation and timeout. The ignored test is a child-process fixture. See `target/command-result-r1/verify-procrun-process-groups.log`.
- [x] Add typed durable fanout join storage scoped to the parent invocation. Nine SQLite fanout and journal tests and strict Clippy passed. See `target/fanout-join-independent-verification/`.
- [x] Publish an empty fanout join through the normal runner using atomic parent settlement and the pinned destination. Fourteen focused tests passed, including reopen without source replay and rejection of stale claims, alternate destinations, cancellation and handover. See `target/runner-fanout-independent/`.
- [x] Nonempty dispatch, durable recovery and authenticated Array Gather: `target/d25-cleanup/coordinator-server-graphql-rerun.log` and `target/IMPL-06/p6-closeout/P6C-01/`. Failure policies, concurrency, items, dependencies, output inclusion and external fanout: Deferred to IMPL-07 (owner-ratified 2026-12-02), P6C-D2. Write ownership and change tracking remain IMPL-11 (P7-D5).
- The nonempty fanout branch journal now preserves the pinned plan and checks the active parent claim at reservation and terminal settlement. Eight focused planner and SQLite tests and strict Clippy passed. The production runner still needs to execute and publish those branches. See `target/riela-claimed-journal-verification/`.
- Parent-linked child claims now fence stale admission and saves, retaining known progress for a correctly re-admitted generation. Six SQLite tests, one claimed child Runner test, four fanout-filtered Runner tests and strict scoped Clippy passed. Normal Runner execution from the pinned branch entry remains open. See `target/riela-parent-child-claim/`.
- Independent locked offline Nextest passed all 123 Session and SQLite tests on the worktree containing parent-linked claims. See `target/IMPL-06/phase6-regression-audit/storage-session-post-claims.log`.
- [x] Add durable `noko/page-state` load and revision-checked update through the authored host. Eight focused tests passed, covering scope, bounds, stale and concurrent revisions, and reopen. Strict adapter Clippy passed. See `target/phase6-page-state/`. This contract uses a reserved KV prefix and differs from Riela's stateless helper. Compatible pre-existing values under the prefix remain a migration consideration.
  - Command Result production catalog composition now uses origin-bound host grants and shared admission/lifecycle ports. Synthetic catalog dispatch verifies the authored deadline and teardown; real process-tree and host behavior remain to be verified. Fanout and Array Gather remain open.
- [x] Integrate Speech to Text with the authenticated catalog dispatch driver, admitted audio attachments and synthetic loopback transcription. Three focused tests passed, including oversized responses and in-flight cancellation. Scoped Clippy and formatting passed. See `target/speech-dispatch-final-*.log`.
- [x] Route Web Collect through the official manifested action and restricted subprocess arguments. Four focused tests passed across authored dispatch, catalog precedence and selected-origin grants. See `target/web-{adapter,origin,catalog}-final-verification.log`.
- [x] Provision Web Collect from the host-owned catalog selector, approved plugin store and admission policy. The composed macOS test passed with a synthetic executable and bounded input, and rejected altered origins, competing grants and changed manifest digests. See `target/web-collect-authority-verification/`. Phase 7 still needs to configure and verify the installed package and executable.
- [x] Dispatch Handover Request through an admitted synthetic Work attempt. An authored question reaches the suspended packet, and stale or absent Work authority cannot persist a request. See `target/phase6-handover-request/`.
- [x] Carry the resolved step ID into Handover Request output. The normal catalog test passed and rejected a forged authored `stepId`. The stale-binding test and scoped strict Clippy passed. See `target/phase6-handover-step-provenance-verification/`.
- [x] Bridge an authorized takeover reservation into the host-owned catalog Work ingress and verify resumed execution after reopen.
- [x] Implement and verify the remaining declared IDs. Disposition: catalog paths for all 24 historical IDs are covered below; production chat connectors are deferred to IMPL-07 (P6C-D3). P6C-15 `catalog-tests.log` failed `maintenance_is_confined_to_its_owner` for cache maintenance, not a declared-only ID; P6C-16e and P6C-17 supersede the earlier owner-binding review.
  - `chat-persona-router`: `authored_catalog_route_uses_trusted_event_and_denies_cross_scope`, P6C-07c `adapter-nextest.log`.
  - `chat-persona-memory-read`, `chat-persona-memory-write`: `persona_memory_authored_dispatch_requires_grant_and_isolates_scope_after_reopen`, P6C-07c `adapter-nextest.log`.
  - `chat-reply-worker`: synthetic catalog dispatch, `target/chat-reply-verification/independent-result-contract.log`; production connector P6C-D3.
  - `claude`, `codex`, `gemini`: `sdk_worker_catalog_dispatch_three_vendors`, P6C-07c `server-nextest.log`.
  - `cursor`: `cursor_acp_grant_routes_through_catalog_factory`, P6C-07c `server-nextest.log`; production launcher provisioning P6C-D4.
  - `git-commit`: `catalog_runner_commit_replay_and_grant_refusals`, P6C-17 `adapter-server-nextest-initial.log`.
  - `git-push`, `git-publish-branch`: `catalog_runner_transport_branch_creation_and_replay`, P6C-17 `adapter-server-nextest-initial.log`; the test iterates over each route individually, both tracked and untracked (`command_tests/git_commit_tests/transport.rs`).
  - `handover-request`: `target/phase6-handover-request/` and `target/phase6-handover-step-provenance-verification/` catalog tests.
  - `home-assistant-read`, `home-assistant-write`: `catalog_home_assistant_read_write_and_denial`, P6C-07c `server-nextest.log`.
  - `improve-workflow-apply`: `sequential_runner_persists_the_provenance_used_by_apply` and `receipt_apply_and_replay_check_persisted_provenance`, P6C-07c `server-nextest.log`.
  - `improve-workflow-context`: `catalog_and_durable_authority_require_exact_current_invocation`, P6C-07c `server-nextest.log`.
  - `private-workflow`: `pinned_catalog_and_running_attempt_reach_synthetic_container`, P6C-17 `adapter-server-nextest-initial.log`.
  - `workflow-create-register-run`: `catalog_runner_create_and_denial_matrix` and `create_catalog_native_and_authority_denial`, P6C-07c `server-nextest.log`.
  - `page-state`: `page_state_catalog_survives_reopen_and_isolates_workflow`, P6C-06b `tests.log`.
  - `web-collect`: `target/web-collect-authority-verification/` composed catalog test.
  - `audio-segments`, `video-frames`: synthetic catalog paths in `target/d25-cleanup/coordinator-server-graphql-rerun.log`.
  - `speech-to-text`: `target/speech-dispatch-final-test-rerun.log` catalog DispatchDriver.
  - `text-to-speech`: `target/IMPL-06/p6-closeout/P6C-08b/tests.log` ElevenLabs and VoiceVox catalog-driver tests; OpenAI catalog publication `target/media-verification/`.
- [x] Exercise OpenAI, ElevenLabs and VoiceVox Text to Speech transports against synthetic loopback. Six transport tests, one OpenAI catalog-driver publication test and three media unit tests passed. Strict Clippy passed for AI Agents and Server. See `target/media-verification/`.
- [x] Delivered catalog paths: ElevenLabs and VoiceVox (`target/IMPL-06/p6-closeout/P6C-08b/tests.log`), Apple and command, Audio Segments and Video Frames (`target/d25-cleanup/coordinator-server-graphql-rerun.log`). Media residuals deferred to IMPL-11 (P6C-D5); pinned-container ffmpeg/ffprobe is IMPL-07.
- [x] Exercise Chat Reply Worker through normal authenticated catalog dispatch with an invented message and synthetic connector. Both tests passed, covering exact event grants and refusal to replay an uncertain delivery. Strict Clippy passed for `builtin_host`. See `target/chat-reply-verification/independent-{result-contract,clippy-current}.log`.
- [x] Persist inbound event receipt admission in SQLite, scoped by authenticated origin and workflow, before dispatch.
- [ ] Production chat reply connector. Disposition: deferred to IMPL-07 (P6C-D3); see `p6-closeout-ledger.md`.
- Four isolated media tests passed for audio segment planning, video timestamps, and frame deduplication. Server integration remains open. See `target/m3-media-logic/`.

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
- Historical checkpoint (superseded by configured json-transform and array-select dispatch below): Added composable host-configured json-route, json-compose, and unbound array-batch execution with bounded validation and authorized adapter reach-through. Bound receipts fail closed; json-transform, array-gather, and array-select remain incomplete. Runner delivery of validated config/version/template context, authenticated fanout provenance, and Swift-compatible canonical receipt encoding remain required.
- Locked offline adapter Nextest passed 32 tests; strict adapter Clippy and selected-file formatting passed. Independent review and overall P6-4 completion remain pending. Evidence: `target/IMPL-06/builtin-data-runtime/evidence/P6-P6-4-BUILTIN-DATA-RUNTIME/`.

### 2026-12-01 — P6-4 configured built-in data runtime
- [x] Connected validated authored configuration through the authorized workflow plugin adapter to data built-ins, with typed one-pass input rendering, literal schemas, whole-input compose filtering, and legacy executor compatibility. Caller input remains independent of configuration.
- [x] Authorized adapter regressions cover rendered route, compose and batch, hostile input config, single-pass values, projections, unsupported expressions and provider fallback. Locked offline adapter Nextest passed 33 tests; strict Clippy and selected-file formatting passed.
- [ ] Disposition: IMPL-09 independent integrity, adversarial and integration review covers the historical slices: X writer runtime; trusted workflow launch; memory workflow runtime; independent macOS cache and adapter verification; clean WAL reopen; bounded memory search; write-intent runtime; workflow-level review; descriptor seed publication and atomic seed (see `p6-closeout-ledger.md`). Their individual progress entries remain recorded.
  Historical review note: Independent integrity, adversarial and integration review remain downstream. Historical: json-transform and array-select subsequently implemented (see configured dispatch below); authenticated gather covered by P6C-01. Evidence: `target/IMPL-06/builtin-configured-runtime/evidence/P6-P6-4-BUILTIN-CONFIGURED-RUNTIME/`. Overall P6-4 criteria remain unchecked.

### 2026-12-01 — P6-3 confined action stdin

- [x] Added source-compatible action stdin methods with a 1 MiB pre-resolution limit and unchanged default EOF; approved bytes pass through the existing confined process path.
- [x] The local Seatbelt fixture verifies exact binary bytes and EOF, default EOF, fixed action arguments, and oversized rejection without child spawn. Scoped pinned tests and checks are recorded under `target/IMPL-06/plugin-workflow-stdin/evidence/P6-P6-3-PLUGIN-STDIN/`.
  Historical review note: Independent integrity, adversarial, and integration review remain downstream; overall P6 completion criteria remain unchanged.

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
  Historical review note: Independent integrity, adversarial and integration review remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 data transform and selection

- [x] Added configured json-transform and array-select dispatch with bounded typed operations, strict pointers, cancellation, and schema validation. Synthetic adapter tests cover chains, selection, invalid input, and amplification.
- [x] Locked offline plugin and adapter tests passed 102 tests; strict Clippy, selected-file formatting, and PluginSystem Lean passed. Evidence: `target/IMPL-06/builtin-data-transform-select/evidence/P6-P6-4-DATA-TRANSFORM-SELECT/`.
  Historical review note: Independent integrity, adversarial, and integration review remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 X reader launch smoke

- [x] Added an opt-in macOS arm64 smoke test linking the unmodified X manifest and real approved reader and writer pins, then dispatching synthetic no-digest-output through the confined workflow adapter. A mismatched digest is rejected before dispatch.
- [x] Locked offline opt-in smoke passed 1 test; default adapter package passed 50 tests; strict Clippy, selected-file formatting, and 134-line LOC check passed. Evidence: `target/IMPL-06/plugin-x-reader-launch-smoke/evidence/P6-P6-4-X-READER-LAUNCH-SMOKE/`.
  Historical review note: Independent integrity, adversarial, and integration review remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 Resend API test policy

- [x] Added authorized loopback CLI request and response coverage, exact opt-in gating tests, and a documented bounded read-only live smoke with a dedicated credential. The live request was not run.
- [x] Locked offline Resend Nextest passed 32 tests; scoped strict Clippy and formatting passed. Evidence: `target/IMPL-06/resend-api-test-policy/evidence/P6-P6-4-RESEND-API-TEST-POLICY/`.
  Historical review note: Independent integrity, adversarial and integration review remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 X writer runtime entry point

- [x] Disposition: historical progress recorded; remaining parity is described below — Added writer-specific CLI dispatch, four post mutation decoders, bounded authenticated single-attempt transport, response projection and synthetic loopback CLI regressions. Full GraphQL grammar, social identity resolution, remaining mutation catalog, provider error mapping and broader compatibility remain incomplete; no live writes were performed.
- [x] Disposition: historical checkpoint reconciled — The final workspace Nextest and strict Clippy passed in P6C-12b/nextest.log and clippy.log; independent review remains assigned to IMPL-09. Evidence: `target/IMPL-06/plugin-x-writer-runtime-entrypoint/evidence/P6-P6-4-X-WRITER-RUNTIME/`. Overall P6-4 criteria remain unchecked.

### 2026-12-01 — P6-4 X workflow review repairs

- [x] Addressed X-AR-01 and X-AR-02: preserve the read gateway payload and reject effective runtime redirection of authored state files. Offline focused and real-reader tests passed 11 each; package tests passed 117; strict Clippy, selected formatting and PluginSystem Lean passed. Evidence: `target/IMPL-06/plugin-x-workflow-commands/evidence/P6-P6-4-X-WORKFLOW-COMMANDS/ar-final-check-*`.
  Historical review note: Independent integrity, adversarial and integration review remain downstream. Launcher capture-limit ownership remains with integration.

### 2026-12-01 — P6-4 Threads API test policy

- [x] Exercised the real reader request and transport against loopback with a synthetic credential and exact request assertions; retained the canonical production authority and redirect policy. Added an exact opt-in read-only live smoke using a dedicated injected credential; no live request was run.
- [x] Locked offline reader/core Nextest passed 15 tests; scoped strict Clippy, selected-file formatting, and LOC checks passed. Evidence: `target/IMPL-06/thread-api-test-policy-injection/evidence/P6-P6-4-THREAD-API-TEST-POLICY/`.
  Historical review note: Independent integrity, adversarial, and integration reviews remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 Codex teardown investigation

- [ ] Disposition: OPEN — Historical `agent host close failed` remains unclassified: the recorded error omits the underlying close outcome. A controlled fake process held beyond the one-second shared cleanup budget reproduced a host close timeout, but does not establish the historical cause; 20 instrumented adapter aggregate runs passed. No production or fixture repair is claimed. Resume with a representative captured close outcome or a deterministic reproduction, then preserve strict teardown and rerun final gates. Evidence: `target/IMPL-06/adapter-codex-teardown-reliability/evidence/P6-P6-4-CODEX-TEARDOWN-RELIABILITY/`. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### 2026-12-01 — P6-4 X writer variables and parity

- [x] Added bounded positional JSON request envelopes, declared-variable validation and four direct-message operations with typed projections and synthetic loopback CLI coverage. The envelope is an extension: upstream provides no variables flag or envelope. Independent review found and rechecked a corrected nullable-variable compatibility issue.
- [x] Scoped locked offline Nextest passed 28 tests; strict Clippy, selected formatting and LOC checks passed. Evidence: `target/IMPL-06/plugin-x-writer-variables-and-parity/evidence/P6-P6-4-X-WRITER-RUNTIME/`.
- [ ] Disposition: OPEN — Full mutation parity remains incomplete: list follow/unfollow/pin/unpin, compatible OpenAPI mutations including hideReply and DM blocking, article/media operations, attachments, and broader GraphQL grammar remain. Attachment uploads require multiple provider requests and conflict with this pass's single-attempt constraint. Formal review and overall P6-4 completion remain downstream. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### 2026-12-01 — P6-4 transform/select Unicode repair
- Added integral JSON limit decoding and canonical Unicode transform comparisons, retaining authored output; local Swift reference confirms canonical pointer lookup and object-key equality.
- Locked offline plugin and adapter Nextest passed 111 tests; adapter strict Clippy, selected-file formatting and LOC checks passed. Evidence: `target/IMPL-06/builtin-data-transform-select-unicode/evidence/P6-P6-4-DATA-TRANSFORM-SELECT/`.
- [ ] Disposition: OPEN — Resolve object equality for duplicate canonically equivalent keys and bound its worst-case comparison work; add isolated regressions and rerun final-source gates. Independent review remains downstream. Overall P6-4 criteria remain unchanged. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### 2026-12-01 — P6-4 X writer parity continuation

- [x] Added list follow/unfollow/pin/unpin and ten compatible OpenAPI mutations, including hideReply and DM blocking, with synthetic CLI coverage; this supersedes those gaps in the preceding X writer entry. Empty successful responses normalize to an empty JSON object.
- [x] Locked offline scoped Nextest passed 34 tests; strict Clippy, selected formatting and LOC checks passed. Independent bounded review found no new material defect. Evidence: `target/IMPL-06/plugin-x-writer-variables-and-parity/evidence/P6-P6-4-X-WRITER-RUNTIME/continuation1-*`.
- [ ] Disposition: OPEN — Remaining gaps include other OpenAPI, article and media commands, attachments, broader GraphQL grammar, and upstream-compatible nonnumeric list IDs. Overall P6-4 completion remains unchecked. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### 2026-12-01 — P6-4 Threads environment isolation repair

- [x] Moved the opt-in live readiness smoke to the reader integration test, preserving the synthetic in-crate loopback test and production canonical HTTPS routing. No live request was made.
- [x] Locked offline architecture Nextest passed 28 tests; all six Threads packages passed 26 tests; scoped strict Clippy, selected-file formatting, and LOC checks passed. Evidence: `target/IMPL-06/thread-live-smoke-env-isolation/evidence/P6-P6-4-THREAD-API-ARCHITECTURE/`.
  Historical review note: Independent integrity, adversarial, and integration review remain downstream; overall P6-4 criteria remain unchanged.

### 2026-12-01 — P6-4 canonical object equality repair

- [x] Implemented bounded one-to-one canonical object-key comparison, recursive collision rejection, and controls for nested equality, mismatched values, duplicate-key reuse, and repeated comparisons. Existing value spelling is retained.
- [x] Locked offline shared Nextest passed 114 tests; selected formatting and LOC checks passed. Evidence: `target/IMPL-06/builtin-data-canonical-object-equality/evidence/P6-P6-4-DATA-TRANSFORM-SELECT/`.
- [ ] Disposition: OPEN — The historical adapter Clippy blocker is superseded by P6C-17/17b strict Clippy and P6C-12 clippy. Exact Swift collision precedence still requires order-preserving upstream ingestion because `serde_json::Value` has already discarded authored order and exact duplicate keys. Independent reviews remain downstream. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### 2026-12-01 — P6-4 X writer second continuation

- [x] Added fourteen compatible single-request OpenAPI mutations, schema-aware variable typing and escaped nonnumeric list identifiers; synthetic CLI tests cover canonical requests, optional values and exactly-once dispatch.
- [x] Locked offline scoped Nextest passed 41 tests; selected formatting and LOC checks passed. Independent code review identified and rechecked the optional-string correction. Evidence: `target/IMPL-06/plugin-x-writer-variables-and-parity/evidence/P6-P6-4-X-WRITER-RUNTIME/continuation2-final-*`.
- [ ] Disposition: OPEN — The historical Cargo.lock and Clippy blocker is superseded by P6C-17/17b and P6C-12 build and clippy. Remaining contract gaps include updateStreamRules, article and media operations, attachments, dot-segment IDs and broader GraphQL grammar. Overall P6-4 criteria remain unchecked. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### 2026-12-01 — P6-4 trusted workflow KV binding

- [x] Added validated runner workflow forwarding, host-bound SQLite KV operations, bounded legacy-compatible storage, and real runner isolation tests. Locked offline Nextest passed 133 tests; strict scoped Clippy, selected formatting and LOC checks passed. Evidence: `target/IMPL-06/builtin-kv-trusted-workflow-binding/evidence/P6-P6-4-BUILTIN-KV/`.
- [x] Disposition: historical blocker superseded by the 2026-12-01 Built-in application factory binding and P6C-07c owner-isolated stores. Historical entry: Production host composition still must construct a private owner/workflow KV binding and install the adapter in its dispatch factory; GraphQL launch and runner execution paths are outside this assignment. Template interpolation compatibility remains to be completed. Independent reviews and overall P6-4 completion remain downstream.

### 2026-12-01 — P6-4 X writer articles and media

- [x] Added article draft/publish and three host-admitted single-request media mutations, with synthetic Wiremock tests and no live writes. Locked offline scoped Nextest passed 49 tests; strict Clippy, selected-file formatting and LOC checks passed. Evidence: `target/IMPL-06/plugin-x-writer-articles-media/evidence/P6-P6-4-X-WRITER-RUNTIME/`.
- [ ] Disposition: OPEN — Chunked attachment orchestration, duplicate attachment preflight and partial-stage failures remain incomplete. Production host population of `NOKO_PLUGIN_ALLOWED_READ_ROOTS` is not found in the adapter/server and requires its owner; writer fails closed without admission. Other remaining gaps include updateStreamRules, broader GraphQL grammar and other unproven mutations. Overall P6-4 completion remains unchecked; independent reviews are downstream. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### 2026-12-01 — P6-4 durable routine adapter

- [x] Added host-bound routine built-ins through the authorized workflow adapter, SQLite-backed routine service, bounded record/origin reads, schedule effects and trusted optional workflow deactivation. Scoped locked offline tests passed 7; strict scoped Clippy, selected formatting and LOC checks passed. Evidence: `target/IMPL-06/builtin-routine-durable-runtime/evidence/P6-P6-4-BUILTIN-ROUTINES/`.
  Historical review note: P6C-16e/17 supersede the historical routine-store composition blocker: owner-private storage is lazy and activator errors are redacted; eventRoot was removed. Routine deactivation requires a default-deny grant. Exact template interpolation parity for floating-point values is unverified. Independent integrity, adversarial and integration reviews remain downstream; overall P6-4 completion remains unchecked.

### 2026-12-01 — P6-4 X writer stream rules

- [x] Implemented updateStreamRules validation, app-preferred credentials, single provider submission, flags and nested projection in the real writer; synthetic loopback tests cover dispatch and pre-network failures. No live request was sent.
- [x] Locked offline focused package tests passed 54 tests and strict scoped Clippy passed. Evidence: `target/IMPL-06/plugin-x-writer-stream-rules-runtime/evidence/P6-P6-4-X-WRITER-STREAM-RULES/`.
  Historical review note: Independent integrity, adversarial and integration reviews remain downstream; overall P6-4 criteria remain unchecked.

### 2026-12-01 — Independent X Reader and Writer integration

- [x] Integrated the X Reader, SDK, and provider bug fixes from `5d2290e` into the Phase 6 worktree alongside the new X Writer commands. Linked real Reader and Writer executables in the loopback-only API suite. All 231 tests passed and four live tests were skipped.
- [x] Reconciled the X package lockfile offline, removed the unused Writer binary dependency, and verified the feature-unification manifest requires no dependency updates.
- [ ] Disposition: OPEN — X writer integrity review and the remaining attachments and GraphQL contract coverage are still open. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### P6-P6-4-BUILTIN-CACHE-STORE progress (2026-12-01)

- [x] Drafted owner-rooted SQLite cache operations and synthetic tests in `crates/core/noko-memory`.
- [ ] Disposition: OPEN — Complete Swift-compatible revision encoding and Unicode key behavior, secure maintenance file lifecycle, legacy permissions, and comprehensive verification before acceptance. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] Disposition: historical blocker superseded by the 2026-12-01 Built-in application factory binding and P6C-07c owner-isolated stores. Historical entry: Connect the eight built-ins through the adapter using trusted owner context; adapter ownership is separate.
- Formal review and finalization remain downstream.

### 2026-12-01 — Independent X and cache follow-up verification

- [x] The revised X suite passed 233 tests under loopback-only isolation, with four live tests skipped. Verified the narrower X core dependency set using locked offline Clippy with zero warnings. Hakari reported no dependency edits.
- [x] The memory package passed all 23 locked offline tests, including SQLite cache transaction, reopen, scope and owner cases. Clippy exited successfully with Cargo unused-dependency warnings.
- [ ] Disposition: OPEN — Cache revision parity still needs broader reference vectors; owner-isolated store and catalog wiring are covered by P6C-07c. Historical note: Cache revision and maintenance parity and workflow adapter wiring remain open. Logs are in `target/IMPL-06/phase6-regression-audit/`. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### 2026-12-01 — P6-4 built-in cache workflow runtime

- [x] Added owner-bound cache workflow dispatch, bounded templates, scope checks and validated SQLite integration coverage. Locked offline adapter Nextest passed 65 tests; strict Clippy and selected-file formatting passed. Evidence: `target/IMPL-06/builtin-cache-workflow-runtime/evidence/P6-P6-4-BUILTIN-CACHE-RUNTIME/`.
- [ ] Disposition: OPEN — Runtime maintenance of reserved `x-gateway-` cache IDs remains blocked: `noko-memory::cache::CacheStore` rejects these IDs for all operations, including maintenance; a separately authorized core API is required. Overall P6-4 completion and independent reviews remain pending. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### P6-P6-4-BUILTIN-CACHE-PARITY progress (2026-12-01)

- [x] Added NFC matching for reopened cache keys, Foundation-compatible JSON revision encoding, whitespace validation and synthetic Unicode, golden revision and atomic conflict regressions.
- [x] Locked offline noko-memory tests passed 26; strict package Clippy and scoped formatting passed. Evidence: `target/IMPL-06/builtin-cache-store-parity/evidence/P6-P6-4-BUILTIN-CACHE-PARITY/`.
- [ ] Disposition: OPEN — Secure maintenance remains blocked: SQLite reopens the pathname independently of the checked descriptor, leaving a replacement race. Provide an approved inode-pinned SQLite opening mechanism or amend the safety design and scope, then complete and verify the lifecycle fix. Exact serialization parity remains subject to broader reference-vector verification. Adapter wiring and formal reviews are downstream. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### P6-P6-4-BUILTIN-CACHE-ADMITTED-MAINTENANCE progress (2026-12-01)

- [x] Denied the reserved `x-plugin-` namespace in core cache operations and workflow cache IDs/scopes; retained legacy denial. Focused locked offline memory and adapter tests passed 15 and 1 tests; scoped Clippy and formatting passed.
- [ ] Disposition: OPEN — Implement the approved IMPL-04A-DR-07 cache admission sequence, deterministic replacement and drift regressions, and maintenance-only reserved cache access with actual-adapter coverage. The earlier claim that a bespoke inode-bound VFS is required is superseded by the approved design. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] Disposition: historical checkpoint reconciled — Repeat final-source verification after completing this work. Independent review and finalization remain downstream. Evidence: `target/IMPL-06/builtin-cache-admitted-maintenance/evidence/P6-P6-4-BUILTIN-CACHE-ADMITTED-MAINTENANCE/`.

### 2026-12-01 — P6-4 trusted workflow launch options

- [x] Added an opt-in host policy keyed by validated workflow identity and pinned action, forwarding trusted roots, session and network to the confined launcher without changing caller scope ceiling or timeout. Legacy callers remain isolated.
- [x] Native launcher focused tests passed 10/10; strict locked offline Clippy, selected formatting and LOC checks passed. Synthetic tests exercise loopback, filesystem admission, workflow isolation, attribution and cancellation.
- [x] Disposition: historical checkpoint reconciled — The two historical aggregate cache failures are superseded by P6C-12b/nextest.log, which passed the full workspace; independent review is tracked under IMPL-09. Evidence: `target/IMPL-06/plugin-trusted-workflow-launch-options/evidence/P6-P6-4-TRUSTED-WORKFLOW-LAUNCH-OPTIONS/`.

### P6-P6-4-BUILTIN-MEMORY-RUNTIME progress (2026-12-01)

- [ ] Disposition: OPEN — Partial additive workflow record API drafted in `crates/core/noko-memory/src/store.rs` and `store/records.rs`; it remains unverified and requires bounded reads, legacy compatibility and exact search behavior. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [ ] Disposition: OPEN — Swift v1 search requires regular expressions; neither package declares a regex engine and their manifests are outside this item's authorized paths. Resume after the central owner supplies an approved compatible direct dependency; then implement the adapter, synthetic reopened SQLite and actual adapter tests, and required verification. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] Disposition: historical checkpoint reconciled — Independent review and finalization remain downstream. Evidence: `target/IMPL-06/builtin-memory-workflow-runtime/evidence/P6-P6-4-BUILTIN-MEMORY-RUNTIME/`.

### 2026-12-01 — Independent macOS cache and adapter verification

- [x] The Darwin handoff retains the owner coordination lock and pinned descriptors while using default SQLite locking. All 19 scoped cache tests and both workflow-cache integration tests passed. The tests cover contention and maintenance of the reserved runtime cache without exposing rows.
- [x] The locked offline adapter suite passed all 69 tests, including both previously failing cache tests and native launch policy regressions. Strict adapter and memory Clippy passed, with the existing memory unused-dependency warning. Evidence is under `target/IMPL-06/phase6-regression-audit/`.
- [x] Disposition: historical checkpoint reconciled — Independent review and final combined-tree verification remain open.

### P6-P6-4-CACHE-DARWIN-LOCK-HANDOFF progress (2026-12-01)

- [x] Retained the private root, coordination lock and pinned descriptors across the Darwin leaf-flock handoff; revalidated target identity and contents under normal SQLite writer locking. Linux retains the leaf flock. Updated Rule 5 with the verified platform boundary.
- [x] Added contention and locked drift regressions; existing reopen, legacy, foreign and reserved-maintenance coverage remains. Locked offline Nextest passed 24 memory and 2 adapter tests; scoped strict Clippy, formatting and LOC checks passed. Evidence: `target/IMPL-06/builtin-cache-darwin-lock-handoff/evidence/P6-P6-4-CACHE-DARWIN-LOCK-HANDOFF/`.
  Historical review note: Independent integrity, adversarial and integration review and overall P6-4 completion remain downstream.

### P6-P6-4-X-WRITER-ATTACHMENT-PREFLIGHT progress (2026-12-01)

- [x] Added confined descriptor-pinned bounded attachment preflight, hard-link duplicate rejection, input validation, OAuth2 and OAuth1 upload orchestration, status and alt-text stages, and post/DM media references. Synthetic loopback regressions cover provider stages, failure boundaries, authentication and final writes; no live requests were made.
- [x] Locked offline scoped serial tests passed 118 tests; strict scoped Clippy, selected-file formatting and file-size checks passed. Evidence: `target/IMPL-06/plugin-x-writer-attachment-preflight/evidence/P6-P6-4-X-WRITER-ATTACHMENT-PREFLIGHT/`.
  Historical review note: Independent integrity, adversarial and integration review and overall P6-4 completion remain downstream.

### 2026-12-01 — Independent write-intent verification

- [x] Repaired the tests to let the store create a private child directory with its documented mode. Both core write-intent cases and the workflow adapter case passed under the default umask. The tests exercise reopen, slot alternation, owner isolation, release, tampering, and unchanged literal data.

### P6-P6-4-CACHE-CLEAN-WAL-REOPEN progress (2026-12-01)

- [x] Disposition: superseded; CACHE-TI-02 remains open by the APFS production seed verification and Orphan sidecar and checked-open review below (`target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-ar01.log` and `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log`); any gaps are tracked separately. Historical entry: CACHE-TI-02 remains open: clean WAL reopen returns ForeignDatabase. A reserved WAL alone is unsafe because SQLite deletes by pathname on DELETE transition; a replacement can be removed. Establish an identity-safe transition and deterministic replacement coverage before enabling it.
- [x] Disposition: historical checkpoint reconciled — Historical WAL failures and combined Clippy blocker are superseded: clean_wal_cache_reopens_for_write_and_returns_to_delete and committed_nonempty_wal_cache_reopens_without_losing_rows passed in P6C-12b/nextest.log; P6C-12b/clippy.log passed. Evidence: `target/IMPL-06/builtin-cache-clean-wal-reopen/evidence/P6-P6-4-CACHE-CLEAN-WAL-REOPEN/`.
- [x] Disposition: historical checkpoint reconciled — Independent reviews and finalization remain downstream.

### P6-P6-4-BUILTIN-MEMORY-BOUNDED-SEARCH progress (2026-12-01)

- [x] Added owner-bound memory save/load/search/update, bounded compiled regex queries, safe templates and file references, legacy preservation, and reopened SQLite and linked workflow tests. Focused locked offline tests passed 4. The shared engine rejects the ICU grapheme pattern `\X`.
- [x] Disposition: historical checkpoint reconciled — Strict final Clippy blocker superseded by passing P6C-17/17b and P6C-12 clippy; independent review is deferred to IMPL-09 (ledger). Evidence: `target/IMPL-06/builtin-memory-bounded-search/evidence/P6-P6-4-BUILTIN-MEMORY-BOUNDED-SEARCH/`.

### P6-P6-4-BUILTIN-WRITE-INTENT progress (2026-12-01)

- [x] Added scoped two-slot write-intent store, host-bound workflow adapter, and synthetic contention, reopen, tampering, owner and release coverage. Focused locked offline tests passed 5.
- [ ] Disposition: OPEN — KV admission remains incomplete: existing per-operation path reopen and unbounded CAS read require an owner-scoped repair; the historical combined Clippy blocker is superseded by P6C-17/17b and P6C-12 clippy. Re-run final verification after repair. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] Disposition: historical checkpoint reconciled — Independent reviews and finalization remain downstream. Evidence: `target/IMPL-06/builtin-write-intent-runtime/evidence/P6-P6-4-BUILTIN-WRITE-INTENT/`.

### P6-P6-4-MEMORY-BOUNDED-SEARCH-VERIFY progress (2026-12-01)

- [x] Focused locked offline memory-record and built-in adapter fixtures passed 1 and 3 tests; strict scoped Clippy passed.
- [ ] Disposition: OPEN — Search work remains unbounded inside SQLite before LIMIT: the plan scans entries and sorts before returning rows. Repair requires `crates/core/noko-memory/src/store/records.rs`, outside this assignment's write paths. Re-run focused verification after scope is amended. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] Disposition: historical checkpoint reconciled — Trusted-root path binding requires review of symlink and replacement handling; fixture canonicalization does not establish that guarantee. Independent review and finalization remain downstream. Evidence: `target/IMPL-06/builtin-memory-bounded-search-verify/evidence/P6-P6-4-MEMORY-BOUNDED-SEARCH-VERIFY/`.

### P6-P6-4-CACHE-WAL-BOUND-TRANSITION progress (2026-12-01)

- [x] Disposition: superseded; CACHE-TI-02 remains blocked by the APFS production seed verification and Orphan sidecar and checked-open review below (`target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-ar01.log` and `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log`); any gaps are tracked separately. Historical entry: CACHE-TI-02 remains blocked: current clean and committed WAL reopen tests both fail with ForeignDatabase. SQLite creates or changes sidecars before the current pinned fingerprint check, and the bundled SQLite 3.54.1 PersistWal probe shows a swapped WAL growing from 5 to 4152 bytes during DELETE. Relaxing the check would permit mutation of a replacement.
- [ ] Disposition: OPEN — A reviewed, authorized SQLite boundary that binds sidecar open/create/write/delete to verified directory entries is needed before implementing the transition; ordinary reopen must remain free of ExclusiveRootAuthority. Re-run the focused and required regression gates after that boundary is available. Evidence: `target/IMPL-06/builtin-cache-wal-bound-transition/evidence/P6-P6-4-CACHE-WAL-BOUND-TRANSITION/`. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
  Historical review note: Independent integrity, adversarial and integration reviews and finalization remain downstream.

### P6-P6-4-WRITE-INTENT-VERIFY progress (2026-12-01)

- [x] Audited native no-expiry and selected-owner semantics, alternating slots, reopen, renderer and validated dispatch fixture. Focused locked offline memory and adapter tests each passed 2 tests; source hashes and logs are in `target/IMPL-06/builtin-write-intent-verify/evidence/P6-P6-4-WRITE-INTENT-VERIFY/`.
- [x] Disposition: historical checkpoint reconciled — KV admission remains blocked: write-intent uses unbounded reads and compare-exchange on a reopened pathname; bounded identity-safe KV operations require the owner of `crates/core/noko-memory/src/kvstore.rs`. Resume after that dependency is repaired or scope amended, then address renderer/context and fixture parity, cap regression, and rerun final-source gates. Independent reviews and finalization remain downstream.

### P6-P6-4-WRITE-INTENT-KV-ADMISSION progress (2026-12-01)

- [ ] Disposition: OPEN — Admission remains blocked on a reviewed SQLite boundary that binds sidecar open, creation, recovery and mutation to verified directory entries before SQLite can mutate. The existing cache transition investigation records this missing boundary; copying its post-open checks would not establish it. A durable host binding is also needed to retain root and leaf identity across dispatches. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [ ] Disposition: OPEN — Bounded read and compare-exchange, renderer and real-dispatch parity regressions, and final locked verification remain incomplete. Resume once the boundary is available and rerun all required checks. Evidence: `target/IMPL-06/builtin-write-intent-kv-admission/evidence/P6-P6-4-WRITE-INTENT-KV-ADMISSION/`. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### P6-P6-4-MEMORY-INDEXED-QUERY progress (2026-12-01)

- [x] Added transactional one-time rich-record lookup backfill and ordered workflow and workflow/node index plans. Legacy entries remain intact; indexed SQL plans and pre-index reopening are covered by focused tests. Locked offline memory tests passed 11 and strict memory Clippy passed.
- [x] Disposition: historical checkpoint reconciled — Trusted-root binding is not established: adapter storage reopens a pathname rather than using the runner's pinned root; production composition and a descriptor-bound SQLite boundary require their owners. Independent review and finalization remain downstream. Evidence: `target/IMPL-06/builtin-memory-indexed-query/evidence/P6-P6-4-MEMORY-INDEXED-QUERY/`.

### Phase 6 independent integration verification (2026-12-01)

- [x] Removed unused direct dependencies from the X writer crate, binary, and memory crate. Locked offline metadata and both Hakari checks passed. X writer strict Clippy passed without warnings. All 71 X writer tests passed against local mocks.
- [x] The cache lock subprocess now receives the fixture through its working directory. The architecture suite and both targeted cache admission tests passed (30 tests total).
- [x] Verified the indexed workflow and workflow/node search plans and four memory/adapter reopen tests. Added an SQL-side byte gate to write-intent KV reads and compare-and-exchange. Six targeted KV/write-intent tests and strict memory Clippy passed.
- [ ] Disposition: OPEN — Cache WAL recovery and descriptor-bound memory/write-intent storage remain open. Evidence is in `target/IMPL-06/phase6-regression-audit/`. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### Bounded memory materialization and cache trace (2026-12-01)

- [x] Ordered workflow and workflow/node candidate queries now return only IDs and octet lengths with the caller's row limit. Record payloads are loaded in the same transaction only after the byte checks, and the stored workflow, node, and timestamp must agree with the lookup entry. Six targeted memory and adapter tests passed, including oversized rows and a mismatched lookup owner. Strict memory Clippy and formatting passed.
- [x] Disposition: superseded; The memory/adapter aggregate passed 117 of 119 tests by the APFS production seed verification and Orphan sidecar and checked-open review below (`target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-ar01.log` and `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log`); any gaps are tracked separately. Historical entry: The memory/adapter aggregate passed 117 of 119 tests. Both failures are cache WAL reopen cases. A bundled SQLite VFS trace with synthetic data located the additional WAL open inside the DELETE-mode transition. FileControl PersistWal alone does not bind that open to the admitted descriptor. Riela is checking feasible descriptor-bound I/O designs. Evidence: `target/IMPL-06/phase6-regression-audit/`.

### Memory search formal model and host verification (2026-12-01)

- [x] Added `NokoSpec.Core.MemorySearch` to model the indexed-scope gate, exact row and byte charging, and the equality check against the authoritative record. The local SQLite tests independently cover the execution path. Full `lake build` passed 158 jobs.
- [x] Rechecked the plugin host, sandbox, and PublicWeb packages, including D22 tests. 161 passed and one opt-in test was skipped. A leak notice in the initial run did not recur in five isolated reruns or the subsequent aggregate run.
- [ ] Disposition: OPEN — The bundled-SQLite rollback-journal probe also confirms that the default filesystem interface can act on a substituted journal during open or deletion. Descriptor-bound feasibility is under review. Evidence: `target/IMPL-06/phase6-regression-audit/` and `target/IMPL-06/sqlite-pinned-io-feasibility/evidence/`. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### P6-P6-4-SQLITE-DESCRIPTOR-VFS feasibility progress (2026-12-01)

- [x] Bundled SQLite synthetic control converted WAL to DELETE and reopened with the row and application ID intact. Injected WAL xOpen and journal xDelete replacement produced SQLite errors while leaving replacements intact. Evidence: `target/IMPL-06/sqlite-descriptor-vfs-feasibility/evidence/P6-P6-4-SQLITE-DESCRIPTOR-VFS/`.
- [ ] Disposition: OPEN — Descriptor-bound I/O is not demonstrated: the scratch VFS checks pinned identities but delegates pathname operations, leaving a check/use race. A narrow audited boundary, actual descriptor-backed I/O, race-safe sidecar lifecycle, native locking and WAL recovery require further investigation and verification; no production change was made. Independent review remains downstream. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### P6-P6-4-X-ATTACHMENT-FINAL-REVIEW progress (2026-12-01)

- [x] Bounded adversarial review found no material defect in attachment descriptor ownership, preflight request boundaries, bearer/OAuth1 multipart, or DM polling. No Rust source was changed.
- [x] Locked offline four-package all-targets tests passed 123 top-level tests with identical scoped source digests before and after. Evidence: `target/IMPL-06/x-attachment-final-review/evidence/P6-P6-4-X-ATTACHMENT-FINAL-REVIEW/`.
- [x] Disposition: historical checkpoint reconciled — Workflow-level independent review and overall P6-4 completion remain downstream.

### P6-P6-4-SQLITE-RETAINED-DESCRIPTOR-PROBE progress (2026-12-01)

- [x] Bundled SQLite 3.54.1 scratch VFS exercised retained-descriptor WAL reads, writes and sync, clean and abrupt-stop committed WAL recovery, row and application ID, and observed DELETE mode. A direct journal callback smoke exercised descriptor read/write/truncate/sync.
- [x] Replacement after a WAL descriptor read left opaque bytes stable; the later sidecar open returned SQLITE_CANTOPEN. Sidecar deletion was deliberately refused; SQLite can still report DELETE mode, so this does not prove a safe transition.
- [ ] Disposition: OPEN — Production adoption remains unproven: identity-safe creation/deletion, main and SHM binding, locking, concurrency, durability and crash semantics require a separately reviewed boundary. Independent reviews remain downstream. Evidence: `target/IMPL-06/sqlite-retained-descriptor-probe/evidence/P6-P6-4-SQLITE-RETAINED-DESCRIPTOR-PROBE/`. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### SQLite retained sidecar probe and CLI smoke gates (2026-12-01)

- [x] The bundled SQLite retained-sidecar probe closed and reopened a clean WAL database with initially absent WAL and SHM, and one with an uncheckpointed committed WAL. Both retained their rows and application ID, converted to DELETE, and persisted another write. A substituted WAL stayed byte-for-byte intact. Logical deletion used truncate and sync on the retained descriptor. The synthetic crash comparison reopened with the old row set before the logical delete and the committed row set after it.
- [ ] Disposition: OPEN — This probe uses native pathname operations for the main database and shared-memory callbacks. It does not establish production root, main-file, or shared-memory admission, or persistent handling across all supported platforms. Evidence: `target/IMPL-06/phase6-regression-audit/sqlite-retained-logical-delete-probe/`. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] Marked Resend and Threads CLI smoke tests ignored by default and required exact provider opt-in for explicit selection. The loopback package tests passed eight and skipped both live checks. Explicit selection with cleared flags stopped both cases at their opt-in assertions. The full default loopback task passed 1,105 tests and skipped 34 live checks.

### Phase 6 SQLite lock interoperability and safe Rust registration (2026-12-01)

- [x] On macOS and Linux ARM64, the SQLite 3.54.1 descriptor-sidecar probe used exclusive locking, refused a competing process running the default VFS, converted the clean and abrupt WAL fixtures, and reopened both with committed rows. The clean case did not create SHM. Logs: `target/IMPL-06/phase6-regression-audit/sqlite-retained-logical-delete-probe/`.
- [x] A scratch crate with `unsafe_code = "forbid"` registered a VFS through the pinned `sqlite-plugin` 0.11.0 safe API and exercised it through bundled rusqlite 0.43.0. Building that dependency requires libclang. The scratch loader used Xcode's libclang and the product Rust dependency graph remains unchanged. Sources and logs: `target/IMPL-06/phase6-regression-audit/sqlite-safe-vfs-probe/`.
- [ ] Disposition: OPEN — The scratch Rust probe validates registration only. Verify full retained main/sidecar behavior, native byte-range lock compatibility, and failure cleanup before adopting a VFS. Riela's safe Rust interoperability run is in progress. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] X attachment adversarial review reported no material findings for the current implementation. Independent locked offline strict Clippy passed for the writer crate and binary. Riela integration review remains in progress.

### P6-P6-4-SQLITE-SAFE-RUST-VFS progress (2026-12-01)

- [x] Built a scratch safe Rust SQLite VFS using retained descriptors, safe nix POSIX byte-range exclusion, logical sidecar deletion, zero device characteristics, exclusive SQLite mode and rejected SHM callbacks. Locked offline independent behavioral verification passed both clean and abruptly terminated committed-WAL cases, including native writer exclusion and durable post-close writes. Direct sidecar delete replacement checks preserved synthetic bytes. Evidence: `target/IMPL-06/sqlite-safe-rust-vfs/evidence/P6-P6-4-SQLITE-SAFE-RUST-VFS/`.
- [ ] Disposition: OPEN — Production integration requires audited descriptor-rooted admission and durable sidecar creation, single-process lock/descriptor lifecycle enforcement, SQLite callback and error-policy review, crash durability and supported-platform verification. Replacement was tested directly at the delete callback, not injected during a SQLite-driven transition; general SQLite lock transitions and shared concurrency are not established. Independent reviews remain downstream. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### Phase 6 scoped dependency cleanup and cache integration dispatch (2026-12-01)

- [x] Removed 33 unused direct dependency declarations across nine Instagram, Resend, Threads and Webhooky manifests. Locked offline metadata, Hakari generation and dependency checks, 95 loopback tests, strict scoped Clippy, and all 28 architecture tests passed. Five live tests were skipped. Other unused-dependency warnings remain. Evidence: `target/IMPL-06/phase6-regression-audit/api-tier-unused-deps-*.log`.
- [ ] Disposition: OPEN — Dispatched cache admission integration using the safe Rust retained-descriptor prototype. Production verification must establish the connection and registrar lifetimes, rooted admission, crash behavior, and platform lock interoperability. Evidence: `target/IMPL-06/cache-descriptor-vfs-integration/`. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### P6-P6-4-CACHE-DESCRIPTOR-VFS-INTEGRATION progress (2026-12-01)

- [x] Disposition: superseded; CACHE-TI-02 remains open by the APFS production seed verification and Orphan sidecar and checked-open review below (`target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-ar01.log` and `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log`); any gaps are tracked separately. Historical entry: CACHE-TI-02 remains open. The current clean WAL regression fails with `ForeignDatabase`; no production VFS was integrated.
- [ ] Disposition: OPEN — `sqlite-plugin` 0.11.0 retains each registered VFS for process lifetime and exposes no unregister handle; per-open registration would leak. A single owned bridge and scoped leases remain to be implemented and verified, including SQLite-driven substitution, crash recovery, native contention, and post-close release. Evidence: `target/IMPL-06/cache-descriptor-vfs-integration/evidence/P6-P6-4-CACHE-DESCRIPTOR-VFS-INTEGRATION/`. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### Scoped SQLite registration verification (2026-12-01)

- [x] The safe Rust prototype now uses a single registration with an explicit descriptor lease. In one macOS process, eight alternating clean and abrupt WAL conversions reopened with the expected rows, and weak descriptor witnesses expired after every connection closed. Eight rejected opens also released the lease and writer lock. Native writers could run after each closure and could not enter during admission.
- [ ] Disposition: OPEN — Production cache wiring remains open. The prior attempt stopped on process-lifetime registration leakage. The follow-up uses the passing lease proof and must retain native locking, admission checks, crash behavior and cleanup. Evidence: `target/IMPL-06/phase6-regression-audit/sqlite-vfs-lease-proof/` and `target/IMPL-06/cache-bound-wal/`. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] Cross-built and ran the same Rust lease suite on an ARM64 Linux guest. All eight successful and eight rejected opens released their leases. Evidence: `target/IMPL-06/phase6-regression-audit/sqlite-vfs-lease-proof/linux-lease.log`.

### P6-P6-4-CACHE-BOUND-WAL progress (2026-12-01)

- [x] Read the scoped VFS lease proof and reproduced both original WAL failures on the current tree. Evidence: `target/IMPL-06/cache-bound-wal/evidence/P6-P6-4-CACHE-BOUND-WAL/current-wal.log`.
- [x] Disposition: superseded; Initial scoped descriptor bridge in `crates/core/noko-memory/src/ by the APFS production seed verification and Orphan sidecar and checked-open review below (`target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-ar01.log` and `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log`); any gaps are tracked separately. Historical entry: Initial scoped descriptor bridge in `crates/core/noko-memory/src/cache/bound_vfs.rs` is uncompiled and unwired. Production admission, durable rooted sidecars, runtime injection, duplicate-inode handling across all paths, behavioral tests, aggregate verification and dependency checks remain incomplete. Do not treat this bridge as production-ready.

### Production cache WAL integration verification (2026-12-01)

- [x] Wired the descriptor VFS into the existing WAL admission path with scoped file descriptors, a single SQLite bridge, and native POSIX exclusion reserved by admitted inode. Ordinary DELETE-format opens still use the existing admission route. Canonicalized the private replay directory to support no-follow SQLite opens on Darwin.
- [x] Both historical production WAL failures now pass. A new deterministic regression substitutes a WAL after locked revalidation and confirms that the operation fails while leaving the substitute and main file unchanged. The initial combined memory, adapter and architecture run passed all 147 tests. Strict memory Clippy, locked metadata, and both Hakari checks passed. Focused logs: `target/IMPL-06/phase6-regression-audit/cache-bound-wal-*.log`.
- [x] Added the Lean model `NokoSpec.Core.CacheBoundIO` for lease release, descriptor-bound deletion and modeled journal commit states. Full `lake build` passed 160 jobs.
- [ ] Disposition: OPEN — Production cross-platform verification, build tool setup, and independent cache review remain open. Review must specifically address same-process inode aliasing, races around sidecar creation, and crash behavior. Broader adapter Clippy was interrupted by an in-flight rerun receipt type error. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### P6-P6-4-CACHE-BOUND-WAL-REVIEW progress (2026-12-01)

- [ ] Disposition: OPEN — Review identified an unresolved same-process inode substitution race: closing a newly opened alias can release another active cache's POSIX locks. Reservation and all admission opens, including SQLite's internal pathname opens, need coordinated ownership and descriptor lifetime protection; deterministic process-lock and release regressions remain required. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [ ] Disposition: OPEN — Preserve non-mutating hot-journal rejection and verify native DELETE, WAL substitution, crash behavior and fair release on the final source. No production repair is claimed. Evidence: `target/IMPL-06/cache-bound-wal-review/evidence/P6-P6-4-CACHE-BOUND-WAL-REVIEW/`. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### Production cache Linux and build-tool verification (2026-12-01)

- [x] Cross-built the production `noko-memory` cache tests and ran both WAL regressions on an ARM64 Linux guest. Both passed. This run precedes the latest cache review edits. Evidence: `target/IMPL-06/phase6-regression-audit/cache-bound-wal-linux-nextest.log`.
- [x] Configured host bindgen to load libclang through its runtime loader. Both WAL cases passed through `mise run test` on macOS with `LIBCLANG_PATH` and `DYLD_LIBRARY_PATH` unset. The README records the libclang prerequisite. Evidence: `target/IMPL-06/phase6-regression-audit/cache-build-from-mise-task.log`.
- [x] Disposition: historical checkpoint reconciled — The descriptor quarantine review resumed: the following current-source regression passed, and P6C-12b/nextest.log passed the workspace. Remaining native-path guarantees are assessed separately.
- [x] Removed ambient environment reads from the cache quarantine subprocess fixture and release unidentified quarantined descriptors when the last reservation closes. Current locked memory and architecture rerun passed 77 tests, including the raced-alias and WAL replacement regressions, with no leaks reported. Evidence: `target/IMPL-06/phase6-regression-audit/cache-current-no-loader-env-recheck.log`.

### P6-P6-4-CACHE-BOUND-ROLLBACK progress (2026-12-01)

- [x] Routed existing DELETE and new cache operations through retained descriptors and the bound VFS; coordination opens use checked admission. Added synthetic retry and concurrent creation coverage.
- [x] Disposition: superseded; Safe recovery from interruption before the initial SQLite identit by the APFS production seed verification and Orphan sidecar and checked-open review below (`target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-ar01.log` and `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log`); any gaps are tracked separately. Historical entry: Safe recovery from interruption before the initial SQLite identity commit remains unresolved: the created empty file is subsequently rejected as foreign. Complete an ownership-safe publication or recovery mechanism and verify it before claiming completion. Independent review and finalization remain downstream. Evidence: `target/IMPL-06/cache-bound-rollback/evidence/P6-P6-4-CACHE-BOUND-ROLLBACK/`.

### P6-P6-4-CACHE-ATOMIC-SEED progress (2026-12-01)

- [x] Disposition: superseded; Atomic first publication is incomplete by the APFS production seed verification and Orphan sidecar and checked-open review below (`target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-ar01.log` and `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log`); any gaps are tracked separately. Historical entry: Atomic first publication is incomplete: the partial seed implementation passes 2 crash-boundary tests and 26 cache integration tests but has unresolved root and staging-entry replacement races. `Container::create` reopens the root before mkdir; `Root::rename_exclusive` resolves the staged source by name after identity verification. Obtain an approved descriptor-rooted creation and identity-bound publication primitive or an explicit owner-authority contract, then repair and verify before use.
- [x] Disposition: historical checkpoint reconciled — Historical seed Clippy and aggregate verification blockers are superseded by P6C-12b/clippy.log and nextest.log; subsequent publication evidence is recorded below. The abstract publication model passed Lean. Evidence: `target/IMPL-06/cache-atomic-first-publication/evidence/P6-P6-4-CACHE-ATOMIC-SEED/`. Independent reviews and finalization remain downstream.

### 2026-12-01 — Descriptor publication feasibility and D20 release inventory

- Native probes verified no-replace publication from retained descriptors. On macOS the clone used the opened source after its pathname was replaced and also worked after unlinking the original inode. Linux ARM64 published an unnamed temporary file as UID 501 through the retained descriptor and verified the published inode and original bytes. Both refused an existing destination. Production integration is pending. Evidence: `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/`.
- Locked Cargo workspace metadata resolved all 20 official manifests and 62 actions to 52 unique executable targets in the dual-mode release catalog, with 104 distinct workflow IDs. Each executable is outside the narrowed default build. All 34 architecture and release-unit tests passed. The formal workspace built all 160 jobs. Evidence: `official-plugin-validation/current-d20-workspace-inventory.tsv`, `phase6-current-architecture-release.log`, and `phase6-current-lean.log` in the same audit directory.

### P6-P6-4-CACHE-DESCRIPTOR-PUBLICATION progress (2026-12-01)

- [x] Disposition: superseded; Drafted Linux retained-root, anonymous-descriptor publication and by the APFS production seed verification and Orphan sidecar and checked-open review below (`target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-ar01.log` and `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log`); any gaps are tracked separately. Historical entry: Drafted Linux retained-root, anonymous-descriptor publication and in-memory SQLite seed serialization. Production integration remains incomplete and is not review-ready.
- [x] Disposition: superseded; Fresh macOS publication currently fails closed by the APFS production seed verification and Orphan sidecar and checked-open review below (`target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-ar01.log` and `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log`); any gaps are tracked separately. Historical entry: Fresh macOS publication currently fails closed: safe clone destination durability, temporary-source crash and substitution handling remain unresolved. Existing crash tests remain enabled. Linux source binding, no-overwrite, root custody, crash boundaries and cross-platform behavior require final verification.
- [x] Disposition: historical checkpoint reconciled — Historical scoped gates are superseded by P6C-12b/nextest.log, clippy.log, fmt.log, loc.log and formal.log; earlier evidence: `target/IMPL-06/cache-descriptor-seed-publication/evidence/P6-P6-4-CACHE-DESCRIPTOR-PUBLICATION/`. Independent review and finalization remain downstream.

### 2026-12-01 — Linux seed implementation and Darwin synchronization

- A locked build of the Linux descriptor-seed implementation passed 26 cache integration tests, 16 memory unit tests, and 11 filesystem unit tests in the ARM64 guest. Source fingerprints matched across the build and test run. These checks include interruption retry, no-overwrite, pinned-directory behavior and both WAL transitions. Evidence: `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-production-all-summaries.log`.
- Separate macOS probes verified that an owner-only, unlinked temporary source can be cloned from its retained descriptor on this APFS volume. The published clone accepted read-only file sync, retained-directory sync, and `F_FULLFSYNC`. This is primitive verification, and production macOS seed publication is in progress. Evidence: `darwin-tmpfile-seed-probe.log`, `darwin-clone-sync-probe.log`, and `darwin-seed-source-contract.md` in the same directory.

### P6-P6-4-CACHE-DARWIN-SEED progress (2026-12-01)

- [x] Disposition: superseded; Partial Darwin anonymous-source and clone implementation remains  by the APFS production seed verification and Orphan sidecar and checked-open review below (`target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-ar01.log` and `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log`); any gaps are tracked separately. Historical entry: Partial Darwin anonymous-source and clone implementation remains fail-closed before destination creation. `fclonefileat` supplies no clone descriptor or identity; post-publication name lookup cannot prove a substituted entry is the published clone. Establish an identity-bound durability method or approved design boundary before enabling it. The admission candidate uses checked-open quarantine and reports unsupported capability distinctly, but is not complete or review-ready.
- [x] Disposition: historical checkpoint reconciled — Fresh creation, foreign empty file preservation, crash boundaries, root replacement, concurrent destination integrity, macOS WAL, Linux ARM64, scoped host tests, strict Clippy, formatting, LOC and formal verification remain required on the completed source. Evidence and edit intentions: `target/IMPL-06/cache-darwin-descriptor-publication/evidence/P6-P6-4-CACHE-DARWIN-SEED/`. Independent reviews and finalization remain downstream.

### P6-P6-4-CACHE-APFS-SYNC progress (2026-12-01)

- [x] Enabled no-replace Darwin descriptor cloning from a vetted same-device anonymous scratch file; checked the destination bytes, metadata, root and name before and after durable synchronization, and retained its reservation and descriptor through ordinary admission. Linux publication remains in place.
- [x] Final host fsafe, memory and architecture Nextest passed 125 tests; scoped strict Clippy, formatting, LOC and full Lean build passed. Evidence and source digests: `target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/`.
- [ ] Disposition: OPEN — Deterministic injection precisely during sync and the handoff is not covered by the added tests; independent integrity and adversarial review and workflow finalization remain downstream. Linux final-source validation was not run. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### 2026-12-01 — APFS production seed verification

- The macOS production cache and fsafe implementation now publishes a prepared seed through descriptor-bound APFS cloning, verifies and synchronizes its read-only destination, then retains the admitted inode reservation through normal open. The scoped macOS suite passed 125 tests, including fresh creation, subprocess interruption, foreign seed rejection, and existing WAL/cache behavior. Evidence: `target/IMPL-06/cache-apfs-checked-sync/evidence/P6-P6-4-CACHE-APFS-SYNC/host-nextest-final.log`.
- The locked ARM64 Linux rerun of the integrated sources passed all 53 cache, memory and fsafe tests, with build and test source fingerprints agreeing. Hakari generation reported no diff. Evidence: `target/IMPL-06/phase6-regression-audit/cache-descriptor-publication/linux-apfs-change-all-summaries.log` and `final-apfs-hakari-diff.log`.

### P6-P6-4-CACHE-NONBLOCKING-LEAF progress (2026-12-01)

- [x] Forced nonblocking checked leaf opens and rejected nonregular entries before and after open, retaining reserved-inode descriptor quarantine and reservation behavior. Synthetic regular, FIFO and synchronized FIFO substitution tests were added.
- [x] Locked offline noko-memory package tests passed 61 tests; strict package Clippy, selected-file formatting, source diff review and per-crate LOC checks passed. Evidence: `target/IMPL-06/cache-nonblocking-leaf-admission/evidence/P6-P6-4-CACHE-NONBLOCKING-LEAF/`.
  Historical review note: Independent integrity, adversarial and integration reviews and workflow finalization remain downstream.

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

### 2026-12-01 — PublicWeb browser projection

- Connected authored browser and eligible auto fallback to a bounded rich projection from the guarded browser bridge. Text-only callers remain supported; metadata-only and raw requests remain on HTTP.
- Added synthetic authored adapter and browser protocol fixtures. Native confined Chromium and combined-tree integration remain downstream; this session uses locked offline host verification.

### 2026-12-01 — Trusted built-in host composition

- Added a per-validated-workflow adapter composition with explicit host-supplied state grants, clock, PublicWeb and discovery ports, credentials, and an unavailable terminus. The authorized runner fixture exercises data, KV and cache, authored configuration, identity and scope rejection, cancellation, local PublicWeb parsing and discovery provider denial without network access.
- Locked offline Rust 1.100 adapter check, strict all-targets Clippy, focused runner fixture and scoped formatting passed. Complete logs and exit statuses: `target/IMPL-06/builtin-composition-verification/final-{check,clippy,test,format}.{log,exit}`.
- Application factory wiring and remaining unimplemented built-ins remain open; this composition is constructible by a host through `WorkflowPluginAdapter`.

### 2026-12-01 — Canonical progress tracker

- Implemented the authorized `noko/progress-tracker` action with identity sweeps, decreasing counters, and round-robin scheduling. It validates opaque state, preserves literal identifiers, and applies the authored turn budget.
- Focused unit and authorized integration tests cover replay, limits, incompatible modes, and complete state chains using synthetic data. This is a pure scheduling action.

### 2026-12-01 — Built-in application factory binding

- Added owned per-workflow host and adapter bindings and a GraphQL execution factory decorator that retains the base external plugin ports and other routes. KV store admission is deferred to KV actions, so unrelated built-ins do not depend on the KV identifier.
- A synthetic `SqliteExecutionProvider` workflow runs data composition and scoped KV set/get in one launch. The fixture also checks scope and identity rejection, cancellation, unavailable built-ins, and external port preservation. Locked offline Rust 1.100 focused tests, adapter/GraphQL Clippy, check, and scoped formatting passed; logs: `target/p6-builtin-test.log`, `target/p6-composition-test.log`, `target/p6-builtin-clippy.log`, `target/p6-builtin-check.log`, `target/p6-builtin-fmt.log` (each exit 0). Remaining built-in implementations and broader Phase 6 integration remain open.

### Phase 6 built-in server composition (2026-12-01)

- Added a server-owned built-in host with workflow-keyed grants, owner-private root admission, injected capability ports, and helpers composing the SQLite provider and HTTP application. Focused server and host checks are recorded under `target/IMPL-06/builtin-production/`.
- Production catalog-backed route compilation, an actual server entrypoint, and a synthetic GraphQL workflow covering local and placed built-ins remain open. The composition currently requires a trusted base execution factory and host ports.

### 2026-12-01 — Collection checkpoint

- Implemented authored collection checkpoint actions with host-bound KV scopes, atomic revision checks, independent acquisition and processing state, and bounded metadata. Synthetic tests cover dispatch, replay, and reopening the store.
- Locked offline focused tests passed; scoped Clippy passed with `clippy::too_many_arguments` allowed for existing runner diagnostics. Complete verification logs: `target/collection-checkpoint/verification/{unit,builtin-kv,clippy}.log` (exit 0); the unmodified Clippy failure is in `target/collection-checkpoint/clippy.log` (exit 101). Remaining Phase 6 built-ins are outside this checkpoint slice.

### 2026-12-01 — Native host server composition

- Added a server-owned native host with explicitly supplied node policy, inventory and environment, retaining each binding's lifecycle and admission pool across launches. Direct and registry monitored payloads must match their resolved payload exactly before binding.
- Synthetic server and adapter tests cover default and concrete container admission, retained lifecycle and pool identity, fencing, cancellation, and selected runtime/image/runner. Direct payload mismatch is checked independently. Focused logs and exit statuses are under `target/IMPL-06/native-host-focused/`.
- The broader GraphQL native workflow fixture currently reports a persisted session as Running where it expects Failed; its `graphql.log` exits 101. Recovery behavior and broader integration remain open.

### 2026-12-01 — Snapshot scan

- Added authored `noko/snapshot-scan` over scoped retained SQLite snapshots. A scan returns label-sorted pages from one transaction, excluding expired labels; `pageSize` is 1–100, `maxPages` is 1–10, and a bounded payload and `hasMore` report constrain results. Pages are returned together, without a continuation token; callers can request enough pages to cover the retention limit.
- Locked offline focused memory and adapter check, regression tests, strict library Clippy, and touched-file formatting passed (exit 0); complete logs are under `target/phase6-snapshot-scan/`. Other Phase 6 catalog work remains open.

### Session: 2026-12-01 — snapshot rotation

- `noko/snapshot-rotate` accepts `storage` with the same authorization and defaults as snapshot scan and a required integer `keep` in 0–256. It atomically removes expired labels, then keeps at most `keep` live labels ordered by version descending, record ID descending, and binary label ascending. It returns `expired`, `removed`, and `retained` counts. Ordering is deterministic, not a wall-clock age claim: the existing history stores no creation timestamp for retained revisions.
- Only the selected memory/workflow/node/tag retention scope changes. Removed versions are pruned only when no scope pins them and they are not the latest version of their record; the current head is preserved. A missing store is an empty result, and more than 256 labels in a scope fails closed. No new snapshot or label is created.

### Session: 2026-12-01 — durable queue

- Implemented authored `noko/durable-queue` over admitted scoped memory with atomic FIFO enqueue, one durable claim, explicit acknowledgement, and bounded idempotency receipts. The contract and recovery requirements are recorded in `design-docs/specs/design-server-cli-bots-ask.md` §4.5. Exhausted receipt histories fail closed; claims do not expire automatically.
- Focused locked offline Rust 1.100 tests passed (3 tests); memory and adapter compilation, strict library Clippy, and scoped formatting passed. Complete logs and final exit statuses are in `target/phase6-durable-queue/{adapter-test-final,check,clippy-final,format}.{log,exit}` (exit 0). Other Phase 6 catalog work remains open.

### 2026-12-01 — D20 provider boundary repair

- Removed the adapter's Gmail and Instagram plugin-crate dependencies. Gmail manifest dispatch and its synthetic loopback reader-command subprocess fixture now live in the Gmail reader package; Instagram provider planning checks live in the Instagram reader package. Instagram provider validation occurs in the reader process before credential retrieval, after host argument projection.
- Locked offline Rust 1.100 architecture and focused Gmail/Instagram tests passed in `target/IMPL-06/phase6-regression-audit/boundary-focused.log` (exit 0). Broader Phase 6 integration remains open.

### 2026-12-01 — external API coverage audit

- The Lean workspace build passed, including `ExternalApiTestPolicy`. The proof covers the policy model. Rust transport coverage still needs to be verified for each production call path.
- [x] Default loopback wire tests exercise shared Google OAuth refresh, YouTube refresh, Document AI JWT exchange and Document AI revocation. All seven focused tests passed. See `target/oauth-wire-verification/`.
- [ ] Disposition: OPEN — Verify stored-token expiry selection and persistence through the shared provider and review the separate policy for live exchanges that issue credentials. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] Exercise production Exa discovery over synthetic loopback TLS. The 67 library tests passed, including request shape, response bounds, redirect refusal and cancellation. After removing the unused `noko-httpx` dependency from `noko-publicweb`, locked offline strict Clippy also passed for all package targets without warnings. See `target/exa-production-wire-verification/`.
- [x] Exercise production AI decisions and LiteLLM pricing through synthetic loopback HTTP. The decisions, pricing, generation and transcription suites passed 11 tests. See `target/phase6-ai-wire/verification-tests.log`.
- [ ] Disposition: OPEN — Add opt-in live AI pricing coverage and resolve the live-smoke contract for decisions, generation and transcription requests that use POST. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] Exercise index collection and redirect handling against a synthetic loopback server. One focused test passed, covering exact requests, traversal and response bounds, same-origin filtering, and deduplication. See `target/riela-index-audit-independent/test.log`.
- [ ] Disposition: OPEN — Exercise the production public transport through the index collection path. Firecrawl and ZenRows opt-in smokes currently check account metadata. A hosted scrape smoke still needs a synthetic destination permitted by the existing policy. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] Verify the production X media upload transport against synthetic loopback. The X write suite passed 38 tests, including multipart upload, both append routes, bounded responses and redirect refusal. Strict Clippy and workspace formatting passed. See `target/media-wire-verification/`.
- [x] Verify Calendar create, update and delete, Docs chunked upload, and Google service dispatch against synthetic loopback. The focused suites passed 22 tests. The service dispatch fixture constructs a request in the test. See `target/google-write-independent/`.
- [x] Verify confined loopback requests through the Gmail transport and Instagram subscription and writer entry points. The focused suites passed 39 tests and skipped one opt-in live test. Strict Clippy and formatting passed. The Instagram fixture checks provider-error redaction. See `target/riela-wire-verification/`.
- [ ] Disposition: OPEN — Exercise Gmail mutation error redaction through a production caller when one exists. The transport test verifies bounded status and body handoff with one dispatch. Cover the remaining Instagram operations separately. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [x] Exercise YouTube upload sessions and chunks, caption multipart, privacy and subscription requests through production builders and synthetic loopback. All 11 writer tests and strict Clippy passed. See `target/youtube-write-verification/`.
- [x] Exercise Threads create, publish and four token grants through the production HTTP client against loopback. All six writer tests and strict Clippy passed. Fixtures verify single dispatch, response limits and CLI error redaction. See `target/phase6-threads-wire-independent/`.
- [x] Exercise the production Notion mutation builder, authorized multipart upload and native download resolver against synthetic loopback. The focused suites passed 36 tests and skipped one live smoke. Strict Clippy passed. See `target/notion-wire-verification/`.
- [x] Exercise Meta POST and DELETE success and error statuses, response bounds, and validated next-page requests through production transport paths against synthetic loopback. Exercise all three TikTok CLI status updates through its production transport. See `target/IMPL-06/meta-wire-session/` and `target/meta-tiktok-wire-verification/`.
- [x] Exercise the Ads transport and representative Ads, AdSense, AdMob, and Search Console reads through production request and send paths against synthetic loopback. Fourteen tests passed and one live smoke was skipped. See `target/gmarketing-wire-verification/`.
- [x] Exercise the remaining Google Marketing read request variants against synthetic loopback. All ten reader tests and strict scoped Clippy passed. The live smoke was skipped (`target/p6-marketing-remaining-loopback.log`).
- [x] Verify the production Google Service writer request builder, Calendar disconnect and cancellation, and Docs upload response handling against synthetic loopback. Results are recorded in `impl-plans/active/external-api-test-policy.md`.
- [x] Verify TikTok CLI campaign pagination and rejection of inconsistent provider totals against synthetic loopback. Evidence is `target/p6-tiktok-reader-pagination.log`.
- [x] Verify Meta GET, POST and DELETE pinned-origin construction with synthetic loopback transport. Evidence is `target/p6-meta-pinned-origin.log`.
- [x] Verify Notion resolver orchestration through the reader command handlers. All seven tests passed in the loopback-only runner, including authenticated pagination and image/file download without passing the Notion credential to the signed-file server. See `target/p6-notion-cli-offline-verification.log`.
- [x] Verify YouTube status and body redaction through production CLI dispatch for subscription insert/delete, video privacy, and caption upload. The independent loopback run passed 30 tests and skipped the live smoke (`target/p6-youtube-dispatch-policy-nextest.log`). The CLI write commands use direct access tokens with an explicit write scope. Video upload dispatch and stored-token refresh remain open.
- [x] Verify the built Notion reader command's argument validation, reader-tier denial, workflow-event failure, and authenticated GraphQL serving on loopback. The loopback task passed nine reader tests (`target/p6-notion-reader-entry.log`).
- [ ] Disposition: OPEN — Verify Notion's outbound provider I/O from the built process. Keep real-provider smoke requests separately opt-in and use dedicated test data. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- [ ] Disposition: OPEN — Verify the real Gmail reader executable against the synthetic local API on Linux and macOS, including unsuccessful status and response bounds. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).
- 2026-12-01 focused continuation: the existing authored subprocess fixture failed in the macOS loopback-only runner because its Unix socket is outside the runner-owned temporary directory; nested sandbox execution is also denied on this host. A separate test subprocess invokes the production reader command helper with synthetic credentials and a loopback-only test transport for unsuccessful status and oversized-response error propagation. This is not the installed CLI or the production HTTP body-limit implementation; both remain to be verified, including Linux. Evidence: `target/gmail-command-subprocess-coverage/`.
- The audited paths and existing evidence are listed in the final event under `target/IMPL-06/phase6-regression-audit/d20-external-api-test-coverage-opus-42106ec/`. The independent architecture rerun passed all 28 tests after removing the prohibited dependencies. See `target/IMPL-06/phase6-regression-audit/archtest-boundary-recheck.log`.

### Authored cache exchange (2026-12-01)

- Implemented `noko/cache-exchange` as one owner-rooted cache transaction. The actor is the validated workflow; the default scope is its workflow ID and other scopes require host grants. `cacheId` and `key` select the entry. `expectedRevision` is required: null requires no live entry; a 64-character cache revision requires a live matching entry. `fetchedAt` and `payload` define the replacement. Each successful exchange issues a distinct revision using the durable cache sequence in the same transaction. An expired entry is absent. Existing TTL, capacity, protection, admission, and isolation rules apply.
- Output is `{ "revision": ... }` and `maxOutputBytes` is checked before commit. A stale retry fails without mutation; callers can read the current value before retrying. Exchange revisions occupy a reserved 64-character lowercase hexadecimal namespace, distinct from newly written ordinary content-derived revisions. The sequence survives deletion, expiry, replacement and reopening; exhaustion fails closed. Even an identical successful replacement issues a new revision, so retrying with the old revision conflicts. Legacy entries remain readable.
- [x] Authored dispatch exercises conflict, isolated scopes, output-limit rollback and reopened persistence. Regression coverage also checks stale revisions after identical replacement, ordinary puts, deletion and expiry, plus concurrent exchanges across separate SQLite handles and reopening. Targeted verification logs are under `target/cache-exchange-cas-revisions-evidence/`.
- [ ] Disposition: OPEN — Cross-process concurrent exchange and crash interruption are not separately tested by this slice; the operation uses the existing admitted SQLite transaction and its established durability boundary. Broader cache catalog and independent review remain open. Proposed IMPL-11 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

### Session: 2026-12-01 — authored Work handover request

- Added a scheduler-bound handover request executor for claimed Work runs. The host binds workflow evidence, owner, claim generation, placement, active lease and fence; authored inputs cannot select the Work task or supply credentials. Ordinary catalog execution receives no such binding.
- Contract assumption: the v1 envelope follows the upstream handover-request addon: resolved input overrides configuration for `reason`, `question`, `presence`, `progressNote`, and required `resumeStepId`. Only `userInputRequired` and `userPresenceRequired` are accepted. The Work boundary requires the requested resume step to equal the actual drained step and retains existing continuation validation. Pending requests retain their original durable content on replay.
- Residual: the plugin request API does not expose the current step ID, so the upstream output's `stepId` is unavailable. Authored immediate delivery is not part of this envelope. Production takeover dispatch must be verified independently; support depends on the existing claimed continuation admission path.

### Session: 2026-12-01 — Web Collect host provisioning

- `catalog_execution_factory` resolves Web Collect through `official_web_collect_action` using the host-owned stores and admission policy when the selected workflow declares it, replacing competing caller-supplied Web Collect actions. The host registers the approved Web plugin and provides a matching host-owned `selectors` entry and `BuiltinPorts.grants` key for the selected catalog origin and workflow ID. Manifest dispatch rechecks the admitted version, digest, binding and pinned executable. The composed regression uses the repository Web manifest, a synthetic process and bounded index compact-state input; altered origin, competing grant and altered digest are rejected. The macOS focused test passed with exit 0 in `target/web-provisioning-agent.log`.
- Phase 7 must wire approved package registration, selector and grants into the actual deployment configuration, provision the executable and lifecycle, and verify the deployed path. This regression does not establish deployed package provenance or make real provider calls.

### Session: 2026-12-01 — handover step provenance

- The trusted plugin dispatch context now carries the validated workflow and resolved step ID to the claimed Work handover adapter. Existing executors retain their workflow-level fallback; authored input cannot select the output step ID.
- The configured host catalog test verifies the authored output against a forged input step ID, and the stale binding test preserves denial. Complete passing logs: `target/phase6-handover-step-provenance-verification/catalog.log` and `target/phase6-handover-step-provenance-verification/stale-final.log`.
- [x] Wire a host-owned takeover reservation bridge into Work ingress and verify the configured production successor through SQLite reopen (completed in the catalog takeover ingress session below).
- Authored immediate delivery remains outside the upstream user-input and user-presence contract.

### Session: 2026-12-01 — catalog takeover ingress

- Added a host-bound local takeover enqueue with exact reservation, placement, predecessor and credential checks. The remote GraphQL takeover response remains unchanged. Queue loss permits an exact retry while the trusted host retains the credential in zeroizing custody; durable session admission fences competing deliveries.
- The full catalog server lifecycle test passed through authored handover, suspension, SQLite reopen, GraphQL answer and takeover, queue-loss retry, competing ingresses and continuation without replay. See `target/riela-catalog-bridge-verification/catalog-handover-server-final.log`.
- The bridge does not provide durable credential storage or automatic recovery after an admitted execution is interrupted. Existing continuation restrictions, including nonempty unclassified state and authored immediate delivery, remain outside this change.

### 2026-12-01 — Persona memory capability groundwork (incomplete)

- Added a fail-closed, explicitly host-bound persona memory adapter using the existing memory snapshot CAS and durable bounded replay receipts. Synthetic authored dispatch covers same-scope read/write, replay conflicts, isolation, missing and wrong grants, and reopening. Normal authored dispatch also requires the exact action ID in the caller ceiling, independently for reads and writes. The production server supplies no persona grant: bot ownership and per-caller persona authority are not yet available at this boundary. Production D20 persona memory remains incomplete until those trusted grants are wired and tested end to end.
- Strict differences from upstream Riela: scope is selected by the trusted host and confined to the workflow; payload and authored config cannot choose the bot, scope, root, or attachment paths. Entries and receipts share a bounded snapshot, so record IDs, per-entry timestamps, attachments, handoff routing, and the full upstream output projection are not implemented. Limits are enforced and writes reject conflicting replay keys; state capacity fails closed instead of evicting receipts. Router and reply remain follow-up work.

### Session: 2026-12-01 — Home Assistant catalog execution

- Added workflow-bound host grants for the origin, credential, entities, services and config access. Authored read (`state`, `states`, `config`) and service-write requests use bounded, redirect-refusing HTTP and reject ungranted or indirect targets. An uncertain write is reported as a failure; plugin dispatch makes no automatic retry.
- Synthetic loopback catalog coverage exercises authenticated reads and writes, denied actions and targets, filtering, redaction, redirect refusal and a lost write response with one observed request. The final independent focused test passed (exit 0): `target/riela-home-assistant/independent-rerun.log`. No real device or provider is contacted.
- Deployment must explicitly inject the approved host grant. A later live smoke, if needed, remains separately opt-in and read-only.

### 2026-12-01 — Persona memory host authority (in progress)

- The catalog host accepts an explicitly provisioned owner, bot, memory and exact scope, bound only when the authenticated GraphQL execution owner and selected catalog origin match. Ordinary launch rejects caller-supplied bot IDs; unauthenticated driver construction and Work do not receive persona authority. Resume and rerun rebind against the authenticated owner. Authored inputs cannot select the grant.
- Phase 7 must supply the persisted bot lookup, ownership and lifecycle checks, and the production CLI must provision this authority from that provider. These fields are not yet available from the CLI or the current Work execution path. Router, reply and the additional upstream memory projection fields listed in the groundwork entry remain outstanding. The resolved catalog and authenticated sequential GraphQL provider test executes write and read, verifies wrong owner and origin, forged bot/scope input, valid alternate bot/scope isolation, and a fresh SQLite and host reopen. The focused integration test passed with exit 0: `target/persona-host-verification/integration-final.log`.

### 2026-12-01 — Chat persona router capability

- Added an inbound-only, host-bound router capability for authored catalog dispatch. Its grant binds the workflow and operation to a trusted caller, event scope and catalog-selected personas; authored identities cannot grant authority. Provider replies and outbound delivery remain outside this capability.
- Phase 7 must supply and authenticate the event-provider context and construct a fresh router grant for each invocation, with catalog-selected persona grants scoped to that event and caller. The existing production host has no such provider and therefore remains fail-closed. The separate Chat Reply Worker and delivery integration remain future work.

### 2026-12-01 — Host-only inbound persona routing (in progress)

- Added a typed host-only event launch entry point and invocation-specific router binding. The authenticated execution owner, catalog origin and workflow, host caller/tenant/scope policy, granted personas, receipt and generated operation are checked or bound without reading authority from workflow inputs. A single driver consumes its event once; a bounded in-process receipt set rejects reuse while that host remains alive. Media and persona-memory composition remain in the existing host.
- The sequential resolved catalog test covers a beta match, an independently allowed alpha match, a missing event, forged caller, tenant, scope, origin and persona, and receipt reuse. Focused test exit 0: `target/persona-router-host-test.log`. Offline locked server/GraphQL cargo check exit 0: `target/persona-router-host-check.log`. Strict scoped Clippy exit 101: `target/persona-router-host-clippy.log`, blocked by three existing `collapsible_if` warnings in `noko-adapter/src/workflow_plugin/persona_memory.rs`.
- Historical status (superseded by the durable inbound receipts session below): replay protection was process-local and Chat Reply Worker was not yet implemented. Actual connector configuration, caller/tenant authentication and catalog persona provisioning remain Phase 7 follow-ups. No real chat provider, credentials or network were used.
- Independent final focused test passed (1 test, exit 0): `target/persona-router-independent-test-final.log`. Strict scoped Clippy reproduced the three persona-memory warnings (exit 101): `target/persona-router-independent-clippy.log`; with only `clippy::collapsible_if` allowed, scoped Clippy passed (exit 0): `target/persona-router-independent-clippy-filtered.log`.

### Session: 2026-12-01 — host-bound Chat Reply Worker
- Added an event-specific reply grant and injectable outbound port. The host checks the authenticated owner, tenant, scope, catalog origin, workflow, receipt, destination and capability before dispatch; an atomic claim prevents a second attempt, including after an uncertain effect. Connector failures are redacted. The synthetic catalog tests exercise delivery, forged event fields, receipt replay and uncertain delivery without external providers.
- Riela compatibility is intentionally limited: `textTemplate` and empty-text fallback are supported, with `inbox.latest.output.payload` binding and boolean routing flags. Authored reply identity/target selection, `replyAsTemplate`, thread/visibility settings, forwarded application payload and step ID remain unsupported; they must not become authority. The text limit is 4096 bytes. A fresh exact grant is required per event.
- Historical status (superseded by the durable inbound receipts session below): admission was process-local. Phase 7 must provide authenticated event ingress, exact grant provisioning, and a credential-owning connector with provider-specific destination mapping and idempotency/reconciliation. No real provider was contacted.
- Focused test command exited 101 in `target/chat-reply-implementation-test.log` due to concurrent media compilation errors, so the new tests require a clean rerun. Earlier check exited 101 in `target/chat-reply-implementation-check.log` due to concurrent media visibility. Strict Clippy remains pending.
- Independent locked offline focused nextest and strict scoped Clippy both exited 101 before executing reply tests because concurrent media code fails to convert `AdapterError` to `ExecutionRejection`. Complete logs and exit statuses: `target/chat-reply-verification/test.log`, `target/chat-reply-verification/test.exit`, `target/chat-reply-verification/clippy.log`, and `target/chat-reply-verification/clippy.exit`. All seven touched Rust files measured under 1000 lines (largest 951).

### Session: 2026-12-01 — local Array Gather binding

- Bound Array Gather to the runner-selected local fanout source through plugin dispatch. SQLite checks the pinned wave, destination, terminal receipt digests and atomic delivery before returning ordered branches.
- A synthetic two-branch Runner test reopens SQLite without replay and dispatches Gather through the owned workflow plugin adapter. It checks ordered output, missing or forged provenance, and failed-child publication rejection. External and nested fanout, mixed outcomes and interrupted child-attempt recovery remain unsupported. Full GraphQL catalog routing and retry after an intervening execution remain to be verified.
- The Riela run reached its time limit. An independent locked offline run passed both retained `array_gather_runner` tests. The separate Phase 6 HTTP integration suite passed all ten tests. Logs are `target/array-gather-binding/independent-runner.log` and `target/p6-current-phase6-domains-http-retry.log`.

### Session: 2026-12-01 — Git finalization foundation (Slice B)

- Rehomed the shared Git execution foundation to `crates/core/noko-gitexec`, preserving the architecture rules. Repository discovery uses bounded, confined commands through a caller-supplied custody port; discovery and filesystem identities are revalidated before constructing operations. The private store supplies a verified empty-hooks handle, whose identity and emptiness are rechecked. The caller must enforce process deadlines and shutdown and retain exclusive control of the store throughout child execution.
- The focused synthetic tests and strict crate Clippy passed; see `target/d20-child-final-test.log` and `target/d20-child-clippy.log` (exit 0). The remaining Git finalization slices and production host integration are not implemented by this foundation.
- Independent locked offline verification passed all eight Git foundation tests and both package revision tests. Strict all-target crate Clippy passed. The workspace architecture suite passed all 28 checks after the separate Apple smoke opt-in fix. Logs are under `target/d20-independent-verification/` and `target/p6-current-archtest-smoke-gate.log`.
- Independent locked offline verification: Git foundation tests passed 8/8 and strict all-targets Clippy passed (exit 0); package revision tests passed 2/2 (exit 0). Architecture gate exited 100 with 25 passed and 3 failed solely on the separately owned Apple `EnvIsolation` violation; no Git foundation dependency violations remained. Complete logs and exit files are under `target/d20-independent-verification/`.

### Session: 2026-12-01 — GraphQL durable regression fixtures

- Updated the focused GraphQL fixtures to exercise proof-aware unverified teardown, registered direct-driver recovery, and no-timeout rerun admission. Nonterminal rerun sources remain rejected without proof of quiescence.
- Locked offline nextest passed all 7 tests in `execution_overrides` and `execution_rerun`; strict scoped Clippy passed. Complete logs and exit statuses: `target/p6-graphql-durable-regression/final-nextest.log`, `final-nextest.exit`, `final-clippy.log`, and `final-clippy.exit` (exit 0). The broader earlier run reported four media custody failures and one persona host failure outside this scope.

### Session: 2026-12-01 — runner split for Git disposition wiring

- Moved dispatch fixtures and the driver contract into separate modules while retaining public paths and behavior. The runner suite passed 87/87, and all 28 architecture checks and 162 Lean build jobs passed independently. Evidence is `target/p6-runner-module-split-retry.log`, `target/p6-post-runner-split-arch.log`, and `target/p6-post-runner-split-lean.log`. All-target runner Clippy remains pending the concurrent SQLite lineage lint fix.

### Session: 2026-12-01 — SDK text workers

- The production catalog now dispatches Codex, Claude, and Gemini through host-granted, origin-bound HTTP transports. Eight independent synthetic tests passed, including the catalog dispatch case. Evidence is `target/p6-sdk-catalog-independent.log`. The separate Cursor route rejects dispatch while its provider contract is reviewed. No live provider requests were made.

### Cursor ACP contract

- Owner decision on 2026-12-01. Noko communicates with the local Cursor agent through ACP. OpenCode is deferred. The host provisions fixed executables, working directory, private session state, permission policy and limits. The Cursor worker projects bounded ACP text through the existing SDK-worker result.
- Use the existing ACP and process custody primitives for initialization, session establishment, prompt, updates, permission handling, cancellation and shutdown. Direct API-key integrations use native Noko clients based on existing HTTP transports.
- See [the ACP and provider implementation plan](p6-acp-agents-typed-providers.md) for Cursor and Jev work and verification requirements.

### 2026-12-01 — D20 workflow operations slices

Reference: `/Users/taco/.claude/plans/own-the-assigned-focused-modular-pine-of-86041d39-ba90-41d0-bb0b-bc4633caaae9.md`, WO-0 through WO-5. Historical WO-0 through WO-5 status follows; the P6C-07c catalog tests supersede the earlier disabled-route statements for the delivered slices.

- [x] Disposition: delivered; catalog_and_durable_authority_require_exact_current_invocation and WO-1–4 synthetic runner tests, target/IMPL-06/p6-closeout/P6C-07c/server-nextest.log — WO-0: Host-provisioned owner/workflow/origin/revision grant and fail-closed executor, exact caller ceiling and recursion checks, distributed denial, synthetic authorization tests. Defer runner identity forwarding if it overlaps the active Git worker. Expose a pinned registry read only if required.
- [x] Disposition: delivered; `catalog_and_durable_authority_require_exact_current_invocation`, `target/IMPL-06/p6-closeout/P6C-07c/server-nextest.log` — WO-1: Read-only improvement context from pinned definition and bounded same-origin terminal history.
- [x] Disposition: delivered; `sequential_runner_persists_the_provenance_used_by_apply` and `receipt_apply_and_replay_check_persisted_provenance`, `target/IMPL-06/p6-closeout/P6C-07c/server-nextest.log` — WO-2: Validate improvement patches and apply through origin-bound revision CAS with recursion guard.
- [x] Disposition: delivered; `catalog_runner_create_and_denial_matrix` and `create_catalog_native_and_authority_denial`, `target/IMPL-06/p6-closeout/P6C-07c/server-nextest.log` — WO-3: Policy-bound workflow creation, pinned admission and bounded nested execution.
- [x] Disposition: delivered; `pinned_catalog_and_running_attempt_reach_synthetic_container`, `target/IMPL-06/p6-closeout/P6C-07c/server-nextest.log` — WO-4: Confined private workflow host and guest execution, separately implemented and verified.
- [ ] Disposition: OPEN — WO-5: Catalog parity and grant contract documentation after the above slices. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

WO-0 progress: Added a host-provisioned grant and default-deny server executor, empty child authority, and distributed-worker denial for all four canonical operations. Synthetic authorization tests and scoped strict Clippy passed. The operation handlers remain disabled. Runner identity forwarding is deferred to avoid the active Git worker's dispatch changes; binding that identity to persisted owner/workflow admission is also required before enabling handlers. No pinned registry read was needed for this foundation.

WO-1 progress: The read-only context handler now uses the host-provisioned owner and origin, validates the current execution against its persisted admission, and resolves bounded terminal history from SQLite. The catalog test exercises the actual runner dispatch and rejects a forged or nested invocation. The Riela run timed out, but independent locked offline Nextest passed all nine selected WorkflowOps tests and all 32 SQLite history tests (`target/d20-context-check/independent-nextest.log`, `independent-store-nextest.log`). Formatting passed for the new context and history files. Strict lint needs a rerun after the in-progress server module and lockfile updates settle. The wider catalog gate remains pending.

WO-2 progress: Added a host-only workflow patch handler with validation before origin-bound revision CAS, protected improvement nodes, and deterministic replay. A synthetic temporary registry test covers application, replay, conflicting edits and rejection paths. Locked offline focused nextest and strict library Clippy passed (exit 0); complete logs and exit statuses are under `target/wo2-independent/`. Dispatch remains disabled: the host must supply a sealed admission-backed document and persisted runtime authority, and resolve upstream outputs before the handler can be connected.

The complete distributed suite passed all 75 tests. Nextest flagged one test as leaky on the first run without identifying it, and four diagnostic reruns passed without a leak designation. Evidence is `target/p6-distributed-policy-latest.log`, `target/p6-distributed-policy-leak-diagnostic.log`, and `target/p6-distributed-leak-repeat-{1,2,3}.log`.

### Session: 2026-12-01 — D20 Git commit backend

- Added Git-managed exact-old ref transactions with HEAD verification, bounded tokened reflog evidence, Git-locked index synchronization, and durable dispatch and reconciliation. Synthetic tests cover transaction framing, replay, index and branch conflicts, store binding and lock preservation. The host must enforce one finalization store per repository common directory and the documented repository ownership contract; catalog wiring remains separate.
- Independent scoped locked offline tests, strict all-target Clippy and formatting passed (exit 0); complete logs and exit statuses are in `target/d20-git-independent/`. Ref and index publication remain separate Git lock scopes; expired reflog evidence and untrusted symbolic-ref changes fail closed. No real Git repository was mutated.
- The combined Git backend, Runner, and SQLite suite passed all 207 selected tests. The new core Git crate is included in default-member checks, with plugin crates still outside that default set. Evidence is `target/p6-git-runner-store-latest.log`.
- Git recovery now re-enters the same staged execution after reopen and authorizes replacements from the recorded lineage. Synthetic tests verify wrong owner, forged data, unresolved execution and private token handling. The scoped suite passed 210 tests, and the independent architecture rerun passed all 28 checks. Evidence is `target/IMPL-06/d20-git-lineage-s3/verification-nextest.log` and `target/p6-docs-upload-and-archtest.log`.
- The push and branch-publish transport now uses durable local intent and replay records around leased remote operations. An independent run passed all 25 Git crate tests. Synthetic remotes cover reopen after uncertainty, grant drift, a missing branch, an already-current remote, and branch creation. The production process adapter and catalog wiring remain open. Evidence is `target/p6-gitexec-durable-retained.log`.

### Session: 2026-12-01 — D20 commit catalog foundation (partial)

- Added v2 commit journal binding for workflow, step, route and chain, preserving the journal lookup key so legacy records fail closed. Added private journal identifiers to the backend result and disabled system/global configuration for non-transport Git commands.
- Added an optional owned adapter commit port with exact target, ceiling, reservation and execution-context checks. The production host leaves the port unprovisioned, so the Git commit catalog route remains unavailable.
- Still required: host-provisioned owner/workflow/origin/repository grant and versioned identity policy; unique cross-host store ownership per common directory; confined synchronous-to-asynchronous process custody with verified shutdown; local-config include restrictions; backend-to-private-receipt mapping; synthetic full catalog and production runner tests. Push, publish and restart remain out of scope.

### Session: 2026-12-01 — Git process custody bridge (in progress)

- Added a bounded blocking-operation bridge to the admitted async process supervisor, with explicit environment isolation, deadline cancellation, sticky callback failure, and store-lock retention on unverified shutdown. Added a cancellable store-lock acquisition path for custody-aware finalization; the existing finalizer retains its original locking behavior.
- Locked offline scoped tests passed: three bridge tests and one store-lock test (exit 0; `target/d20-bridge-test-rerun.log` and `target/d20-bridge-git-test-final.log`). Strict scoped Clippy failed (exit 101; `target/d20-bridge-clippy.log`) on three diagnostics in `transport_process.rs`; a diagnostic run allowing those lint categories passed (exit 0; `target/d20-bridge-clippy-diagnostic.log`). Two earlier bridge runs hung and were interrupted. Repository ownership, host grants, routing, receipt mapping, and local Git configuration restrictions remain separate follow-up work; no command adapter was rerouted.
- The bridge now owns its process runtime outside the caller runtime. Three bounded runs each passed all five bridge tests, and strict scoped Clippy passed (`target/git-bridge-independent-verification/`). An independent Git crate run passed all 30 tests, including the typed owner/origin/workflow/repository/common-directory grant candidate (`target/p6-git-process-final-nextest.log`). The candidate still requires a protected shared store, configuration confinement, and production catalog wiring before it can authorize execution.

### Session: 2026-12-01 — D20 WO-3 host-only handler

- Added a host-only generated workflow handler and claimed nested launcher with bounded validation, exclusive registration, revision-bound replay, pinned admission, timeout fencing, and synthetic SQLite/registry coverage. Production dispatch remains disabled pending admission-backed host wiring; the host must supply a cancellation-safe driver with no workflow-operation authority and a shared launch lock.
- Focused locked offline test passed (1 test) and scoped strict Clippy passed, exit 0. Complete logs and exit statuses: `target/wo3-independent/test.log`, `test.exit`, `clippy.log`, and `clippy.exit`.

### Session: 2026-12-01 — WO-3 admission boundary (partial)

- Reused the owned pinned root admission and exact running step check for create dispatch, introduced a host-only resource port that remains unprovisioned by default, and removed the nested launcher's owner-and-step-only fallback. The existing bounded child handler retains its policy, registration, claim and cancellation checks.
- Locked offline server workflow-operations tests passed (12 tests), as did scoped strict library Clippy and local formatting; complete logs and exit statuses are under `target/wo3-admission/`. Synthetic handler tests cover wrong parent, forged execution, wrong backend and zero depth. The absent-port dispatch denies by default.
- A catalog-loaded parent and actual runner dispatch now exercise a synthetic provisioned port: success and exact unauthorized denials for wrong parent, forged step, stale source, zero depth, and wrong backend. Denials leave no generated workflow; the focused test passed (exit 0; `target/wo3-admission/runner-final.log` and `.exit`).
- Remaining: provision a cancellation-safe confined production child driver without workflow-operation authority; WO-3 remains incomplete.

### Session: 2026-12-01 — WO-2 apply authority assessment

- Protected context-provided excluded node IDs in the host-only apply handler and added a synthetic registry regression. Production apply dispatch remains disabled.
- The runner now forwards its authenticated execution identity and matching operation ID to the exact context, apply, and create built-ins. It withholds the identity from unrelated built-ins and manifest actions. Both focused runner tests, strict scoped Clippy and formatting passed (`target/phase6-runner-identity-verification/`).
- Remaining for apply: provision the origin-bound registry service and preflight validation policy, verify the current pinned step and resolve accepted upstream outputs, retain replay evidence across CAS, and verify catalog dispatch and denials.

### Session: 2026-12-01 — Git common-directory state root

- Added a private daemon state root that deterministically selects and binds a journal/custody store to the verified common-directory path and filesystem identity. Linked worktrees share its store and lock; distinct common directories do not. The production commit backend rejects unbound stores and rechecks the binding around process callbacks. Synthetic tests cover sharing, lock contention, mismatched repositories, and replacement of protected paths.
- Locked offline scoped tests passed (33 tests, exit 0; `target/p6-state-root-verification/final2-test.log`); strict scoped Clippy passed (exit 0; `target/p6-state-root-verification/final2-clippy.log`).
- The independent locked offline run also passed all 33 Git crate tests (`target/p6-git-state-root-independent.log`).
- The subsequent configuration admission slice binds normal and linked worktree layout and configuration identity before process launch. An independent locked offline run passed all 37 Git crate tests, including identical-bytes configuration replacement (`target/p6-git-config-admission-independent.log`). Connecting the admitted layout to discovery and child invocations remains in progress.
- Remaining: production host provisioning and protection of the state root, lifecycle integration with the process custody bridge and lock retention, grants and configuration confinement, receipt mapping and catalog/runner integration. Coordination is limited to cooperating callers using the same protected root; independent roots, installations, and external Git writers are not fenced.

### Session: 2026-12-01 — private workflow host

- The host handler validates the plan and grant, sends a typed request to the launcher, verifies the returned output, and redacts launcher failures. Three synthetic host tests passed. The independent locked run passed all 12 WorkflowOps tests, and strict server-library Clippy passed (`target/p6-workflow-operations-current.log`, `target/p6-workflow-operations-current-clippy.log`).
- Production execution requires the confined guest and launcher with persisted invocation authority and custody. Nonempty cache spaces remain unavailable pending cache exchange support.

### Session: 2026-12-01 — WO-2 pinned registry CAS prerequisite

- The independent locked offline run passed all 257 selected registry and WorkflowOps tests. Workspace formatting also passed at this checkpoint (`target/p6-registry-workflowops-integrated.log`, `target/p6-current-full-fmt-rerun.log`).
- Added a registry API that reopens the admitted mutable source under the catalog lock, verifies its origin, whole-registry digest and definition revision, and validates the replacement against that captured document inside the guarded update. Revision equality does not attribute a previous publication to an operation.
- Focused locked offline Nextest passed 5 tests; strict all-target registry Clippy and file-local rustfmt checks passed (exit 0). Complete logs and exit statuses are under `target/pinned-registry-cas-verification/` with `-final` names. Production dispatch and durable receipt attribution remain open.

### Session: 2026-12-01 — WO-3 child cancellation custody (partial)

- The nested launcher now cancels and drains the runner on its deadline instead of dropping the active execution; the synthetic timeout driver observes cancellation and settles. The drain can wait indefinitely for a noncooperative driver, so bounded timeout behavior is not established.
- Locked offline server workflow-operations nextest passed 13 tests, strict scoped Clippy and local formatting passed (exit 0); complete logs and exit statuses are under `target/wo3-child-verification/`.
- Production child provisioning remains unavailable: exact backend/model confinement, invocation cancellation propagation, verified external teardown and a bounded custody contract still require implementation and production-composition tests. The create port remains unprovisioned by default; WO-3 remains incomplete.

### Session: 2026-12-01 — WO-2 durable registry receipt S1

- Added operation-bound receipts to pinned registry CAS recovery, preserving the plain CAS API and operation-less journal decoding. Synthetic recovery tests cover rename and receipt publication boundaries, identity conflicts, unrelated identical writes, and inconsistent receipts.
- Locked offline registry Nextest passed 250 tests (one reported leaky), strict all-target registry Clippy and file-local formatting passed. Complete logs and exit statuses are under `target/receipt-s1-verification/`.
- An independent focused run passed all six receipt tests without a leak report (`target/p6-pinned-receipt-independent.log`). All four independent SQLite intent tests passed, covering reopen, replay, conflicting settlement, and stale or forged authority (`target/p6-definition-apply-ledger-independent.log`). Server dispatch and GraphQL recovery are in progress.
- A second full registry run passed all 250 tests without reproducing the earlier leak report. All 28 architecture tests and all 162 Lean build jobs passed, including the external API test-policy module checked with warnings treated as errors (`target/p6-registry-receipt-full-diagnostic.log`, `target/p6-phase6-arch-current.log`, `target/p6-phase6-lean-current.log`, `target/p6-api-test-policy-lean-strict.log`).
- S2–S4 integration remains open. An explicit legacy journal fixture and a history snapshot count assertion remain additional coverage opportunities; existing replacement tests exercise operation-less journal recovery.

### Session: 2026-12-01 — typed Git commit commands and apply provenance

- Local Git commit preparation, ref updates, and finalization now use an allowlist of exact argument shapes and local-only environment overrides. All 42 crate tests and strict scoped Clippy passed (`target/p3-independent-check/final/`). Both command-shape tests also passed independently (`target/p6-typed-git-plumbing-shapes.log`). Store-owned graft binding, grant-supplied Git identity, and production host integration remain open.
- Workflow apply now checks persisted upstream message and step provenance in the host helper. The focused provenance and apply tests passed. Production dispatch still requires the runner to persist its existing output commitment with the accepted value and the server to settle via the exact registry receipt. Evidence is in `target/phase6-s3/`.

### Session: 2026-12-01 — bounded child lifecycle and GraphQL receipt recovery

- The nested child runner now bounds teardown and fences abandoned or unverified executions. All 18 focused server tests and 10 runner attempt tests passed, including cooperative cancellation, a noncooperative backstop, unverified teardown, and caller drop (`target/wo3-final-verification/`). The production Native driver port remains unprovisioned.
- The Native read-only path now uses read-only working-directory admission in Seatbelt and Bubblewrap and refuses container and plugin IPC policies. All six selected tests and strict sandbox/adapter Clippy passed (`target/wo3-verification/`). The create port still requires a generator that proves child teardown before consuming its output.
- GraphQL recovery now checks the exact owned operation receipt before identifying a self-replaced source. Its 25 library tests and 16 launch tests passed, and the receipt test passed independently (`target/wo2-s4-verification/`, `target/p6-graphql-receipt-focused-independent.log`). Production receipt lookup and atomic SQLite reauthentication at settlement remain open. Recovery continues to reject changed authored bytes.
- The follow-up moved recovery reauthentication and settlement into one SQLite transaction. All six independent intent tests passed, including cancellation and supersession (`target/p6-recovery-fence-independent.log`). The runner now stores the accepted output and its commitment together. All four independent local route tests passed (`target/p6-runner-output-provenance-final.log`). Server apply dispatch and the production catalog receipt lookup remain in progress.
- The production catalog factory now looks up receipts through its configured mutable registry. The independent locked run passed both the composed factory receipt test and the GraphQL owned-receipt recovery test (`target/p6-production-receipt-integration-independent.log`). The full apply dispatch path remains in progress.
- In a later combined receipt/apply run, catalog receipt lookup passed and the apply replay fixture returned `workflow operation unauthorized` (`target/p6-apply-and-recovery-combined.log`). The apply worker is still active; the combined check needs a rerun after its changes settle.
- The follow-up combined run passed all three selected tests covering apply replay, sequential runner provenance, and production receipt lookup (`target/p6-apply-and-recovery-combined-final.log`). The lifecycle fixture now supplies the invocation cancellation token required by the current generator contract. Production apply entry-point composition still needs verification.
- The completed apply worker passed all 22 selected WorkflowOps tests and strict server Clippy (`target/wo2-verification/`). A separate production composition run is in progress. Publication fencing across SQLite and the registry remains open.
- The catalog now routes exact receipt-backed apply replay through the existing WorkflowOps executor. Two focused tests passed for persisted replay and rejection of fresh publication, wrong owner, wrong origin, and cancellation (`target/wo2-composition/check-agent-tests-rerun2.log`). New publication remains disabled pending the preflight policy and publication fence.
- The publication-fence review established registry-to-SQLite lock order and separate rules for cancellation before the fence and receipt settlement after it. The Work listener checks that ingress and execution share the same `Arc<SqliteStore>` before serving, so that path uses the same SQLite writer boundary. The registry hook and SQLite fence are being implemented independently before server integration.
- The SQLite fence now binds the registry transaction ID before publication and separates unfenced rejection from fenced receipt settlement. All seven independent store tests passed (`target/p6-apply-sqlite-fence-independent.log`). The server and GraphQL integration is in progress.
- The registry now calls the operation-bound publication hook after `Prepared` is durable and before the first rename. All three independent tests passed, covering denial with no publication, exact receipt ID and replay, and crash recovery on both sides of the rename (`target/p6-registry-publication-hook-independent.log`).
- The supervised Native generator enforces the selected backend/model, deadline, input/output limits, and verified teardown before accepting generated workflow output. All seven selected tests and strict server Clippy passed (`target/wo3-generator-verification/`). Production catalog composition remains in progress.
- The independent composed Native create test now passes, covering the successful synthetic child route and denial without trusted authority (`target/p6-create-catalog-independent.log`). The composition worker is completing its broader checks.
- The finished Native create composition passed all nine selected tests and strict Clippy for server, adapter, and registry (`target/phase6-create-composition-verification/`). Production still requires the host to supply matching catalog and registry resources and the selected custody-capable Native process runner.
- Server apply and GraphQL recovery now use the registry and SQLite fence APIs. Four server tests and one GraphQL recovery test passed, including cancellation on both sides of the fence and rejection of unavailable receipt evidence (`target/wo2-fenced-check/`). Fresh apply still requires trusted catalog provisioning, which is in progress.

### Session: 2026-12-01 — Phase 6 closeout audit

- The audit found source routing for all 66 official built-in IDs. The merge still requires tracked code, full integration results, and production entry-point verification at the appropriate phase. Git finalization, fresh workflow apply, and the private-workflow host launcher remain in progress. The private guest and root CLI listener belong to Phase 7.
- The remaining independent gaps include Cursor text-worker contract parity, real media tool qualification, command-result shutdown through the catalog, and D22 broker integration and native-engine qualification. The D22 broker dispatch task is now in progress. Native Linux test coverage still needs a healthy engine and guest.
- The current rerun passed both Chat Reply Worker tests and both synthetic audio catalog tests (`target/p6-closeout-chat-media-check.log`). It did not cover real media tool execution or video-frame catalog dispatch.
- Command Result now has a real process-group deadline test through the catalog runner on macOS. The test reaches shell and descendant startup, records `NodeTimeout`, and confirms both PIDs have exited at settlement. Both deadline tests passed (`target/p6-catalog-command-real-group.log`).
- The supervised Git port now creates an exact private receipt through synthetic child commands and rejects forged workflow authority before launch. Catalog-backed authority and replay are in progress (`target/phase6-git-port-independent/`). The private launcher passed seven synthetic tests, with typed protocol and runtime-shutdown custody still in progress (`target/phase6-private-launcher-verification/`).
- Current architecture checks passed 28/28 and the Lean build passed all 162 jobs (`target/p6-port-composition-arch-check.log`, `target/p6-port-composition-lean-check.log`). Audit evidence is retained in the `d20-phase6-production-closeout-review` Riela run.
- The protected Git common-directory store now provisions and verifies an empty graft file for local commit commands. All 43 Git tests passed (`target/graft-independent-check/nextest-final.log`). Grant-supplied identity and production activation remain open.
- Grant-supplied commit identity passed its independent synthetic test. The port composition review found that trusted discovery needs the custody store before repository identity is available, while the store constructor currently requires that identity. The next change is a bootstrap bound to the admitted layout and config (`target/p6-git-host-identity-independent.log`, `target/phase6-port-verification/`). The production port remains disabled.
- The bootstrap now opens the store against the admitted layout and config before discovery, then checks the resulting repository against that binding. All 48 Git tests and strict scoped Clippy passed (`target/git-bootstrap-scoped-test.log`, `target/git-bootstrap-clippy.log`). The production port still needs supervised discovery and host-grant composition.
- The runner now obtains the trusted executor's capability digest before reserving a Git attempt and rechecks it on dispatch, re-entry, and retry. All five independent Git runner tests passed, including rejection of digest drift before effects (`target/p6-git-runtime-capability-independent.log`). Production host-port composition remains in progress.
- The port integration attempt found that the process supervisor needs to retain the bootstrap lock before starting discovery. Exposing custody for that exact lock is in progress. The five existing bridge tests and strict adapter Clippy passed without exercising a production commit port (`target/git-port-independent-verification/`).
- Git bootstrap now exposes an opaque custody handle that keeps the exact exclusive lock alive through discovery success or failure until the last handle is released. All 50 Git crate tests and strict scoped Clippy passed (`target/d20-bootstrap-custody-verification/`). Supervised port integration is in progress.

### Session: 2026-12-01 — WO-3 bounded child custody prerequisite

- Added monitored proof-bearing child driver admission, durable claimed-attempt proof enforcement, bounded recovery fencing, caller-drop and interrupted-child fences, and rejection of authored child timeout overrides. Production create port remains unprovisioned pending confined Native driver authority and production composition.
- Locked offline server WorkflowOps Nextest passed 18 tests, runner attempt Nextest passed 10 tests, strict server and runner Clippy passed, and local Rust formatting passed (all exit 0; complete logs under `target/wo3-final-verification/`). WO-3 remains incomplete until production custody and authority are wired and verified.

### Session: 2026-12-01 — Git store graft custody

- Provisioned a private empty graft record under the common-directory store lock, bound its identity, and rechecked it during local Git custody. Local plumbing receives the store-owned `GIT_GRAFT_FILE`; transport retains its existing environment. Fixture and fake-runner coverage includes reopen, incompatible records, identity drift, and mismatched store bindings.
- Production Git host provisioning, grant-supplied identity, and server/runner integration remain open. The checks do not prevent races by same-UID writers.
- Offline locked scoped Nextest and local formatting passed after the final store-binding fix (exit 0; `target/graft-store-identity-nextest.log`, `target/graft-store-identity-format.log`). Independent offline locked Nextest passed 43 tests, strict all-target Clippy passed, and local formatting passed (exit 0; `target/graft-independent-check/nextest-final.log`, `target/graft-independent-check/clippy-final.log`, `target/graft-independent-check/rustfmt-final.log`).

### Session: 2026-12-01 — WO-3 Native read-only prerequisite (partial)

- Native read-only execution now uses the sandbox's read-only working-directory admission for Seatbelt and Bubblewrap, while preserving separately host-granted write paths and private runtime directories. Container and plugin IPC policies are rejected for this mode.
- Focused sandbox and adapter tests, strict scoped Clippy, and local formatting passed (exit 0; complete logs under `target/wo3-native-readonly/`). The server WorkflowOps run exited 100: 17 tests passed and the separate `improve_apply::tests::synthetic_registry_applies_and_refuses_unattributed_replays` test failed; see `target/wo3-native-readonly/server-tests.log`.
- WO-3 remains incomplete: the generic AI Executor does not provide verified teardown for an in-flight session, and production generator custody, exact-route host composition, and composed catalog/runner tests remain necessary. No production create port was enabled.

### Session: 2026-12-01 — Git host capability binding prerequisite

- The runner now obtains the effective commit capability digest through an explicitly provisioned host executor port before reserving an attempt and rederives it before dispatch. Unprovisioned executors retain the authored base digest and cannot use the owned adapter to perform Git finalization. Synthetic tests cover persisted binding, reentry and retry drift, and unrelated route delegation.
- Locked offline focused runner and adapter tests and strict scoped Clippy passed (exit 0; complete logs under `target/d20-capability-binding/`). Production GitExec bootstrap and server composition remain open.

### Session: 2026-12-01 — Git host port custody assessment

- The host port remains incomplete and deployment remains disabled. `BootstrapStore::discover` consumes the lock-owning bootstrap, while `GitProcessBridge` requires a separately retainable custody handle before discovery starts. A transferable handle retaining the same lock is needed so unverified child termination cannot release custody. The host grant, exact trusted capability integration, private receipt, and synthetic back-to-back port test remain open.
- An initial scoped check failed while a concurrently developed server module was absent (exit 101, `target/git-commit-grant-check/check.log`); a later scoped test passed against a prototype that was removed (exit 0, `target/git-commit-grant-check/test.log`). Neither verifies a final port implementation.

### Session: 2026-12-01 — WO-3 create composition

- Added host-supplied exact owner, origin, workflow, backend and model resources bound to the execution catalog and mutable registry. The catalog route uses the proof-aware Native generator and read-only Native child, propagates invocation cancellation, and fences unverified custody. Synthetic catalog execution covers registration, child execution and denied authority and route cases.
- Locked offline create-focused Nextest passed 9 tests and strict server, adapter and registry all-target Clippy passed (exit 0; `target/phase6-create-composition-verification/nextest-final.log` and `clippy-final.log`). A broader WorkflowOps run had two adjacent apply authorization failures (exit 100; `target/phase6-create-composition-verification/nextest.log`).
- Production activation depends on the host supplying matching shared catalog and registry resources and custody-capable Native process runners for the selected backend and model. Unverified teardown is quarantined rather than proven stopped; no real endpoints were exercised.

### Session: 2026-12-01 — WO-2 fresh apply provisioning

- Wired invocation-scoped host apply resources into the normal catalog executor. Fresh publication requires the exact owner, workflow, origin, grant and ceiling, the bound catalog/registry service, and plugin/action policy matching the catalog's resolved preflight. Missing or mismatched authority leaves fresh effects denied. The host supplies the active-workflow predicate and protected exclusions.
- Synthetic catalog and runner tests cover fresh publication, exact receipt-backed replay, persisted upstream provenance, wrong owner/origin, stale source, absent or mismatched policy, and cancellation before and after the transaction fence. Locked offline scoped Nextest passed 4 tests (`target/wo2-fresh-independent/nextest.log`); scoped strict server Clippy and local formatting passed after shared composition integration (`target/wo2-fresh-provision/clippy-integrated.log`, `rustfmt-integrated.log`). No providers or network were used. WO-2 remains open for deployment-specific trusted provisioning of those host resources.

### Session: 2026-12-01 — D20 Git commit catalog authority (in progress)

- Added a host-provisioned commit grant to the server composition. Its candidate must match the owner, selected origin, workflow and repository; the server replaces the supplied adapter authority with its catalog and SQLite verifier. The verifier reopens the exact source revision, checks the validated built-in commit step and authored configuration, and requires an owned running root admission and the exact unsettled staged attempt. Unprovisioned and mismatched grants remain unavailable.
- The composed catalog and runner now forward the host-bound digest and commit finalization through the GraphQL built-in route. A fake Git process test verifies exact replay, a private receipt, and successive forged record, request, owner, origin, and source refusals before execution. The locked offline focused test passed (exit 0; `target/git-catalog-tests/test8.log`, `target/git-catalog-tests/test8.exit`); local rustfmt passed (`target/git-catalog-tests/rustfmt.log`, `target/git-catalog-tests/rustfmt.exit`). No real Git repository or network was used.
- Production requires explicit matching host resources and repository ownership/custody policy. Claimed Work sessions remain denied by the Git lineage boundary. Push and publish are separate boundaries and their readiness is not established by this test; final independent checks remain in progress.

### Session: 2026-12-01 — catalog integration verification

- The default offline built-in host integration suite passed all eight tests, including real local process-group teardown on the authored deadline. Strict scoped Clippy also passed. See `target/p6-catalog-builtin-host-offline-final.log` and `target/p6-catalog-command-clippy-recheck.log`.
- Workflow Apply now accepts fresh publication through an explicitly provisioned catalog and runner. Four focused tests passed, covering fresh effects, exact replay, provenance and rejection paths. Scoped server-library Clippy passed. The deployment must provide the matching verified host policy and authority. See `target/wo2-fresh-independent/nextest.log` and `target/wo2-fresh-provision/clippy-integrated-final.log`.
- The private-workflow launcher now preserves custody across caller-runtime shutdown and fences further admission when teardown cannot be verified. Ten focused tests, strict server all-target Clippy and scoped formatting passed. Catalog provisioning is in progress. See `target/phase6-private-custody-final/`.
- D22 now routes explicitly provisioned broker execution through Native and GraphQL dispatch. Fifteen adapter and three GraphQL tests passed on macOS; both Linux test targets cross-compiled. The scoped Linux root-helper lifecycle and real-engine qualification remain open. See `target/d22-native-port-verification/` and `target/d22-native-port/`.
- The current architecture suite passed all 28 tests and the Lean build passed all 162 jobs. The offline PublicWeb suite passed all 69 selected tests, including the synthetic HTTPS Exa wire contract, redirect refusal and provider-error redaction. See `target/p6-current-archtest.log`, `target/p6-current-formal-build.log` and `target/p6-current-publicweb-offline.log`.

### Session: 2026-12-01 — WO-4 runner identity groundwork (partial)

- Added `noko/private-workflow` to the exact built-in routes receiving the runner-owned execution identity; the dispatch regression also verifies unrelated and manifest routes do not receive it. Targeted locked offline Nextest passed one test, scoped strict runner-library Clippy and selected-file rustfmt passed (exit 0; complete logs and exit files under `target/private-workflow-runner-route/`). No provider or container traffic was used.
- Host provisioning and catalog dispatch remain disabled. The host must bind the persisted running attempt and pinned catalog route to the effective node sandbox, environment and outer-container state, including any admitted overrides. Current `PluginAuthoredContext` carries only plugin version and configuration; the pinned catalog document alone does not establish the effective launch overrides. A trusted binding for those effective values and a host-owned guest readiness contract are still needed, followed by synthetic catalog, runner and container lifecycle tests. Cache handoff and the Phase 7 guest remain unimplemented and must fail closed.
- The composed GraphQL dispatch now forwards Git capability digest and finalization to the selected built-in adapter, preserving the existing fallback for other targets. Composed verification remains in progress.
- The cache VFS now uses a single device and inode conversion for the platform-specific stat types. Strict Linux ARM64 Clippy passed for `noko-memory`, and all 27 selected macOS cache tests passed. The wider Linux lint run reached the in-progress Git transport adapter. See `target/p6-linux-memory-clippy.log`, `target/p6-host-memory-cache.log` and `target/p6-linux-native-clippy-recheck.log`.

### Session: 2026-12-01 — authored Gmail loopback verification

- The authored read fixture now creates its private Unix socket under the test temporary directory. The exact synthetic test passed on macOS through the plugin's real confinement and subprocess dispatch, and strict scoped Clippy passed. It uses a fixture executable and a fixed loopback transport. The installed reader's provider transport remains to be verified.
- `mise run test:api` runs this fixture separately so its own plugin sandbox can start. The nested macOS sandbox failed the token-free preparation before dispatch. See `target/p6-gmail-authored-standalone.log` and `target/p6-gmail-authored-tmpdir-offline.log`.
- D22 added a typed helper and scoped lifecycle wrapper. All 50 host sandbox unit tests passed. Linux ARM64 test targets and strict fixture Clippy passed. The authenticated transport, workload execution and native Linux runtime remain open. See `target/d22-helper-independent/` and `target/d22-helper-boundary/clippy-linux-fixture.log`.
- All five other selected Gmail offline tests passed. Workspace formatting also passed at this snapshot. See `target/p6-gmail-offline-regression.log` and `target/p6-workspace-fmt-after-authored.log`.
- The supervised Git transport host passed eight core tests and one adapter test covering authorization denial, cancellation and durable replay. Strict scoped Clippy passed. The adapter test uses a mock runner. Catalog authority and transport-specific process teardown coverage remain open. See `target/transport-host-verification/`.

### Session: 2026-12-01 — provider commands and native catalog checks

- The default offline API task now includes the Instagram reader and Notion writer binary packages. All four selected tests passed under the loopback-only policy, covering reader projection and writer root admission. See `target/p6-instagram-notion-bin-offline.log`.
- Both offline Audio Segments and Video Frames catalog tests passed. A separate diagnostic ran the installed Homebrew FFmpeg and FFprobe commands against synthetic WAV and video and confirmed the expected probe, MP3, grayscale and JPEG outputs. It did not go through the production protected-binary admission. See `target/p6-current-media-catalog-offline.log` and `target/p6-media-homebrew-protocol.log`.
- Scoped Linux ARM64 strict Clippy for the adapter and GraphQL libraries passed on the helper-transport checkpoint. The helper transport also passed Linux cross-compilation and scoped strict Clippy. Actual workload execution and native Linux qualification remain open. See `target/p6-linux-native-clippy-current-retry.log` and `target/d22-helper-transport/clippy-final.log`.
- An independent offline run passed the catalog Git Commit runner test for exact private replay and grant rejection. An Opus review is active. The two transport capability and receipt helper tests passed separately, and Push and Publish Branch dispatch is in progress. See `target/p6-git-commit-catalog-current-offline.log` and `target/git-transport-check-agent/`.

### Session: 2026-12-01 — WO-4 sealed host composition (partial)

- Added admission-backed private-workflow dispatch and a conservative effective-node selector. It reopens the pinned catalog definition, requires the persisted launch witness to match its definition and payloads, checks the exact built-in route and authored configuration, and denies instance-specific and selected-node payload overrides. The factory strips private authority when the actual origin differs from the selected catalog origin. The typed launcher retains its existing cancellation and fail-stop custody.
- The resource type has no production constructor: Phase 7 must establish guest readiness before a real launcher can be provisioned. Synthetic-only resources exercise the catalog, persisted running attempt, sequential runner, `DispatchDriver`, and confined launcher without Docker or provider traffic. The fixture denies wrong owner, origin, config, missing resources and stale source; existing host tests deny nonempty cache spaces. Locked offline private-workflow Nextest passed 12 tests (exit 0; `target/private-workflow-binding/private-nextest-rerun.log` and `.exit`). Strict server-library Clippy passed (exit 0; `target/private-workflow-binding/clippy-final.log` and `.exit`).
- Remaining: production readiness proof and deployment-specific trusted resources are Phase 7 work. Instance and payload overrides remain unavailable for this route; support requires an independently admitted effective-node binding. Complete final verification after any further changes and retain the existing custody guarantees.
- Final focused rerun passed 12 private-workflow tests (`target/private-workflow-binding/verified-nextest.log`, exit 0), strict all-target server Clippy (`target/private-workflow-binding/final-clippy-rerun.log`, exit 0), and scoped rustfmt (`target/private-workflow-binding/verified-rustfmt.log`, exit 0). The synthetic launcher fixture bypasses production container resolution; that resolution and actual guest readiness remain outside this evidence.

### Session: 2026-12-01 — Git review and media qualification

- The Opus review found that the claimed recovery path denied same-root Git Commit re-entry and that checked pre-effect errors could be left ambiguous. Repair and GraphQL recovery coverage are in progress. The review result is in the `d20-git-commit-catalog-opus-review` run.
- Push and Publish Branch still need a trusted repository snapshot from under the existing custody lock. Receipt matching alone cannot establish tracking state or transport configuration. The snapshot acquisition run is in progress.
- Added an opt-in protected-media smoke that admits explicitly supplied FFmpeg and FFprobe binaries and tests seekable-descriptor probing and MP3 transcoding through the real process supervisor. The test compiled, the synthetic capability test passed, and all 28 architecture tests passed. A compatible protected installation is required to run the smoke. See `target/p6-media-protected-smoke-compile-final.log` and `target/p6-archtest-after-media-smoke.log`.
- The current Hakari generation diff adds `slab`. Verification separately still reports `bitflags`, `hashbrown`, `rusqlite`, and `smallvec`. See `target/p6-hakari-generation-diff.log` and `target/p6-hakari-current-verify.log`.

### Session: 2026-12-01 — recovery settlement and host review

- Checked pre-effect Git Commit refusals now return a no-effect disposition. Focused runner, owned adapter and fake-host tests passed. Re-entry keeps ambiguous outcomes durable. The outstanding commit proof still requires transactional adoption and settlement under the active recovery claim before GraphQL can resume it. See `target/d20-resume-repair-check/`.
- The Lean session-store model proves that missing or stale claims, non-root recovery and mismatched bindings retain the Git attempt. It also distinguishes checked no-effect and attributed-commit settlements from uncertain effects. The full strict formal build passed 162 jobs. This verifies the model while the Rust adoption transaction is in progress. See `target/p6-git-recovery-lean-final.log`.
- Private Workflow host dispatch passed 12 synthetic tests. The Opus review identified an authenticated snapshot reread, no explicit host deadline ceiling, and missing dispatch-level cancellation coverage. Those changes are in progress. The real guest and production readiness witness remain Phase 7 work.
- The bounded D22 helper workload contract passed the 50 macOS library tests and strict Linux ARM64 cross-Clippy. Concrete Native listener composition, synthetic end-to-end workload custody and real Linux qualification remain pending. See `target/d22-workload-independent/`.

### Session: 2026-12-01 — Git transport snapshot custody

- Added custody-backed read-only snapshot acquisition with private commit journal and link authentication, local destination and tracking checks, HEAD and parent inspection, and divergence measurement. Synthetic focused tests and strict scoped Clippy passed offline and locked; complete logs and exit statuses are under `target/git-transport-snapshot-check-agent/`.
- Production catalog composition and workflow predecessor lineage validation remain open. Acquisition currently requires an admitted upstream and rejects replay links to a prior commit execution without a separate lineage proof.
- Custody-backed Git transport snapshot acquisition authenticated the prior commit evidence and checked local HEAD, parents, destination, upstream and divergence. All 53 Git execution tests passed in an independent locked offline run. Catalog integration is in progress. See `target/p6-gitexec-current-snapshot-nextest.log`.
- Private Workflow dispatch now reuses the authenticated snapshot and supplies a host deadline to the confined launcher. All 12 targeted tests passed with strict scoped server Clippy. Synthetic coverage includes cancellation through the catalog and runner, wrong attempt and a mismatched grant. The Phase 7 guest readiness requirement still applies. See `target/private-workflow-dispatch-custody-verification/`.
- Git snapshot acquisition also passed strict Linux ARM64 Clippy across all Git execution targets. See `target/p6-gitexec-linux-current-clippy.log`.

### Session: 2026-12-01 — Git Commit proof adoption prerequisite

- Added savepoint-protected adoption of an exact legacy same-root Commit attempt into a recovery claim and generation-fenced atomic settlement of its Git record, proof, and snapshot. Synthetic tests cover rollback, wrong owner and capability, stale generation, and uncertain effects. Existing claim-protocol attempts remain excluded.
- Independent locked offline Git lineage tests passed 10/10 and strict all-target store Clippy passed (exit 0); complete logs and exit statuses are in `target/d20-adopt-independent/`. GraphQL and runner re-entry are not connected; callers must authenticate source and capability and hold the root lock before using the store API.

### Session: 2026-12-01 — Git transport catalog integration

- Tightened custody snapshot commit evidence to match the journal's workflow execution, workflow, and commit step; synthetic mismatch tests pass. Offline locked focused Nextest and strict scoped Clippy logs and exit statuses are in `target/git-catalog-integration-agent/`.
- Catalog Push and Publish dispatch remain incomplete. Pre-reservation capability binding requires a trusted pre-admitted repository identity; stored finalization receipts need an authenticated settlement execution and step association to prove the earlier Commit lineage. Transport retry predecessors do not provide that association.
- New-branch Publish additionally requires an explicit absent-tracking representation and independently authorized remote-absence handling; the current snapshot requires an upstream. No tracking witness was fabricated.

### Session: 2026-12-01 — Git Commit GraphQL recovery wiring

- Connected exact pinned-source, owner-bound same-root Commit adoption to GraphQL recovery under its execution lock and the active generation. Runner re-entry uses the adopted Git record for fenced settlement, while uncertain outcomes retain custody and other Git claim paths remain denied.
- Added a synthetic recovery adapter custody regression. The independent focused test passed 1/1 (exit 0), verifying claimed lineage save, capability and stale-generation rejection, and durable ambiguous custody; see `target/d20-root-graphql-verification/custody-test.log` and `custody-test.exit`. Full GraphQL interruption and resume coverage remains pending. A locked offline check of the runner and GraphQL crates passed; see `target/d20-root-graphql-implementation/check.log` and `check.exit`.

### Session: 2026-12-01 — Git Commit predecessor receipt read

- Added a read-only SQLite contract that ties a private Commit receipt to its exact completed settlement, direct delivery, authenticated owner and active transport reservation. Claim-enabled reads require the active generation. Only settled attempts in the transport retry chain may intervene; their identities are not treated as the Commit predecessor. Multiple deliveries and unresolved or stale bindings fail closed.
- The synthetic locked offline store test passed, including a settled transport retry and wrong owner, route, capability, execution, source, claim, proof and digest denials. See `target/git-predecessor-read/test-retry.log` and `.exit`. The read requires a staged transport reservation; pre-reservation capability binding and full catalog transport dispatch remain open.

### Session: 2026-12-01 — Git recovery independent verification

- Final-revision locked offline verification passed: GraphQL custody 1/1, GraphQL execution launch 16/16, runner Git identity 5/5, and strict all-target Clippy for GraphQL and runner. Complete logs and exit statuses are under `target/d20-root-graphql-verification/`. The initial launch test ran out of disk space; its incomplete log is superseded by the successful retry. Full synthetic GraphQL start/interruption/resume coverage remains pending.

### Session: 2026-12-01 — Git recovery and transport integration

- GraphQL now reconstructs and authenticates the same-root Commit request under the root lock before claim adoption. The runner uses that generation for settlement. The custody regression, all 16 selected GraphQL launch tests and five Git identity tests passed. The full interruption and resume scenario is in progress. See `target/d20-root-graphql-verification/`.
- Transport can derive a verified repository-bound capability before reservation and read a private receipt associated with the exact predecessor after reservation. The focused regressions deny changed repository or configuration and wrong settlements. Normal catalog dispatch remains in progress. See `target/phase6-git-transport-verification/` and `target/git-predecessor-independent-check/`.
- The independent current core checks passed all 53 Git execution tests and all 107 SQLite store tests, plus strict Clippy for both crates. The separate adapter lint encountered an in-progress ACP lint. See `target/p6-current-core/` and `target/p6-transport-current/`.

### Session: 2026-12-01 — Git Commit GraphQL interruption and resume

- Added synthetic GraphQL launch and same-root resume tests using a fake Commit executor and a pinned source. The known-outcome scenario reopens SQLite and checks the exact execution and owner attribution, one local fake effect, zero remote fake effects, and one receipt. The unknown-observation scenario retains custody and rejects another resume; wrong owner, capability, and stale generation are denied.
- Locked offline focused tests passed 2/2, exit 0; complete log: `target/git-root-resume-e2e/test5.log`. The first source-unpinned fixture was correctly denied, and a later build attempt was interrupted by an unrelated concurrent missing module; neither is counted as a passing check. This fake-plugin test does not verify Git transport.

### Session: 2026-12-01 — Owned Git transport dispatch (partial)

- Added exact Push and Publish owned-dispatch gates, a supervised transport port that authenticates the Commit predecessor and inspects the snapshot under the same custody as finalization, and a post-reservation runner lookup for a unique direct Commit delivery. SQLite settlement ignores the transient predecessor evidence when comparing the durable reservation. New-branch creation and claimed transport remain denied.
- Synthetic owned-dispatch, host denial and SQLite settlement probes passed; the complete end-to-end runner through the concrete fake Git host remains unverified. Server construction still has no provisioned transport grant, so production dispatch remains denied. Claim-generation plumbing and a separately authorized remote-absence protocol remain outstanding. Verification logs are under `target/d20-owned-transport-verification/`, `target/d20-owned-host/`, and `target/d20-dispatch-check/`.

- Both synthetic GraphQL Commit recovery scenarios passed independently after the fixture lint fix. The full execution launch suite passed all 18 tests. Strict all-target Clippy also passed for the adapter, GraphQL and agent crates at that checkpoint. See `target/p6-active-integration/`.

### Session: 2026-12-01 — Git Publish absent upstream

- Added custody-backed distinction between absent and mismatched upstream configuration. Untracked Publish requires an exact branch grant, admitted Commit lineage, and remote absence before a leased creation; Push still requires matching tracking. Existing remote tips are observation-only when already current, and uncertain dispatch remains durable.
- Independent locked offline synthetic tests passed 20/20 (exit 0; `target/phase6-publish-verification/synthetic-tests-rerun.log`). Adapter and server dispatch are owned by a separate task.

### Session: 2026-12-01 — transport review and Runner verification

- The Opus new-branch review found no blocking core correctness defect. The follow-up covers diagnostic absence, exact empty expected-old leases, and retry after uncertain creation. The upstream `allowCreateBranch` behavior also covers a tracked branch missing on the remote under an explicit creation grant. The separate local upstream side effect from Riela's `--set-upstream` remains a Phase 11 follow-up; no separate tracking entry was verified.
- The complete offline Runner suite passed 94 tests and strict all-target Runner Clippy passed. See `target/p6-runner-git-integration.log` and `target/p6-runner-git-integration-clippy.log`.
- The Lean Git Publish policy now models the exact creation grant and the live remote observation. It proves that unknown observations cannot authorize creation and untracked branches cannot update an existing divergent remote. The strict formal build passed all 164 jobs. See `formal/NokoSpec/Services/PluginSystem.lean` and `target/p6-git-publish-policy-lean.log`.

### Session: 2026-12-01 — Existing-branch Git transport acceptance

- Added explicit trusted per-owner and pinned-workflow transport provisioning, with durable predecessor authorization and default denial. Claimed transport remains denied pending claim-generation plumbing.
- The composed catalog Runner acceptance passed for Push and existing-branch Publish, including authenticated Commit predecessors, exact replay, forged receipt denial and one synthetic remote mutation per case. The focused Commit denial regression and strict server all-target Clippy also passed with locked offline dependencies (exit 0). Complete logs: `target/git-transport-owned-e2e/acceptance-final.log`, `commit-regression-repaired.log`, and `clippy-final.log`. New-branch Publish remains separately owned.

### Session: 2026-12-01 — Owned new-branch transport acceptance

- Wired the explicitly provisioned creation policy through custody-backed Commit predecessor authentication. The synthetic catalog fixture covers absent tracking and a missing remote, an exact empty expected-old lease and source refspec, private replay without a second remote mutation, and denial of untracked plain Push. The locked offline focused acceptance passed (1 test, exit 0; `target/d20-new-branch-final-verification/acceptance-final.log`), and scoped strict Clippy passed for the server and adapter (exit 0; `target/d20-new-branch-final-verification/clippy-final.log`). The Push probe observes the current conservative Ambiguous result and cancels the synthetic run after confirming refusal; it does not assert runner recovery behavior.
- Local upstream configuration equivalent to Riela’s `--set-upstream` is a separate Phase 11 side effect and is not implemented by this transport path. Production transport still requires an explicitly provisioned trusted grant.

### Session: 2026-12-01 — release inventory preflight

- Compared the 20 official manifests with locked Cargo metadata and the Homebrew release inventory. All 52 distinct referenced executable names have one Cargo binary target and a release entry. See `target/p6-merge-preflight/plugin-binary-inventory.log`. Building these binaries and running CLI smoke tests remain post-merge checks.

### Session: 2026-12-01 — Array Gather GraphQL catalog acceptance investigation

- [x] Complete authenticated GraphQL catalog dispatch for a nonempty local Array Gather wave and recovery after reopen. A retained ignored GraphQL catalog regression uses the canonical Gather plugin, production catalog factory, validated local route publisher, real temporary SQLite and two synthetic local branches. Its explicit run fails at the source before branch dispatch (`target/d20-array-gather-catalog-e2e/attempt3-test.log`, exit 101); the regular filtered run compiles and reports the test ignored, not passed. Disposition: superseded by the 2026-12-01 Array Gather durable recovery entry below (`target/d20-gather-reopen-logs/verification/coordinator-default.log`) and P6C-01 (`target/IMPL-06/p6-closeout/P6C-01/server-gather.log`).
- GraphQL fresh launch only uses a durable claim when a lock and registered direct driver cover every step; a Gather plugin route does not satisfy that predicate. Without a claim the Runner refuses nonempty fanout. The normal catalog HTTP constructor does not enable local routes or execution locks. Recovery also requires direct-driver evidence for every step, while its store rejects child session IDs. A safe repair needs authenticated heterogeneous route evidence and child-scoped recovery, with lock and route configuration for the catalog host; bypassing these gates would lose ownership or recovery guarantees.
- Existing Runner-level coverage establishes ordered output, durable receipt reuse after reopen, and forged/missing delivery rejection for its synthetic scenario, but does not establish the requested GraphQL acceptance. External and nested fanout, mixed outcomes and interrupted child-attempt recovery remain unsupported.

### Session: 2026-12-01 — Array Gather claimed-route prerequisite

- [x] Complete the GraphQL owned claim composition and enable the retained catalog fixture. A new SQLite primitive records direct-driver route evidence only against the exact active attempt, owned snapshot and current claim generation; it is not yet wired into dispatch and does not admit plugin routes. Disposition: superseded by the 2026-12-01 Array Gather durable recovery entry below (`target/d20-gather-reopen-logs/verification/coordinator-default.log`) and P6C-01 (`target/IMPL-06/p6-closeout/P6C-01/server-gather.log`).
- Fresh admission still needs a typed descriptor sealed to the concrete catalog-built Gather executor and pinned workflow/source/route, and generation-fenced recording for that heterogeneous evidence. Recovery additionally needs verification of mixed route history and child-scoped owned reads under the ancestor claim. Existing unclaimed and all-direct gates remain unchanged.
- The explicit ignored GraphQL fixture still fails at execution; the existing two Runner-level Gather tests pass. See `target/d20-array-gather-fanout-claim/` for command, exit and complete log evidence.

The Lean session-store model now proves that a stale execution ID, stale generation, or inactive ancestor claim cannot authorize publication of direct route evidence. The full strict Lean build passed 164 jobs. See `target/p6-direct-route-claim-lean.log` and the corresponding fenced SQLite writer tests. Mixed-route GraphQL integration remains open.

### Session: 2026-12-01 — fresh Gather route witness

- Added a source-pinned Gather witness bound to the catalog-composed plugin executor and the exact host Gather caller grant. Fresh launch accepts only registered direct routes and that witnessed route under an execution lock; each active root or child claim records its own route through the existing fenced SQLite primitive.
- The real SQLite GraphQL fixture now uses a pinned mutable workflow, explicit branch-to-join route, direct-driver registration and Gather grant. The focused fresh launch, missing-grant, changed-pin, wrong-executor and stale-generation capability regressions passed; final scoped verification is recorded under `target/d20-array-gather-trusted-route-witness/`.
- [ ] Disposition: OPEN — The earlier mixed-route recovery limitation is historical; nonempty local recovery and authenticated Array Gather passed P6C-01. External fanout is deferred to IMPL-07 (P6C-D2); separately authorized mixed-route recovery remains unverified. Proposed IMPL-07 owner disposition; see catalog residuals in p6-closeout-ledger.md (ratified 2026-12-02).

- The recovery follow-up added child reads tied to the active ancestor claim and pinned wave. Its SQLite regression rejects stale generations, foreign owners and unrelated children. The two focused GraphQL recovery tests and scoped strict Clippy passed. A running child without staged output still needs durable stop evidence before replacement, so GraphQL Gather recovery remains closed at that boundary. See `target/d20-array-gather-owned-recovery/`.

### Session: 2026-12-01 — Array Gather settled child replacement

- Extracted the existing atomic settled-child replacement transition, retaining the durable attempt proof and generation fencing; unresolved active work remains refused.
- Added a synthetic trusted-settlement test across a real SQLite reopen, including replacement and rejection of stale completion. Independent stop detection and GraphQL ordered publication remain open; absent output is not stop evidence. See `target/d20-array-gather-child-replacement/` for scoped verification.

### 2026-12-01 — Array Gather durable recovery

- Once the exact claimed wave publishes past its pinned fanout step, GraphQL recovery attaches lineage under the same generation before the join can make another claimed transition. It retains the captured snapshot while the wave is pending.
- The trusted-stop fixture reopens SQLite, verifies durable lineage and ordered output, and checks that both child effects occur once. The uncertain-stop fixture refuses recovery. All four synthetic GraphQL Gather cases now run by default and passed the locked offline Nextest selection. See `target/d20-gather-reopen-logs/verification/coordinator-default.log`.

### Session: 2026-12-01 — Combined offline API matrix

- `mise run test:api` passed all five stages on macOS, with 1,320 enabled tests across the configured providers, Gmail transport and authored fixtures, public web, and two server catalog fixtures. Live cases remained opt-in. The focused X and Instagram run passed 293 tests and skipped five live cases. All 44 live flags found in the Rust sources are explicitly unset by the loopback runner. The first combined run caught a missing module during a concurrent edit. The complete retry passed after that file was present. See `target/p6-macos-runtime-focused/all-external-api-retry.log` and `social-api-current.log`.

### Session: 2026-12-01 — Durable inbound receipts

- Historical initial behavior (superseded by the review repairs below): replaced process-local inbound admission with a permanent SQLite claim keyed by authenticated origin, workflow and receipt, made before dispatch. Duplicate claims, capacity, and storage errors failed closed; uncertain delivery was never replayed.
- Focused storage tests cover reopening, scope isolation and competing independent connections; server tests exercise delivered and uncertain outcomes through normal execution after reopening. Logs with recorded exit codes: `target/IMPL-06/chat-receipts-check/store-test-final.log` and `server-test-final.log` (exit 0); formatting: `target/p6-chat-receipts/focused-fmt.log` (exit 0). Combined strict Clippy encountered warnings in concurrent Apple sandbox files; see `target/p6-chat-receipts/clippy.log` (exit 101). Production connector and broader Phase 6 gates remain open.

### Session: 2026-12-01 — Inbound receipt review repair
- Receipt admission and initial session creation now share a SQLite transaction. A failed pre-session launch can be retried; a committed receipt records the session ID and creation time. Duplicate, per-origin capacity, storage unavailability, and catalog lock contention have distinct rejection codes.
- Historical behavior before the follow-up below: each origin was limited to 65,536 receipts, and only confirmed deliveries became eligible for pruning after 30 days. Uncertain, legacy, and other unconfirmed receipts remained retained, including when persisting delivery confirmation failed, and could exhaust the quota.
- Phase 7 must provide authenticated connector provisioning and reconciliation: inspect session-bound receipt and delivery evidence, resolve uncertain outcomes without blind replay, and provide an operational retention/recovery policy for unconfirmed or legacy records. Production connector verification and broader Phase 6 workspace gates remain open.
- Focused server tests passed 3 tests and store tests passed 5 tests; scoped strict all-target Clippy passed for `noko-server`, `noko-graphql`, and `noko-store-sqlite`. Each exited 0 with complete logs and exit files under `target/IMPL-06/p6-chat-receipts-repair/check-agent/` (`server-tests-integrated`, `store-tests`, `clippy-integrated`). Server coverage includes concurrent admission, retryable catalog contention, replay, a second granted workflow, pre-admission failure and retry, and confirmed versus uncertain session-bound delivery.
- The server rollback test injects failure after receipt insertion and before session insertion, confirms that the transaction leaves no receipt or session and no delivery, then retries the same event successfully. Focused server tests passed 3 tests (exit 0; `target/IMPL-06/p6-chat-receipts-repair/server-rollback-test.log` and `.exit`).
- Independent post-test-edit verification passed: server tests and strict scoped all-target Clippy both exited 0; complete logs and exit files are `target/IMPL-06/p6-chat-receipts-repair/check-agent/server-tests-current` and `clippy-current` (`.log` / `.exit`).

### Session: 2026-12-01 — Inbound receipt liveness follow-up

- After the 30-day retention window, terminal no-effect and definite-rejection receipts become prunable, alongside confirmed deliveries. A durable dispatch fence retains uncertain outcomes; legacy unconfirmed rows migrate conservatively. Providers must prevent replay beyond the retention window. Resume settles a proven undispatched inbound session as failed when its reply grant cannot be reconstructed.
- A transactionally maintained per-origin counter replaces per-claim counting. Store tests cover settlement, pruning and migration; server tests cover persona-router-only, rejection, failure before reply, crash-after-commit resume, and a concurrent loser reaching `INBOUND_RECEIPT_DUPLICATE`.
- Locked offline Nextest passed: store 8 tests, server 12 tests (one live test skipped), and GraphQL recovery 1 test. Strict all-target Clippy passed for `noko-store-sqlite`, `noko-graphql`, and `noko-server`. Each exited 0; named test logs and exit files are under `target/IMPL-06/p6-chat-receipts-followup/check/`: `store-nextest`, `server-nextest`, `graphql-nextest-rerun`, and `clippy` (`.log` / `.exit`). An initial GraphQL fixture compilation failure was corrected and superseded by the rerun. Phase 7 reconciliation for uncertain and legacy records, production connector verification, and broader Phase 6 workspace gates remain open.

### IMPL-07 reconciliation scope

- A session that crashes after its first step was activated keeps its pending inbound receipt until recovery settles it. Reconciliation must inspect the durable session and dispatch evidence and resolve the receipt without blind replay.

### Session: 2026-12-01 — P6C-13 receipt hardening

- Receipt pruning now uses indexed per-origin delivery and terminal timestamp ranges, and delivery confirmation requires an uncertain, nonterminal receipt. Crash-resume fixtures use the production claim protocol and reserved generation.
- Locked offline named Nextest passed: 9 store receipt tests, 2 GraphQL recovery tests, and 7 server chat reply and persona router tests (exit 0). Command headers and complete results: `target/IMPL-06/p6-closeout/P6C-13/{store-nextest,graphql-nextest,server-nextest}.log`. Strict all-target Clippy passed (exit 0): `target/IMPL-06/p6-closeout/P6C-13/clippy.log`.

### Session: 2026-12-02 — P6C-07c owner-isolated stores

- Architect decision: durable built-in stores belong to the authenticated owner; workflow and scope boundaries continue within that owner's private host-state root. Phase 6 is unreleased, so this is a greenfield layout change: legacy shared-layout built-in, routine and write-intent data is intentionally unreachable and must not be served or migrated implicitly.
- Ownerless launches fail closed for routine and write-intent operations. Phase 7 will provide an owner identity for scheduled and routine-triggered runs.
- `apple_say_offline_catalog_smoke`, `protected_media_tools_smoke`, and `live_home_assistant_read_only` are allowed opt-in smokes. The FFmpeg smoke runs in P6C-09 on the Lima guest.
- The prior cache exchange test's Nextest `LEAK` did not recur in the focused run; its cause is unconfirmed and remains open. Write-intent currently retains its authored shared root with owner/workflow-derived physical store IDs; moving it beneath the owner root and eliminating the adapter's required legacy routine fields require changes outside this slice's authorized write set.
- Final locked offline Nextest: server 202 passed, three allowed smokes skipped; adapter 154 passed, one additional ignored child skipped. The child is invoked by its passing parent and also passed an explicit ignored-only run. Strict all-target server and adapter Clippy passed. Complete logs and exit files: `target/IMPL-06/p6-closeout/P6C-07c/{server-nextest,adapter-nextest,adapter-ignored-child,clippy,loc}.{log,exit}`. Earlier focused failures were corrected and retained as evidence; the literal all-exit-files-zero and only-three-skips criteria are therefore not met.

### Session: 2026-12-02 — P6C-11d catalog adjudication

- The 24 historical declared-only IDs have catalog evidence above. WO-1 through WO-4 are covered by the P6C-07c synthetic runner tests; P6C-D2 is owner-ratified for IMPL-07. Earlier gate and cache reports are retained as historical where later evidence supersedes them.
- Further item-by-item reconciliation remains open for the remaining historical OPEN dispositions, including cache and KV, provider parity, and WO-0/WO-5.

### Session: 2026-12-02 — P6C-11e gate reconciliation

P6C-12b passed workspace Nextest, strict Clippy, formatting, formal verification and LOC. Historical gate-only failures were reconciled to those logs; remaining catalog gaps are mapped to proposed IMPL-07, IMPL-09 or IMPL-11 ledger owners (ratified 2026-12-02). The mappings do not establish that the underlying security or parity gaps are resolved.
