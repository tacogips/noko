# Phase 8 GPUI Shell and Navigation Implementation Plan

> Roadmap status: Skipped for Noko. This Phase 8 plan is historical reference for a separate desktop project.

**Status**: Skipped for Noko
**Design Reference**: `design-docs/specs/design-gpui-desktop.md` §§2–4.1, 6–8; `design-docs/specs/design-gui-visual-system.md` §§2–3, 6–7 (tokens, top-bar pill navigation, `theme/` and `pill_nav.rs`); `design-docs/specs/design-verification-cutover.md` §§2.2.2, 2.6; decisions D12, D14, D17, D19, D20, D21  
**Created / Last Updated**: 2026-11-28

Historical implementation detail follows. This plan owns the shell, UI-free host seams, retained web host and importer. Views and packaging are owned by `p8-gpui-workflow-watchdog-views.md` and `p8-gpui-plugins-agents-packaging.md`; server primitives are coordinated with `p6-server-http-graphql.md`.

| Task | Deliverables | Depends on | Status |
|---|---|---|---|
| S1 | bridge and actor: `crates/desktop/noko-desktop/src/bridge.rs`, `crates/app/noko-app-core/src/host.rs` | preceding core services | NOT_STARTED |
| S2 | lifecycle, profiles: `noko-app-core/src/{lifecycle,profile}.rs` | S1 | NOT_STARTED |
| S3 | `noko-app-core/src/{host_web,importer}/` | S1, S2, server services | NOT_STARTED |
| S4 | `noko-desktop/src/{menu,fit,route,shell}.rs`, `bins/noko-app/src/main.rs` | S1, S2 | NOT_STARTED |
| S5 | unit, integration and platform tests | S1–S4 | NOT_STARTED |
| S6 | Lean correspondence and differential cases | S1–S5, Phase 9 oracle | NOT_STARTED |

## S1: typed bridge and single owner

```rust
pub struct RuntimeBridge { pub commands: tokio::sync::mpsc::Sender<HostCommand> }
pub struct MutationGuard { pub expected_profile: ProfileName, pub expected_revision: u64 }
pub enum HostUiError { ProfileConflict, StaleRevision, ChannelInsecure, InvalidProfileName, Unavailable }
pub enum HostCommand { Mutate { guard: MutationGuard, request: HostMutation, reply: tokio::sync::oneshot::Sender<Result<u64, HostUiError>> }, Query { request: HostQuery, reply: tokio::sync::oneshot::Sender<Result<HostSnapshot, HostUiError>> } }
pub enum HostEvent { Snapshot(HostSnapshot), Changed(u64), Stream(StreamBatch) }
pub struct AppHostActor { pub active_profile: ProfileName, pub revision: u64 }
```

Use a dedicated multi-thread Tokio runtime and bounded command channel of 256 with oneshot replies. The actor serializes all profile/configuration/server mutations and compares both guard fields before any mutation; mismatch returns the corresponding error without side effects. Use watch/broadcast/mpsc streams as appropriate; coalesce updates every 16 ms before GPUI notification. Each entity retains its `gpui::Task<()>` subscription so dropping it cancels consumption. No blocking filesystem, database, network or subprocess work on the GPUI thread. Bound log viewers to 10,000 lines, bot activity to 500 events and watchdog timelines to 200 entries, exposing truncation counts. Snapshot environment once in the binary; do not read ambient environment in libraries. Keep D20 plugins behind subprocess interfaces; narrow macOS unsafe shims only as allowed by design §2.1.

## S2: owner lifecycle and profile safety

```rust
pub enum HostPhase { PhaseAInit, WaitingOwnerLock, ChannelInsecure, OwnerReady, ShuttingDown, Terminated }
pub enum ActivationPolicy { Accessory, Regular }
pub struct HostLifecycle { pub phase: HostPhase, pub pending_launch_route: Option<DesktopRoute>, pub window_visible: bool, pub activation_policy: ActivationPolicy }
pub struct ProfileName(String);
impl ProfileName {
    pub fn parse_strict(raw: &str) -> Result<Self, ProfileError>;
    pub fn resolve_launch_or_stored(raw: &str) -> Result<Self, ProfileError>;
}
```

Phase A resolves roots and appearance, queues launch routes with hidden window and accessory policy, and displays pre-ownership tray. Secure `<app_root>/run` using `noko-fsafe` with 0700, `O_NOFOLLOW` and owner EUID verification; reject socket paths over 103 bytes on macOS or 107 on Linux. Acquire `noko-flock` on `app.lock`; verify stale owned socket before unlinking. Bind `run/control.sock` 0600 with `LOCAL_PEERCRED`/`SO_PEERCRED` and operator-only `operator/control.secret`; isolate `plugin/plugin-api.sock` and its per-invocation token from owner operations. Security failure enters terminal `ChannelInsecure` and exits nonzero.

