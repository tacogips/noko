# Phase 6 Plugin Host and Catalog Implementation Plan

**Status**: Ready
**Design Reference**: `design-docs/specs/design-server-cli-bots-ask.md` §3.1, §4, §9, §11; `decisions.md` D12, D16, D19–D24
**Created / Last Updated**: 2026-11-30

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
| 29 | `riela/file-markdown-convert` | `noko/file-markdown-convert` | `anydoc` | `file-markdown-convert` | `noko-anydoc` |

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

- [ ] Implement P6-1 through P6-4 with contracts and catalog above.
- [ ] Execute matrix and verification; record results and Lean theorem mapping.
- [ ] Review integration and update progress before completion.

## Progress log

### 2026-11-28
Plan authored; Rust implementation and verification are future work.