Only after lock ownership enter `OwnerReady`, resolve and open profile via `noko-fsafe::Root::open_dir`, quarantine corrupt settings without losing backups, reconcile workflows and start configured server, controller, retention, plugins and daemon instances, then consume `pending_launch_route`. Before ownership open defers and hide is a no-op; neither acquires ownership. In `OwnerReady`, opening shows/focuses and sets Regular; hiding sets Accessory. Closing hides unless Linux lacks a tray, when it quits. Shutdown clears pending route, hides and sets Accessory; open/hide are strict no-ops during shutdown and termination. In order: (1) cancel UI tasks and close window, (2) stop socket acceptance and unlink owned sockets, (3) drain web server, (4) drain daemons/plugins with 5s SIGTERM then SIGKILL process-group budget, (5) stop controller and flush telemetry within 2s, (6) release lock and terminate. A second explicit Quit forces exit.

Strict grammar: 1–64 ASCII bytes from `[A-Za-z0-9._-]` with alphanumeric first and last bytes. CRUD and `expected_profile` call `parse_strict` before path access and never fall back to default. Launch/stored resolution rejects slash, backslash and NUL first (CLI exit 2; corrupt stored value quarantined and defaulted), trims whitespace, replaces other disallowed characters with `-`, trims edge punctuation, truncates to 64 bytes and retrims, defaulting only if empty. All results pass strict validation. `team.a` is valid; empty, `.`, `..`, `../prod`, `a/b`, `a\\b` and edge punctuation are invalid for CRUD.

## S3: retained host web and instance importer

```rust
pub struct ServerController;
pub enum ServerState { Stopped, Starting, Running, RestartRequired, Failed }
pub async fn import_workflow_or_package(source: ImportSource, profile: &ProfileName) -> Result<ImportReport, ImportError>;
pub async fn materialize_github_source(source: GithubSource) -> Result<MaterializedSource, ImportError>;
```

Retain optional `noko-app-core::host_web` plus `noko-server` loopback listener (default `127.0.0.1:19091`, `--start-web-server` or enabled settings), server settings/open route and restart-required state. Browser requests validate Host, Origin, constant-time `X-Noko-CSRF`, `X-Noko-Profile`, and revision; return 409 `stale_revision` or `profile_conflict` without mutation. Machine API-key GraphQL skips profile header, enforces record `read|operate|admin` scopes and touch, and supports 25s long-held `botActivity`/`askActivity`. Preserve registry, execution, definition, sessions, routines (`botExists`), Bots and Ask executor chain; `AssistantConfiguration` synchronously reads bot-store catalog without live listing. Mount disjoint app-host `/api/v1` instance reload/cancel/create/actions/environment, configured run, worker settings, server open, editor and read projections; do not mount pairing redemption or local API-key administration on loopback TCP. Replace the old `DesktopHandler()` asset transport and deleted workflow-chat generation routes with native channels.

Port managed workflow/package importers and GitHub source materializer; remove the old readiness gate. C-P8-02: initialize default profile cleanly without legacy preinstalled packages. Only explicit operator onboarding requests offer D12/D14/D20-compliant starters with `noko/*` workflow IDs, `NOKO_*` environment names and no gateway prose. Never silently install legacy bootstrap packages.

## S4: menu, geometry, routing and shell

```rust
pub struct MenuController { pub menu_open: bool, pub rebuild_pending: bool }
pub struct MenuModel { pub warning_count: usize, pub overflow_count: usize }
pub fn fit_axis(pos: i64, origin: i64, available: u32, size: u32) -> i64;
pub fn fit_window(work_area: WindowRect, window: WindowBounds) -> WindowBounds;
pub enum DesktopConnectionMode { LocalHost, DirectServer { origin: String, bearer_token: Option<SecretString> } }
pub enum ActiveRemoteFilter { Local, Paired(RemoteName), AllRemotes }
pub enum DesktopRoute {
    Workflows, WorkflowDetail { source_id: String, configuration_id: Option<String>, tab: Option<WorkflowTab> },
    WorkflowStudio { source_id: String, configuration_id: String }, Sessions,
    SessionDetail { session_id: String, remote: Option<RemoteName>, source_id: Option<String>, configuration_id: Option<String> },
    OpsDeck, OpsRun { instance_id: String, session_id: String }, WatchdogMonitor,
    Bots, BotDetail { bot_id: String, remote: Option<RemoteName> }, TasksRoutines,
    Plugins, PluginDetail { plugin_id: String }, Models, Remotes, Instances, Logs,
    ServerLogin { endpoint: String }, Settings { tab: SettingsTab },
}
pub fn parse_route(input: &str) -> Result<DesktopRoute, RouteError>;
pub struct WorkspaceShell { pub route: DesktopRoute, pub connection: DesktopConnectionMode, pub remote_filter: ActiveRemoteFilter }
```

While menu is open mark rebuild pending and rebuild once on close. Show at most three warnings and overflow count, pre-owner status and Quit; owner menu includes console, login item, summary, About and Quit. Stale async login-item reads are generation guarded. `fit_window` uses integer geometry, default 1480x920 and minimum 320x240, shrinks sizes/minimum to positive work area, clamps coordinates and preserves already-contained windows; repeated fitting is idempotent. Split path segments before percent-decoding each segment once, preserving encoded `%2F` within IDs. Retain qualified remote/source/configuration context; filter `*` and `unverified` remote query values. Connection mode and federation filter remain independent. DirectServer has `bearer_token: None` before passkey completion and after a target switch; only generation-guarded successful login installs `Some(SecretString)`. The passkey flow is owned by `p8-gpui-plugins-agents-packaging.md`. Shell has eight-section navigation, bounded 64-entry history, profile picker, Cmd/Ctrl+K palette, Cmd/Ctrl+J Ask drawer and dark/light/system themes. Binary parses all `command.md` §7 flags, repeatable import, root and profile options, worker routes, daemon and server options; startup route waits for ownership.

## S5: test matrix

| Input or condition | Expected outcome |
|---|---|
| CRUD `""`, `.`, `..`, `../prod`, `a/b`, `a\\b`, NUL, edge punctuation | InvalidProfileName, no path access or fallback |
| `team.a`; launch ` . `; launch separator | strict valid; default after trim; CLI exit 2 or stored quarantine |
| pre-owner open/hide; shutdown open/hide | route deferred or no-op; no visible window or lock bypass |
| owner open then hide | Regular/visible then Accessory/hidden |
| menu open refresh; 0, 3, 5 failures | deferred single rebuild; warning/overflow 0/0, 3/0, 3/2 |
| oversize/offscreen and contained window | contained in positive work area, preserved if contained, idempotent |
| `#/runs/123?remote=team`, `#/workflows/s/configurations/c/runs/r`, `#/runs/123?remote=*` | retain remote or source/config IDs; wildcard filtered |
| `#/workflows/src`, `#/workflows/src%2F1`, `#/instances`, `#/logs` | source-only detail has no configuration or tab; encoded slash stays in the source ID; Instances and Logs resolve |
| DirectServer before login, successful guarded login, target switch | token None, Some, then None; stale completion cannot install a token |
| stale revision or wrong profile | 409 and no mutation; concurrent actor mutations serialize |
| browser bad Host/Origin/CSRF/profile; machine scoped API key | reject browser failure; machine scope/touch and subscription work without profile header |
| loopback route inventory | app-host routes present; pairing redemption and local key management absent |
| new default profile; explicit starter request | no unconditional packages; requested starters use `noko/*`, `NOKO_*`, no gateway prose |
| disconnect/drop, stream flood, socket ownership failure | tasks cancel, buffers truncate with count, insecure channel exits |

## S6: traceability and verification

Map lifecycle, `ProfileName`, menu, geometry and mutation tests to `formal/NokoSpec/Desktop/GpuiStateMachine.lean` owner-ready, profile safety, deferred rebuild, warning cap, fit and revision theorem families. Qualified route and mode tests cover design §4.1; Phase 9 owns oracle wiring. After implementation run `CARGO_TERM_QUIET=true cargo fmt --all -- --check`, `CARGO_TERM_QUIET=true cargo clippy -p noko-app-core -p noko-desktop -p noko-app --all-targets -- -D warnings`, and `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-app-core -p noko-desktop -p noko-app`; execute macOS and Linux platform tests on respective hosts. Record results and trace IDs.

## Completion Criteria

- [ ] S1–S4 implemented with scoped security and lifecycle invariants.
- [ ] S5 matrix passes on relevant platforms and commands pass.
- [ ] S6 correspondence and differential cases recorded.

## Progress Log

### 2026-11-28
Plan authored; implementation awaits GATE-0 and prerequisite services.
