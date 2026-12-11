# Native GPUI Desktop Application Design (`noko-app`)

This document specifies the architecture, runtime isolation, view inventory, native platform integration, macOS/Linux packaging, and Lean 4 formal specification boundary for **`noko-app`**, the native GPU-accelerated Rust desktop application built on **GPUI** (`D14`, `D17`, `D18`, `D19`, `D20`, `D21`).

`noko-app` replaces both `riela`'s split two-process desktop stack (Swift AppKit menu bar host `Sources/RielaApp` + Rust Tauri v2 WebView shell `web/src-tauri` + SolidJS SPA `web/src`) and `vemna`'s planned Wails v3 / WKWebView desktop host (`p8-desktop-*.md`, `p8-web-carryover.md`).

> **Phase Scope (`D17`, `D21`)**: Wave 8 is strictly a planning and Lean 4 formal specification wave. No production Rust code in `src/` or `crates/`, and no edits to `Cargo.toml`, `mise.toml`, `architecture.md`, `command.md`, `decisions.md`, `AGENTS.md`, or `CLAUDE.md`, occur in this wave.

---

## 1. Goals, Binding Decisions, and Explicit Exclusions

### 1.1 Binding Rulings Applied

| Ruling | Desktop Impact |
|---|---|
| `D12` | Zero occurrences of the word `"gateway"` in window titles, sidebar labels, plugin views, help/usage text, error dialogs, bundle metadata, or Homebrew cask descriptions. |
| `D14` | Desktop binary is `noko-app`; macOS bundle is `Noko.app` (`com.tacogips.noko.app`); Homebrew cask is `noko-app`; env vars use `NOKO_APP_*` with isolated `RIELA_APP_*` composition-root fallbacks; runtime state lives under `~/.noko/nokoapp`. |
| `D15`, `D19` | Idiomatic Rust + GPUI (`Entity<T>`, `Context<T>`, `EventEmitter<E>`, `Render`, `Task<T>`) backed by an isolated `tokio` runtime. No WebView, no Tauri/Wails IPC bridge, no base64 stdio tunneling, no JavaScript/Bun build required to compile or run `noko-app`. |
| `D16` | Standalone macOS Apple CLIs (`noko-apple`, `noko-apple-reader`) are NOT workflow plugins and never appear as workflow plugins in the GPUI Plugins Manager. |
| `D17` | Formal desktop host, navigation, window-fit, menu-deferral, watchdog-panel, plugin-UI, and passkey-launch state machine specified and proved sorry-free in `formal/NokoSpec/Desktop/GpuiStateMachine.lean` before Rust implementation begins. |
| `D18` | First-class **Live Node Stall Watchdog Panel** embedded in the Sessions & Watchdog Monitor view displaying live idle/grace timers, recovery events, redacted handover previews, and guarded operator controls. |
| `D20` | First-class **`herdr`-style Plugins Manager** managing declarative `noko-plugin.toml` manifests (`install`, `link`, `unlink`, `update`, `uninstall`, `enable`, `disable`, pinned action runner, `config-dir` opener, live streaming logs) with zero compile-time coupling to Layer 3 `crates/plugins/*`. |
| `D21` | Never port upstream desktop defects (Tauri bridge size limits, Wails WKWebView transport/pin blockers, Kaiba start-path readiness gate, dead AppKit windows, deleted workflow-editor generation routes, unredacted runtime env values). |

### 1.2 Explicit Exclusions

- **Dead AppKit native windows (`riela` `A9`, 6,976 lines)**: `DaemonWorkflowWindowController*`, `ProfileSelectWindowController`, and AppKit style helpers are not ported; only the pure metadata joiner (`" · "`) carries over to the tray menu model.
- **Legacy native assistant chat (`riela` `A7`) and deleted workflow-editor generation routes (`delta-53f3a229` §2.7)**: `POST /api/v1/workflow-editor/generations`, `WorkflowEditorGenerationStore`, `WorkflowEditorAuthoringRounds`, and bundled `assistant-models.json` are excluded; **Ask Noko** in `draft` mode and `noko-modelcatalog` supersede them.
- **Tauri / Wails WebView shells and stdio JSON/base64 bridge (`riela` `T1`, `A3`; `vemna` `p8-desktop-shell.md` Wails spike)**: Eliminated completely by in-process GPUI + Tokio architecture.
- **`kaiba` and `monja` UI touchpoints (`riela` `A10`, `S10`)**: Excluded completely. The upstream `approvedDaemonWorkflowInstance` readiness hook on every instance start/autostart/import path is replaced deliberately with direct instance resolution.
- **Headless browser access boundary**: `noko-app` still embeds optional `noko-server` when `--start-web-server` or `web-server.json` `is_enabled == true` so remote clients, `noko` CLI `--server`, and passkey browser access remain supported; however, the desktop console itself renders natively in GPUI without embedding a WebView.

---

## 2. Crate Topology and GPUI / Tokio Concurrency Architecture

### 2.1 Layer 6 Crate Partition

```mermaid
flowchart TD
    BAPP["bins/noko-app (thin main.rs: EnvMap, LaunchOptions, tracing)"]
    DESK["crates/desktop/noko-desktop (Layer 6b: GPUI Shell, Views, Entities, Platform Tray/Window)"]
    CORE["crates/app/noko-app-core (Layer 6a: Profiles, OwnerLock, Control/Plugin Sockets, Daemons, RuntimeEnv, Importer)"]
    L5["Layer 5 Services (noko-server, noko-graphql, noko-events, noko-plugin, noko-adapter, noko-bot, noko-ask, noko-modelcatalog, noko-pairing, noko-remote)"]
    L4["Layer 4 Core (noko-runner + D18 Watchdog, noko-workflow, noko-session, noko-store-sqlite, noko-work, noko-registry, noko-pkgmanager, noko-observe, noko-retention)"]

    BAPP --> DESK
    DESK --> CORE
    CORE --> L5
    L5 --> L4
```

- **`bins/noko-app`** (`main.rs`): Snapshots `EnvMap` once, parses `LaunchOptions` via `noko-cliargs`/`clap`, initializes structured logging/redaction, and delegates immediately to `noko_desktop::run(opts, env)`. Zero ambient `std::env::var` in library crates.
- **`crates/app/noko-app-core`** (Layer 6a, shared with `bins/noko` and implemented across Phase 7/8): Owns all UI-free host logic — profile store, appearance & web-server settings, `HostPaths`, single-instance owner lock (`noko-flock`), separated owner operator socket (`control.sock` + `operator/control.secret`) vs plugin-scoped socket (`plugin/plugin-api.sock`), runtime environment snapshot store (`SecretString`-backed, redacted `Debug`/`Display`/`Serialize`), workflow discovery & daemon child supervision (`noko events serve`), instance reload/cancel coordinators, package/workflow importer & GitHub catalog loader, distributed worker controller host, and optimistic `web_revision` serialization.
- **`crates/desktop/noko-desktop`** (Layer 6b): Owns the GPUI application shell, reactive `Entity<T>` domain stores, all native GPUI views, theme tokens, keyboard shortcuts, and thin OS platform adapters (`#[cfg(target_os = "macos")]` tray/login-item/visibleFrame/browser opener; `#[cfg(target_os = "linux")]` Wayland/X11 + StatusNotifierItem/xdg-open adapter).
- **`unsafe_code` boundary (`architecture.md` §1.2)**: `noko-app-core` inherits `unsafe_code = "forbid"`. Only `noko-desktop` overrides `[lints.rust]` to `unsafe_code = "deny"` strictly for narrow, item-scoped `#[cfg(target_os = "macos")]` `#[allow(unsafe_code)]` AppKit/ServiceManagement/NSScreen shims with `// SAFETY:` comments (zero crate-level `#![allow(unsafe_code)]`, zero `unsafe` in pure UI/state modules or Linux code).
- **D20 loose coupling**: Neither `noko-desktop` nor `noko-app-core` depends on any Layer 3 `crates/plugins/*` crate; all plugin discovery, action execution, and log streaming go through `noko-plugin` subprocess contracts.

### 2.2 Strict UI-Thread / Tokio-Runtime Isolation

```mermaid
flowchart LR
    subgraph GPUI["GPUI Main Thread (60/120fps Render Loop - Zero Blocking I/O)"]
        SHELL["WorkspaceShell (Render)"]
        VIEWS["Domain Views (Render)"]
        ENT["Reactive Entities (AppHostEntity, WorkflowsEntity, WatchdogEntity, BotsEntity, AskEntity, PluginsEntity, SettingsEntity)"]
    end

    subgraph BRIDGE["Typed Async Bridge (Bounded Channels + CancellationToken)"]
        CMD["mpsc::Sender<HostCommand> (cap 256) + oneshot Reply"]
        EVT["watch / broadcast / mpsc HostEvent Streams (16ms frame coalescing)"]
    end

    subgraph TOKIO["Dedicated Multi-Thread Tokio Runtime (Owned by noko-app)"]
        HOST["AppHostActor (Single-Owner State + Revision Guard)"]
        RUN["noko-runner + D18 Stall Watchdog"]
        PLG["noko-plugin (Subprocess Actions / Startup / Logs)"]
        SRV["Optional Embedded noko-server (axum + async-graphql)"]
        REM["noko-remote (Paired Server Clients)"]
    end

    SHELL --> VIEWS
    VIEWS --> ENT
    ENT -- "HostCommand" --> CMD --> HOST
    HOST -- "HostEvent" --> EVT --> ENT
    HOST --> RUN
    HOST --> PLG
    HOST --> SRV
    HOST --> REM
```

1. **Zero blocking I/O on the GPUI main thread**: Every SQLite query, filesystem walk (`noko-fsafe`), workflow run, ACP agent stream, plugin subprocess, event listener, and remote GraphQL/HTTP call executes exclusively on the dedicated `tokio::runtime::Runtime` owned by `RuntimeBridge`.
2. **Entity-owned GPUI tasks**: Each GPUI `Entity<T>` spawns its stream-consumer task via `cx.spawn(...)` and stores the returned `gpui::Task<()>` handle on the struct. Dropping an entity or closing a view cancels its subscription automatically—no detached background tasks or leaks.
3. **Single-owner revision serialization (`AppHostActor`)**: Host configuration, profile switching, daemon preference mutations, and server lifecycle transitions run through a single Tokio actor guarding `(active_profile, revision: u64)`. Every mutating `HostCommand` carries `(expected_profile, expected_revision)`; mismatches return `HostUiError::ProfileConflict` or `HostUiError::StaleRevision` without mutating state, preserving the optimistic concurrency guarantees of `riela`'s web API.
4. **Frame-rate-safe backpressure & ring buffers**: High-volume streams (step stdout/ACP deltas, watchdog ticks, plugin logs, bot activity) are coalesced into 16 ms batches before calling `cx.notify()` and stored in bounded ring buffers (default `10_000` lines per session/plugin log viewer, `500` recent activity events per bot, `200` watchdog timeline entries per session) with truncation counters surfaced in the UI.
5. **Retained Embedded HTTP/GraphQL Host vs. Replaced WebView Transport (`p8-app-host-web` Reconciliation)**:
   - **Replaced by Native GPUI (`Replaced-GPUI`)**: The upstream in-process Wails `DesktopHandler()` WebView asset server and deleted `RielaAppWebWorkflowChat.swift` generation routes are NOT ported—the GPUI desktop console talks directly in-process to `AppHostActor` over `HostCommand`/`HostEvent` channels.
   - **Retained in `noko-app-core::host_web` + `noko-server` (`Ported-RustNative`)**: When the optional loopback HTTP server is enabled (`--start-web-server` or `web-server.json` `is_enabled == true`, default `127.0.0.1:19091`, managed by `ServerController` with `ServerState`, `RestartRequired`, and `POST /api/v1/settings/server/open`), `noko-app` mounts the full retained `LoopbackHandler` contract:
     - **Browser-facing router security**: Strict `Host`, `Origin`, constant-time `X-Noko-CSRF`, `X-Noko-Profile`, and optimistic `expectedRevision` (`409 stale_revision` / `profile_conflict`) enforcement.
     - **Machine-client GraphQL path**: `/graphql` accepts API-key-authenticated machine clients (skipping `X-Noko-Profile`, enforcing record-based scope authorization `read | operate | admin` and `touch`, and supporting 25s long-held `botActivity`/`askActivity` subscriptions).
     - **Configuration GraphQL & Executor Chain**: Preserves registry, execution, definition, session control, routines (with `botExists`), Bots, Ask, and synchronous `AssistantConfiguration` (reading catalog models from the bot store without blocking on live model listings).
     - **Disjoint `/api/v1` App-Host Routes**: Mounts instance reload, instance cancel, configured run, instance create/actions/environment, worker settings, `POST /api/v1/settings/server/open`, shared workflow editor handler, and read projections in disjoint route-table order; explicitly does **NOT** mount `/api/v1/pairing/redeem` (owned by `noko serve`) or local API-key administration routes on loopback TCP.

---

## 3. Application Lifecycle, Owner Lock, Window Fit, and Platform Shell

### 3.1 Two-Phase Owner Startup and Shutdown State Machine

`noko-app` preserves `riela`'s single-instance ownership protocol (`RielaAppOwnerLock` / `RielaAppOwnerStartup`) across both macOS and Linux using `noko-fsafe` and `noko-flock`:

1. **Phase A (Pre-Ownership)**:
   - Resolve paths (`--home-root` > `NOKO_APP_HOME` > `RIELA_APP_HOME` > `HOME`; `--app-root` > `NOKO_APP_ROOT` > `RIELA_APP_ROOT` > `<home>/.noko/nokoapp`, with read-only migration notice if `~/.riela/rielaapp` exists and `~/.noko/nokoapp` is absent).
   - Load `appearance-settings.json` (`dark | light | system`; corrupt file quarantined to `.corrupt[-UUID]`).
   - Queue any startup UI route intents (`--open-desktop`, `--open-workflows`, `--open-worker-settings`, `--open-worker-status`) into `pending_launch_route: Option<DesktopRoute>` without opening the main window yet (`window_visible = false`, `activation_policy = .accessory`). Window open/hide actions arriving during `PhaseAInit` or `WaitingOwnerLock` MUST NEVER open the console, acquire ownership, or transition to `OwnerReady`.
   - Attach platform tray (macOS `NSStatusItem` with `.accessory` activation policy; Linux StatusNotifierItem if available) showing `PreOwnership` menu (`Waiting for a local noko CLI operation...` + `Quit`).
   - On the Tokio runtime, open `<app_root>/run` via `noko-fsafe` (`0700`, owner EUID verified, `O_NOFOLLOW`), validate Unix socket path length (`<= 103` bytes on macOS, `<= 107` on Linux), acquire exclusive `noko-flock` on `app.lock`, verify/unlink stale owned `control.sock` (canonical `noko-app-core::HostPaths` layout under `<app_root>/run/control.sock` paired with operator-only `0600` `<app_root>/operator/control.secret`, superseding the shorthand `~/.noko/nokoapp/control.sock` path note in `architecture.md` §3.7), and bind `control.sock` (`0600`, peer UID checked via `LOCAL_PEERCRED` on macOS / `SO_PEERCRED` on Linux) alongside the separate plugin-scoped `<app_root>/plugin/plugin-api.sock` (`D20`, enforcing per-invocation `NOKO_PLUGIN_AUTH_TOKEN` and never exposing owner control operations).
   - Any directory/socket security violation transitions directly to terminal `HostPhase::ChannelInsecure` (`window_visible = false`, `activation_policy = .accessory`), logs a redacted diagnostic, notifies the user, and exits non-zero.
2. **Phase B (Owner Ready)**:
   - Transition to `HostPhase::OwnerReady` (only after `owner_lock_held == true`).
   - Start `noko-retention` scheduler (orphan session reconciliation with initial 60s idle guard + scheduled storage compaction pass).
   - Resolve the active profile strictly through `noko-app-core::ProfileName` (§3.4) before touching `<app_root>/profiles/<profile>`, load `active-profile.json` and `<app_root>/profiles/<profile>/daemon-workflows.json` (quarantining corrupt files to `.corrupt[-UUID]` without losing user backups), and open the profile directory exclusively through `noko-fsafe::Root::open_dir` (`O_NOFOLLOW`, single child component below `<app_root>/profiles`).
   - Discover workflow sources (profile `workflows/` & `packages/`, configured workflow directories, project `.noko/workflows` and `.riela/workflows`), reconcile instances, and start optional embedded `noko-server` (when `--start-web-server` or `web-server.json` `is_enabled == true`, port `1..=65535`, default `19091`).
   - Start distributed controller if `controller.json` is configured.
   - Start enabled `noko-plugin` `[[startup]]` processes and enabled daemon workflow instances (unless `--no-autostart-daemons`), start 2s health/status refresh ticker, process `--import-workflow-or-package`, and if `pending_launch_route` is `Some(route)`, fit and show the main GPUI window at `route` (promoting macOS activation policy to `.regular`) and clear `pending_launch_route`.
3. **Graceful Ordered Shutdown (`OwnerReady -> ShuttingDown -> Terminated`)**:
   - Closing the main GPUI window while in `OwnerReady` hides it and keeps `noko-app` running in the tray (on macOS, restores `.accessory` activation policy so the Dock icon disappears; on Linux without a system tray, closing the main window triggers graceful `Quit`).
   - Explicit `Quit` (menu, `Cmd/Ctrl+Q`, or `SIGTERM`/`SIGINT`) transitions to `HostPhase::ShuttingDown` (immediately setting `window_visible = false`, `activation_policy = .accessory`, and clearing `pending_launch_route`; all subsequent `openWindow` / `hideWindow` actions during `ShuttingDown` or `Terminated` are strict no-ops so the console can never reopen during shutdown) and runs in strict order:
     1. Hide/close GPUI window and cancel UI tasks.
     2. Stop accepting new requests on `control.sock` and `plugin-api.sock`; unlink owned socket files.
     3. Stop embedded `noko-server` (draining active HTTP/GraphQL connections).
     4. Cancel and drain all supervised daemon instances and plugin `[[startup]]` subprocesses (5s grace budget, `SIGTERM` -> `SIGKILL` process group).
     5. Stop distributed controller and flush `noko-telemetry` OTLP buffers (2s cap).
     6. Release `app.lock`, transition to `HostPhase::Terminated`, and exit `0`.
   - A second explicit `Quit` while already in `ShuttingDown` forces immediate termination without hanging.

### 3.2 Native Tray Menu & Deferred Rebuild Controller

The pure `MenuController` state machine (`crates/desktop/noko-desktop/src/menu.rs`, proved in `GpuiStateMachine.lean`) ensures tray updates never disrupt an active user click:

- **`PreOwnership` items**: disabled status line, separator, `Quit`.
- **`OwnerReady` items**:
  1. `Open Console...`
  2. `Launch on Login` (macOS checkmark bound to `SMAppService.mainApp`, plus optional disabled detail line when `requiresApproval` or `notFound`; status read off the main thread with a monotonic generation counter dropping stale reads)
  3. Separator
  4. Disabled summary line: `Run configurations <summary> · Profile <name>`
  5. Up to `3` disabled warning lines (`Warning: <instance>: Failed`), plus `+<N - 3> more failing` when `failed_count > 3`
  6. Separator
  7. `About Noko`
  8. `Quit`
- **Deferred rebuild rule**: While `menu_open == true`, incoming 2s refresh ticks set `rebuild_pending = true` without touching the live menu; `on_menu_close` applies at most one rebuild and clears `rebuild_pending`.

### 3.3 Startup Window Geometry Fitting (`fit_window`)

Before first display, the main window (`1480 x 920` default, `320 x 240` minimum) is clamped strictly inside the target monitor's visible work area (macOS `NSScreen.visibleFrame` excluding menu bar/notch/Dock; Linux monitor work area):

- Pure integer arithmetic (`fit_axis`, `fit_window` in `crates/desktop/noko-desktop/src/fit.rs`, proved in `GpuiStateMachine.lean`): shrinks `inner`/`outer` and `minimum` if larger than available work area, clamps `(x, y)` to `[origin, origin + available - size]`, and leaves any window already contained within the work area untouched.
- Repeated `Open Console` or `--open-workflows`/`--open-desktop` activation navigates to the requested `DesktopRoute`, unminimizes, shows, and focuses the single main window.

### 3.4 Safe Profile Component Contract (`noko-app-core::ProfileName`) and Launch Flags (`command.md` §7)

Every profile reference across CLI launch flags (`--profile`), stored `active-profile.json`, profile CRUD (`createProfile`, `switchProfile`, `removeProfile`), and optimistic `expected_profile` checks MUST pass through the single `noko-app-core::ProfileName` safe single-component validator **before** any path construction beneath `<app_root>/profiles/<profile>` (and every profile directory access runs through `noko-fsafe::Root::open_dir` enforcing `valid_rel` + `O_NOFOLLOW`):

- **Canonical Safe Single-Component Grammar (`ProfileName::parse_strict`)**:
  - Length `1..=64` ASCII bytes.
  - Every byte MUST be in `[A-Za-z0-9._-]` (forbidding `/`, `\`, NUL, whitespace, and non-ASCII control characters).
  - First AND last bytes MUST be ASCII alphanumeric `[A-Za-z0-9]` (forbidding leading or trailing `.`, `-`, `_`, which structurally makes `.`, `..`, `.hidden`, `foo.`, and `-bar` unrepresentable while keeping internal dotted names such as `team.a` valid).
- **Entry-Point Rules**:
  1. **Profile CRUD (`createProfile`, `switchProfile`, `removeProfile`) & `expected_profile` mutation guards**: MUST call `ProfileName::parse_strict(raw)`. Invalid input returns `Err(ProfileError::InvalidProfileName)` BEFORE touching `<app_root>/profiles/` and NEVER silently falls back to `"default"` (preventing an invalid CRUD request from accidentally switching, mutating, or deleting `"default"`).
  2. **Launch flag (`--profile <raw>`) & stored `active-profile.json` load (`ProfileName::resolve_launch_or_stored`)**:
     - First rejects any raw string containing NUL (`\0`) or path separators (`/`, `\`) BEFORE sanitization (`--profile` fails with usage error exit `2`; corrupt `active-profile.json` is quarantined to `active-profile.json.corrupt[-UUID]` and falls back to `"default"`).
     - Otherwise trims outer whitespace, replaces remaining non-`[A-Za-z0-9._-]` characters with `-`, trims leading and trailing `[._-]` characters (matching upstream `RielaAppProfileModels.swift:18-31`), truncates to `<= 64` bytes (re-trimming any trailing `[._-]`), and falls back to `"default"` ONLY if the trimmed result is empty.
     - Every output of `resolve_launch_or_stored` is guaranteed to satisfy `ProfileName::parse_strict`, so it ALWAYS resolves to exactly one direct child directory under `<app_root>/profiles/`.

| Raw Input | `--profile` / `active-profile.json` | Profile CRUD (`create`/`switch`/`remove`) | Resolved Path under `<app_root>/profiles/` |
|---|---|---|---|
| `"team.a"` | `Ok("team.a")` | `Ok("team.a")` | `<app_root>/profiles/team.a` |
| `""` or `"   "` | `Ok("default")` (fallback) | `Err(InvalidProfileName)` (zero mutation) | Launch: `.../default`; CRUD: none |
| `"."` or `".."` | `Ok("default")` (edge-trimmed -> empty -> fallback) | `Err(InvalidProfileName)` (zero mutation) | Launch: `.../default`; CRUD: none (never parent dir) |
| `"../prod"` or `"a/b"` or `"a\\b"` | `--profile`: exit `2` usage error; stored file: quarantine + `"default"` | `Err(InvalidProfileName)` (zero mutation) | Rejected before path construction |

| Flag | Behavior in `noko-app` |
|---|---|
| `--profile <name>` | Selects named profile via `ProfileName::resolve_launch_or_stored` above (rejects `/`, `\`, NUL with exit `2`; edge-trims `[._-]`, fallback `default`; valid dotted names like `team.a` preserved). |
| `--import-workflow-or-package <path>` | Repeatable; imports workflow dir or `.nokopkg`/`.rielapkg` archive on Phase B ready and opens Workflows view with summary toast. |
| `--open-workflows` | Queues `DesktopRoute::Workflows` as `pending_launch_route` and opens main GPUI window upon Phase B `OwnerReady`. |
| `--open-desktop` | Queues foreground window show as `pending_launch_route` upon Phase B `OwnerReady`. |
| `--open-worker-settings`, `--open-worker-status` | Queues `DesktopRoute::Settings { tab: Workers }` as `pending_launch_route` upon Phase B `OwnerReady`. |
| `--no-autostart-daemons` | Suppresses Phase B autostart of daemon workflow instances and plugin `[[startup]]` services. |
| `--project-root <dir>` | Sets default project workspace root. |
| `--home-root <path>`, `--app-root <path>` | Overrides home and desktop app state roots. |
| `--start-web-server` | Starts embedded `noko-server` HTTP/GraphQL listener alongside GPUI. |

---

## 4. Navigation Shell and Complete Native GPUI View Inventory

### 4.1 Workspace Shell, Qualified Routing Contract, and Independent Connection Modes

`WorkspaceShell` renders a persistent 4-region native frame:
- **Navigation Rail** (left, collapsible): 8 primary sections — **Workflows**, **Sessions & Watchdog**, **Command Deck**, **Bots**, **Tasks & Routines**, **Plugins**, **Models & Remotes**, **Settings** (`Cmd/Ctrl+1..8`).
- **Top Header Bar**:
  - **Active Profile Picker**: Lists validated `ProfileName` entries (`default` always present); CRUD uses `ProfileName::parse_strict`.
  - **Direct Desktop Connection Switcher (`DesktopConnectionMode`, independent of Paired Remotes)**: Switches the entire GPUI console backend between `LocalHost` (in-process `noko-app-core`, default) and `DirectServer { origin }` (direct remote `noko serve` URL — replacing `riela/web/src/views/DesktopConnection.tsx` and `riela_remote_request`; see §4.8).
  - **Paired-Remote Federation Switcher (`ActiveRemoteFilter`, independent of Direct Connection)**: Selects `Local | Paired(RemoteName) | AllRemotes` (replacing `RemoteSwitcher.tsx` / `remoteSelection.ts`), passing the `remote` argument on Bots, Models, Providers, Ask, and qualified run/bot routes forwarded server-side by the connected host.
  - **Global Command Palette** (`Cmd/Ctrl+K`), **Watchdog Alert Pill**, and **Ask Noko** toggle (`Cmd/Ctrl+J`).
- **Primary Content Pane**: Active `DesktopRoute` view with bounded back/forward navigation history (`max 64` entries).
- **Collapsible Ask Noko Side Drawer** (right): Persistent across route changes; carries context chips for the currently inspected session, bot, workflow, or Workflow Studio draft.

**Qualified `DesktopRoute` & Deep-Link Mapping (100% Parity with `riela/web/src/routes.ts:1-72`)**:

Every upstream hash route and `NOKO_WEB_RUN_LINK_TEMPLATE` / `RIELA_WEB_RUN_LINK_TEMPLATE` link preserves its full remote and configuration qualification (splitting path segments before percent-decoding once, and discarding wildcard `*` or `unverified` `?remote=` values per `routes.ts:21`):

| Upstream Hash Route (`riela/web/src/routes.ts`) | Native GPUI `DesktopRoute` Variant | Preserved Qualifying Context |
|---|---|---|
| `#/workflows` | `Workflows` | Catalog filter state |
| `#/workflows/{sourceId}` | `WorkflowDetail { source_id, configuration_id: None, tab: None }` | Workflow source ID |
| `#/workflows/{sourceId}/configurations/{configurationId}/{settings\|history\|definition}` | `WorkflowDetail { source_id, configuration_id: Some(id), tab: Some(tab) }` | Source ID + configuration ID + active tab |
| `#/workflows/{sourceId}/configurations/{configurationId}/runs/{sessionId}` | `SessionDetail { session_id, remote: None, source_id: Some(s), configuration_id: Some(c) }` | Source ID + configuration ID + session ID (configuration-scoped run context preserved) |
| `#/runs/{sessionId}[?remote=<name>]` | `SessionDetail { session_id, remote, source_id: None, configuration_id: None }` | Session ID + optional paired `remote` name (`#/runs/123?remote=team` -> `remote: Some("team")`) |
| `#/ops`, `#/ops/runs/{instanceId}/{sessionId}` | `OpsDeck`, `OpsRun { instance_id, session_id }` | Instance ID + session ID |
| `#/bots`, `#/bots/{botId}[?remote=<name>]` | `Bots`, `BotDetail { bot_id, remote }` | Bot ID + optional paired `remote` name |
| `#/models`, `#/instances`, `#/logs`, `#/settings` | `Models`, `Instances`, `Logs`, `Settings { tab }` | Section + optional settings tab (`General \| Server \| Workers \| ApiKeys \| Storage`) |
| (New native routes) | `Sessions`, `WatchdogMonitor`, `TasksRoutines`, `Plugins`, `PluginDetail { plugin_id }`, `Remotes`, `ServerLogin { endpoint }` | Full native `D18`, `D20`, and direct passkey login context |

### 4.2 View 1: Workflows, Registry & Workflow Studio

Covers `riela` `WorkflowsView`, `WorkflowRunConfigurationsView`, `WorkflowDefinitionView`, `WorkflowStudio` (`WorkflowGraphEditor`, `WorkflowFileNodeSettings`, `WorkflowPlacementSettings`, `WorkflowRunControls`, `WorkflowRunInspector`):

- **Workflow Catalog**: Searchable list filterable by scope (`project | user | all`), provenance (`mutable | immutable`), activation (`active | deactivated`), and tags; shows validation badge, digest, and quick-run button.
- **Interactive DAG Graph Viewer & Studio**: Native GPUI canvas rendering steps, local/cross-workflow/dynamic/fanout transitions, loop corridors, and placement badges; node inspector edits prompt templates, tool policies, sandbox settings, placement, and `stallRecovery` overrides (`D18`) with live 3-boundary semantic validation (`noko-workflow::DefaultValidator`).
- **Workflow Authoring with Ask Noko (`draft` mode)**: Opens the Ask Noko drawer pre-bound to the current editable draft; confirming an `applyWorkflow` action in `draft` mode loads the validated proposal into the Studio canvas without mutating the registry until the user explicitly saves.
- **Typed Run Launcher**: Variable form + raw JSON editor, named instance selection/save, optional `--bot <id>` linkage, remote target selection, and collapsible **Stall Recovery Overrides** (`enabled`, `check_interval_seconds`, `stall_threshold_seconds`, `nudge_grace_seconds`, `strategy`, `nudge_prompt`, `max_nudges`, `max_handover_restarts`) pre-validated before session creation.
- **Version History & Marketplace**: Snapshot list, side-by-side canonical diff, one-click restore (`noko-history`), local package/workflow import dialog, and GitHub workflow repository catalog browser.

### 4.3 View 2: Sessions, Command Deck & Live Node Stall Watchdog Panel (`D18`)

Covers `riela` `OpsWorkflowsView`, `OpsScene`, `OpsRunView`, `RunDetailView`, `RunExecutionGraph`, `RunTrace`, `LogsView`, PLUS the new first-class **Live Node Stall Watchdog Panel (`D18`)**:

- **Command Deck (`OpsDeck`)**: Real-time overview of running/recent sessions, daemon instances, active fanout waves, and system health indicators.
- **Session Detail & Trace**:
  - Live execution graph highlighting active/completed/failed/stalled steps and nested child-session tree (`noko-observe` cycle-safe rollup).
  - Timeline waterfall (`RunTrace`) + ring-buffered streaming output & structured backend event viewer (tool calls, messages, stdout/stderr, loop gate verdicts, SARIF findings).
  - Operator controls: `Cancel` (with reason modal), `Rerun from Step` (`--preserve-history` option), `Resume`, `Handover`.
- **Live Node Stall Watchdog Panel (`D18`)**:
  - Dedicated split panel inside `SessionDetail` AND aggregated filterable view (`WatchdogMonitor`) listing every monitored step across all running sessions.
  - **Per-Step Telemetry Row**:
    - Step ID, Node ID, Adapter Kind (`Agent` vs `Stdio`), bound `backend_session_id` status (`Bound` / `Unbound` -> explains whether `Nudge` is eligible or automatically falls back to `Rerun`).
    - Live Health State Badge: `Active` | `Quiet` | `NudgeSent (k / max_nudges)` | `RerunTriggered (r / max_restarts)` | `HandoverRestart (r / max_restarts)` | `StalledExhausted`.
    - Live Progress Bar: `idle_seconds / stall_threshold_seconds` (switches to `idle_since_last_nudge / nudge_grace_seconds` during grace window), plus last backend event timestamp and optional workspace fingerprint delta indicator.
    - Effective Policy Popover: displays resolved `StallRecoveryPolicy` fields alongside their winning precedence source (`request > step > node > defaults > built-in`).
  - **Recovery Event Timeline & Redacted Handover Preview**:
    - Chronological list of `stall_detected`, `stall_nudge_sent`, `stall_rerun_triggered`, `stall_handover_restart`, `stall_exhausted`, and `progress_reset` events.
    - Expandable **Handover Prompt Preview** showing the secret-redacted continuation prompt synthesized by `build_stall_handover_prompt` (`noko-redact` applied prior to UI emission) and clickable links to prior settled `FailureKind::Stalled` attempts.
  - **Guarded Operator Watchdog Actions (Runner-Authoritative Admission, Enforced in `GpuiStateMachine.lean` & `NodeStallWatchdog.lean`)**:
    - **`noko-runner` is the sole authority for manual recovery admission.** Every manual watchdog UI command carries the target `(session_id, step_id, execution_id)` and is revalidated atomically inside `noko-runner` before any side effect:
      1. **Attempt Identity Check**: Target `execution_id` MUST match the live active attempt (`StaleAttempt` rejected with zero side effects).
      2. **Arbitration Precedence**: Strict precedence `parent_cancel > expired_supervisor_deadline > normal_completion > manual_recovery`; if `run_token.is_cancelled()`, step/attempt deadline expired, or the attempt already completed, the manual command is rejected with zero side effects.
      3. **Shared Recovery Policy & Budget Enforcement (No Override)**: Manual recovery NEVER bypasses effective `StallRecoveryPolicy` strategy/budget limits (`Core.NodeStallWatchdog.nudgeEligible` and `shared_restart_cap_invariant`), NEVER exceeds `max_nudges` (including `max_nudges == 0`), and NEVER overrides `max_handover_restarts`.
    - **Send Manual Nudge**: Enabled ONLY when `step_running && attempt_matches_live && !parent_cancelled && !deadline_expired && policy.enabled && policy.strategy == StallStrategy::Nudge && supports_follow_up && consecutive_nudges < max_nudges` (exact alignment with `Core.NodeStallWatchdog.nudgeEligible`). When `max_nudges == 0`, `consecutive_nudges >= max_nudges`, `policy.strategy == StallStrategy::Rerun`, or `supports_follow_up == false`, the button is **disabled** and `noko-runner` unconditionally rejects any manual nudge (`ManualRecoveryError::StrategyIsRerun` / `NudgeBudgetExhausted` / `FollowUpUnavailable`) with zero outbound prompt and zero budget mutation. When admitted, `noko-runner` dispatches through `FollowUpSender` under the **exact same attempt arbitration, progress baseline, and accounting as scheduled nudges**: successful delivery increments `consecutive_nudges` by `+1` (`consecutive_nudges' <= max_nudges`), records `stall_nudge_sent` with the pre-send progress baseline, and arms the `nudge_grace_seconds` timer; delivery failure or delivery-only timeout invokes `Core.NodeStallWatchdog.decideDeliveryFailureAction` (clearing `consecutive_nudges = 0` with zero restart charge if genuine progress arrived during send, otherwise falling back under the shared `handover_restarts < max_handover_restarts` cap).
    - **Trigger Handover Restart**: Enabled ONLY when `step_running && attempt_matches_live && !parent_cancelled && !deadline_expired && policy.enabled && handover_restarts < max_handover_restarts`. When `handover_restarts >= max_handover_restarts`, the button is **disabled** and `noko-runner` unconditionally rejects any manual restart request (`ManualRecoveryError::RestartCapExhausted`) with zero new session creation and zero budget mutation—confirmation dialogs can NEVER override the shared restart cap. When eligible (`handover_restarts < max_handover_restarts`), `noko-runner` cancels and drains the active attempt, settles it non-terminally (`FailureKind::Stalled`, canonical `stall_recovery:handover:restart=<k>:nudges=<n>`), charges **exactly `+1`** against the shared `handover_restarts` budget (`handover_restarts' <= max_handover_restarts`), and launches a fresh session (`SessionMode::New`) with the redacted handover prompt. (Operators wishing to restart work after cap exhaustion must start a new run or invoke explicit `session rerun` outside the exhausted attempt's watchdog budget.)
    - **Cancel Run**: Delegates to operator cancellation latch (`parent_cancel` highest precedence).

### 4.4 View 3: Bots Board, Activity, Memory, Jobs & Suggestions

Covers 100% of `riela` `web/src/bots/*` (`delta-53f3a229` §2.1-§2.3):

- **5-Lane Bot Board**: `Needs you`, `In progress`, `Waiting`, `Planned`, `Closed` (with workspace grouping toggle, pin/unpin, drag/keyboard manual reorder, snooze picker, settle/unsettle, pause/resume toggle, create/edit/remove bot).
- **Interactive Permission Approval Cards**: Surfaces pending `activity_requests` in the `Needs you` lane and Bot Detail header with live countdown against `permission_wait_ms`, explicit offered option buttons, and `Decline`; button locks immediately after dispatch to enforce single-resolution semantics.
- **Live Bot Activity Stream**: Real-time subscription to `activity_events` (tool calls, plans, thoughts, messages, usage, subagents) with `acp` vs `session` source badge.
- **Bot Memory Editor (`bot-<id>`)**: Native Markdown editor for `## Instructions` / `## Notes`, live diff view against previous change set, change history list, one-click undo, export to file, and feedback capture from finished sessions/tasks.
- **Bot Jobs & Suggestions**: Displays `upkeep` (nightly/weekly/off) and read-only `look-around` schedules, manual `Run Now`, job run history, and open suggestions (`Accept`, `Accept & Run`, `Dismiss`).

### 4.5 View 4: Ask Noko Conversational Drawer

Covers 100% of `riela` `web/src/ask/*` (`delta-53f3a229` §2.6):

- Multi-conversation switcher, streaming assistant transcript, budget indicator (`turns / 50`, `tool_calls / 400`), collapsible inline tool-call cards (showing redacted inputs/outputs for the 16 read + 2 proposal tools), clickable entity chips routing directly into GPUI views, and **Confirmed Action Cards** for all 5 action kinds (`stopSession`, `rerunSession`, `answerBotRequest`, `setBotPaused`, `applyWorkflow`) with live 24h expiration countdown, confirm-time live re-validation error display, and `Confirm` / `Dismiss` buttons.

### 4.6 View 5: Tasks, Events, Routines & Daemon Instances

Covers `riela` `InstancesView`, `instanceEditorState`, `RielaWork`, `RielaEvents`, `RielaRoutine`:

- **Work Runtime Tasks**: Filterable list of intents/tasks/attempts/leases/handovers/takeovers/questions with inline `Accept`/`Reject`/`Rerun`/`Cancel` decision controls and question answering.
- **Routines & Event Sources**: Cron schedule viewer (showing human-readable 6-field schedule, timezone, next/previous fire, `OverlapPolicy` badge `Skip | CancelRunning | Queue | Concurrent`), enable/disable/complete actions, native event source status (`cron`, `file-change`, `telegram`, `discord`, `slack`, `matrix`, supervised `webhooky`), and event receipt/replay viewer.
- **Daemon Instances**: Run configurations list with live status (`Running`, `Starting`, `Reloading`, `Stopped`, `Failed`, `Stopping`, `Needs Source`), actions (`Start`, `Stop`, `Restart`, `Reload`, `Cancel`, `Enable at Launch`, `Reload Environment`), `.env` & runtime-environment readiness table showing **variable names and `set/unset` status ONLY—never values**.

### 4.7 View 6: `herdr`-Style Plugins Manager, Unified Catalog & Download Screen (`D20`, `D23`)

First-class native management UI for `noko-plugin` (`noko-plugin.toml` manifests) using one unified package model for both default official plugins (pre-listed from the built-in default catalog) and custom/third-party plugins:

- **Search & Filter Bar**:
  - Live search input matching plugin ID, description, `[[commands]]` names (e.g. `x-reader`), and `workflow_ids`, backed by the same catalog index as `noko plugin search`.
  - Filter chips: `All`, `Installed`, `Available` (catalog entries not yet downloaded), `Linked`, and `CLI Commands (cmd)`, plus `Refresh Catalog` and `Plugin Exec Settings` shortcut button.
- **Unified Plugin Catalog Table**: Lists all default catalog plugins, custom registry plugins, and user/project installed or linked plugins with ID, version, `min_noko_version` compatibility badge, source badge (`Default Catalog` / `Custom Registry` / `Local` / `Linked`), install state (`Available` / `Downloading` / `Verifying SHA-256` / `Installed` / `Linked` / `Failed`), platform compatibility (`macos` / `linux`), `CLI (cmd)` badge listing declared `[[commands]]` names (or `No CLI`), `Enabled` toggle (for installed/linked plugins), `[[startup]]` process indicator, and declared action/command/event counts.
- **Download & Install Screen (Modal / Drawer)**:
  - Clicking `Download` on any `Available` plugin (default or custom registry) opens the **Plugin Download & Verify** modal displaying: plugin metadata, platform compatibility, manifest preview (`[[actions]]`, `[[commands]]`, pinned `executable`s, `host_scopes`), expected SHA-256 digest, live progress (`Downloading` -> `Verifying SHA-256` -> `Atomic Install` -> `Installed`), `Cancel` button (aborts transfer and cleans staging temp dir), and fail-closed error/retry banner on checksum mismatch or offline failure.
  - `Install from Source` tab (local directory picker, archive `.tar.gz`/`.zip`, or git URL; displays parsed `noko-plugin.toml` manifest preview including declared `executable`s and `host_scopes` before confirming; optional `--no-build` checkbox).
  - `Link Local Directory` (for plugin development; zero copy) and `Unlink` (explicitly states source directory is preserved untouched).
  - `Update` (disabled for `Linked` and `Available` plugins, matching `PluginSystem.lean`), `Uninstall` (optional `--purge-state` checkbox; cataloged plugins return cleanly to `Available`), and `Enable / Disable` switch.
- **Action & Command Runner Pane**:
  - Lists every `[[actions]]` entry in the selected plugin's `noko-plugin.toml`, displaying its manifest-pinned tier `executable` (read-only), `workflow_ids`, and `host_scopes`. Provides a typed form for JSON variables/config/sandbox mode/args and executes `noko-plugin` bounded subprocesses with live streaming stdout/stderr and a `Cancel` button (user inputs can never select an alternate executable or escalate `host_scopes`).
  - Lists every `[[commands]]` entry (`D23`) with its `noko plugin exec <name>` invocation, read-only pinned `executable`, and a live `Denied by config` badge if matched by `[plugin.exec].denied_commands`; allows running the command with arguments (triggering the verified download prompt if `Available` and `auto_install` is enabled, and enforcing `[plugin.exec]` denylist and sandbox policy in the service layer).
- **Config Directory & Live Logs**:
  - `Open Config Dir` button creates/opens `NOKO_PLUGIN_CONFIG_DIR` (`0700`) in Finder / desktop file manager without displaying secret files inside the UI.
  - Live structured log viewer (`[[startup]]`, `[[actions]]`, `[[commands]]`, `[[events]]`) with follow toggle, filter by action/command/severity, and bounded ring buffer (`10_000` lines).
- **LocalHost-Only Host Boundary (`DirectServer` Isolation)**: Plugin lifecycle, catalog download, registry enrollment, `Open Config Dir`, and `[plugin.exec]` settings are **local-host operator operations (`DesktopConnectionMode::LocalHost` only)** and are explicitly disabled/hidden in `DirectServer` mode. Pending downloads and settings saves are bound to `(host, profile, scope, revision, request_id)`; switching host/profile/target invalidates in-flight callbacks and rejects stale saves.
- **D16 Standalone Apple Boundary Banner**: Notes clearly that standalone macOS Apple utilities (`noko-apple`, `noko-apple-reader`) are CLI-only tools per `D16` and cannot be installed as workflow plugins.

### 4.8 View 7: Models, Providers, Remotes, Pairing & Settings

Covers `riela` `ModelsView`, `RemoteSwitcher`, `SettingsView`, `APIKeySettings`, `WorkerSettings`, `DesktopConnection`, `ServerLoginView`, `QRCode`:

- **Models & Providers**: Merged catalog (bundled + provider-reported + custom), provider instance CRUD (`id`, `driver`, `label`, `account`, `provider_name`, `provider_proxy`, `api_key_env` name only, `custom_models`), passive `Refresh` health probe.
- **Direct Desktop Server Connection vs. Paired Remotes (`DesktopConnectionMode` vs. `ActiveRemoteFilter`)**:
  - **Direct Desktop Server Connection (`DesktopConnectionMode`)** (replaces `DesktopConnection.tsx`, `ServerLoginView.tsx`, `riela_remote_request`, and `riela_open_passkey_login`):
    - Controlled from the Top Header Bar connection menu and Settings -> Connection.
    - `DesktopConnectionMode::LocalHost` (default): executes directly against in-process `noko-app-core`.
    - `DesktopConnectionMode::DirectServer { origin, bearer_token: Option<SecretString> }`: points the entire GPUI console transport directly at a remote `noko serve` HTTPS (or loopback HTTP) origin validated strictly (no userinfo, path `/`, no query/fragment, redirects refused, header allowlist `authorization`/`content-type`/`accept`/`x-noko-csrf`/`x-noko-profile`, zero cookies forwarded, 8 MiB request / 24 MiB response caps, 15s connect / 120s total timeout supporting 25s `botActivity`/`askActivity` long-polls). Switching connection mode clears any in-memory bearer token and reloads all GPUI view entities against the new target.
    - **System-Browser Passkey Device Exchange (`DesktopRoute::ServerLogin { endpoint }`, bound to Wave 7 `noko-server` & upstream `RielaPasskeyService+Desktop.swift` / `ServerLoginView.tsx`)**:
      1. **Start (`POST /api/v1/auth/device/start`, body `{}`)**: Server mints and returns `{ "deviceID": <43-char base64url>, "deviceSecret": <secret>, "code": <8-char uppercase confirmation code>, "verificationURL": "<origin>/#/auth/device/<deviceID>" }` (300s TTL; server stores only `SHA-256(deviceSecret)`).
      2. **Desktop-Held Pending Credentials (`PendingDeviceLogin`)**: `noko-app` validates the origin (`https://` or loopback `http://`, no userinfo/query/fragment) and exact 43-char `[A-Za-z0-9_-]` `device_id`, advances a monotonic `login_generation: u64`, and stores `{ generation, origin, device_id, device_secret: SecretString, confirmation_code, expires_at, cancel_token }` **strictly in zeroized process memory**. `device_secret` is NEVER persisted to disk, NEVER written to logs, and NEVER embedded in the browser URL.
      3. **Code Comparison & Browser Launch**: `ServerLogin` displays `"Confirm this code in your browser:"` with the 8-char `confirmation_code`, `"Waiting for Passkey sign-in..."`, `"Open browser again"`, and `"Cancel"`, and launches ONLY `<origin>/#/auth/device/<device_id>` in the system browser (`/usr/bin/open` on macOS, `xdg-open` on Linux).
      4. **Bounded Pending Polling (`POST /api/v1/auth/device/poll`, body `{"deviceID": <id>, "deviceSecret": <secret>}`)**: Polls every `1500 ms` (bounded by the 300s server TTL and `cancel_token`), authenticating with the desktop-held `(device_id, device_secret)` pair:
         - `{"status": "pending"}` -> schedules next poll tick while `now < expires_at` and generation still matches;
         - `{"token": "<bearer>", ...}` -> ONLY if `login_generation` and target `origin` still match the active `DirectServer` target (preventing stale sign-in completion after cancel or target switch), atomically zeroizes and drops `PendingDeviceLogin`, installs `bearer_token: Some(SecretString)` in `DesktopConnectionMode::DirectServer`, attaches `Authorization: Bearer <token>` and `Origin: <origin>` on subsequent requests, and navigates out of `ServerLogin` to reload views;
         - Expired / HTTP error -> surfaces error in `ServerLogin`, aborts polling, and zeroizes/clears `PendingDeviceLogin`.
      5. **Cancellation & Target-Switch Cleanup (`POST /api/v1/auth/device/cancel`, body `{"deviceID": <id>, "deviceSecret": <secret>}`)**: Triggered immediately on clicking `Cancel`, leaving/unmounting `ServerLogin`, `Quit`, or switching `DesktopConnectionMode` / target `origin`. Cancels the poll `cancel_token`, increments `login_generation` (so any in-flight poll response is dropped), fires best-effort `POST /api/v1/auth/device/cancel` with `(device_id, device_secret)`, and zeroizes/discards `PendingDeviceLogin` (plus any prior `bearer_token` on connection target switch).
    - Local-only desktop features (local daemon process management, local API-key file administration) are explicitly hidden/disabled while in `DirectServer` mode.
  - **Paired-Remote Federation (`ActiveRemoteFilter` via `noko-remote`, orthogonal to `DesktopConnectionMode`)**:
    - Manages paired servers enrolled via single-use `rp1.*` pairing codes (`Pair Remote` form, `remotes` list with `name`, `address`, `server_id`, `verified` badge, `last_seen`, `Use` / `Remove`).
    - Selecting a paired remote (`ActiveRemoteFilter::Paired(name)` or `?remote=<name>` on a route) forwards GraphQL queries server-side through the currently connected host using the host's paired-remote registry (`noko-remote`, enforcing Wave 7 `U-P7-12` positive `server_id` verification and paired anti-re-forwarding), without changing `DesktopConnectionMode`.
    - `Mint Pairing Code` panel (available in `LocalHost` mode when local server is active): address validation feedback (HTTPS or private-IP HTTP only), scope selector (`read | operate | admin`), native GPUI QR code canvas + copyable code + 10-minute expiry timer (secret zeroized on dismiss, never written to logs), and active pairing grants table with `Revoke`.
- **Settings**:
  - Appearance (`Dark | Light | System`), Profile management (`Create | Switch | Remove` strictly validated via `ProfileName::parse_strict` — never silently mutating `"default"` on invalid input), Workflow directories & storage path.
  - **Plugin Execution & Catalog Settings (`[plugin.exec]`, `D23`)**:
    - `Denied Commands` editor (`denied_commands`): Add/remove whole command names (e.g. `x-writer`) or subcommand paths (e.g. `x-reader digest`) in user config (`~/.noko/config.toml`), with read-only display of any project `.noko/config.toml` denials (clearly indicating monotonic restriction: project config can only add denials and never relax user denials).
    - `Sandbox plugin exec` switch (default `On`): Allows user/operator config to disable sandboxing for interactive `noko plugin exec` with a clear warning banner that workflow `[[actions]]`/`[[events]]`/`[[startup]]`/`[[build]]` remain unconditionally sandboxed and project config can never disable sandboxing.
    - `Auto-install on first exec` switch (default `On`): Controls whether `noko plugin exec` automatically downloads `Available` catalog plugins on demand.
    - `Plugin Registries`: Lists the built-in `default` catalog (read-only) plus custom plugin registries (`Add` / `Remove` / `Refresh`).
  - Embedded HTTP/GraphQL Server controls (`Enable/Disable`, port `1..=65535`, `Restart Required` badge, `Open in Browser`).
  - Distributed Worker Controller settings (`controller.json` editor, Start/Stop, connected workers table with capacity/leases).
  - Local API Keys (`Create` with scope `read | operate | admin` displaying token once; `Revoke`).
  - Storage & Retention Diagnostics (`doctor storage` top consumers, dry-run/apply `storage compact` and `gc`).

---

## 5. Distribution, Native Packaging, and Homebrew Cask (`D14`)

### 5.1 macOS App Bundle Layout (`Noko.app`)

`noko-app` ships as a single self-contained, hand-assembled macOS application bundle (no Tauri helper app, no Wails bundler, no Swift runtime bundles):

```text
Noko.app/
└── Contents/
    ├── Info.plist                 # Rendered from packaging/desktop/Info.plist.tmpl
    ├── MacOS/
    │   ├── noko-app               # Native GPUI desktop binary (darwin-arm64)
    │   └── noko                   # Bundled primary CLI for child events/plugin execution
    └── Resources/
        └── NokoAppIcon.icns       # Generated at build time via sips + iconutil
```

- **Bundle Metadata (`packaging/desktop/bundle.toml`)**:
  - `bundle_name = "Noko.app"`, `executable = "noko-app"`, `cli_executable = "noko"`, `bundle_id = "com.tacogips.noko.app"`, `display_name = "Noko"`, `min_macos = "14.0"`, `icon_name = "NokoAppIcon"`, `cask = "noko-app"`, `dmg_name = "noko-app-{version}-{target}.dmg"`, `notary_profile = "noko-release"`.
- **`Info.plist` Keys**: `CFBundleExecutable = noko-app`, `CFBundleIdentifier = com.tacogips.noko.app`, `CFBundleName/DisplayName = Noko`, `LSMinimumSystemVersion = 14.0`, `LSUIElement = true`, `NSHighResolutionCapable = true`, `CFBundleShortVersionString` (semver with `-`/`+` suffix stripped), and all 8 TCC `NS*UsageDescription` strings (`AppleEvents`, `Contacts`, `Calendars`, `CalendarsFullAccess`, `Reminders`, `RemindersFullAccess`, `Microphone`, `SpeechRecognition`) worded for `Noko` (because macOS attributes child process TCC prompts to the parent app bundle).
- **Signing, Notarization & Cask (`noko-app`, `D14`)**:
  - Entitlements start minimal (Hardened Runtime only; no WebKit JIT or unsigned-executable-memory entitlements needed without WebView!).
  - Inside-out signing order: `Noko.app/Contents/MacOS/noko` -> `Noko.app/Contents/MacOS/noko-app` -> `Noko.app` (`codesign --options runtime --timestamp`) -> zip & `notarytool` -> `stapler` -> `hdiutil` DMG -> sign & notarize DMG -> `stapler` -> `spctl --assess` -> `.sha256`.
  - Rendered `Casks/noko-app.rb` (via `noko-release-units`): `cask "noko-app"`, `arch arm:`, `depends_on macos: :sonoma`, `app "Noko.app"`, `binary "#{appdir}/Noko.app/Contents/MacOS/noko"`, D12-clean description `"Native GPUI desktop application for noko"`, and caveat pointing CLI-only users to `brew install tacogips/tap/noko`.
  - Dry-run packaging test mode (`NOKO_PACKAGING_DRY_RUN=1`) asserts exact signing/notarization command ordering without requiring Apple credentials in CI.

### 5.2 Linux Native Desktop Packaging

- Builds natively on `linux-arm64` and `linux-x64` using GPUI's Vulkan/Blade backend (Wayland/X11) with zero macOS `objc2`/AppKit code compiled (`#[cfg(target_os = "macos")]` gated cleanly).
- Ships as `noko-app-<version>-linux-{arm64,x64}.tar.gz` containing `bin/noko-app`, `share/applications/noko-app.desktop`, and `share/icons/hicolor/512x512/apps/noko-app.png`.

---

## 6. Lean 4 Formal Specification (`formal/NokoSpec/Desktop/GpuiStateMachine.lean`)

Wired via `formal/NokoSpec/Desktop.lean` and `formal/NokoSpec.lean`. Compiles cleanly under Lean 4.36.0 (`-DwarningAsError=true`), zero `sorry`, zero `admit` (and avoid naming any function `admit`), Lean core + `Std` only, importing `NokoSpec.Core.NodeStallWatchdog` so the desktop watchdog panel projection binds directly to D18's proved `StallAction` / `StallStrategy` definitions.

### 6.1 Executable Domain Model

1. **Host Lifecycle, Deferred Launch Route & Activation Policy**:
   - `HostPhase := phaseAInit | waitingOwnerLock | channelInsecure | ownerReady | shuttingDown | terminated`
   - `ActivationPolicy := accessory | regular`
   - `HostState { phase, ownerLockHeld, windowVisible, activationPolicy, pendingLaunchOpen : Bool, menuOpen, menuRebuildPending, failedInstances, activeProfile, revision, serverRunning }`
   - `HostAction := lockAcquired | lockSecurityFailed | openWindow | hideWindow | requestMenuRebuild | openMenu | closeMenu | requestQuit | shutdownDrained | forceQuit`
   - `stepHost : HostState -> HostAction -> HostState`:
     - In `phaseAInit` / `waitingOwnerLock`: `openWindow` sets `pendingLaunchOpen := true` while keeping `windowVisible = false`, `activationPolicy = .accessory`, and `phase` unchanged; `hideWindow` is a no-op; `lockAcquired` transitions to `ownerReady` with `ownerLockHeld := true`, opening the window (`windowVisible := true, activationPolicy := .regular`) iff `pendingLaunchOpen = true`, and clearing `pendingLaunchOpen := false`.
     - In `ownerReady`: `openWindow` sets `windowVisible := true, activationPolicy := .regular`; `hideWindow` sets `windowVisible := false, activationPolicy := .accessory` (preserving `phase = .ownerReady`); `requestQuit` enters `shuttingDown` with `windowVisible := false, activationPolicy := .accessory, pendingLaunchOpen := false`.
     - In `shuttingDown`, `channelInsecure`, `terminated`: `openWindow` and `hideWindow` are strict no-ops (preserving `phase`, `ownerLockHeld`, `windowVisible = false`, `activationPolicy = .accessory`).
2. **Safe Profile Component Contract (`ProfileName`)**:
   - `validProfileName (s : String) : Bool` (length `1..=64`, all chars ASCII `[A-Za-z0-9._-]`, first and last chars ASCII alphanumeric `[A-Za-z0-9]`; rejects empty, `.`, `..`, `/`, `\`, NUL, leading/trailing punctuation; accepts dotted names like `"team.a"`).
   - `resolveLaunchProfile (raw : String) : Except ProfileError String` (rejects `/`, `\`, NUL; otherwise trims whitespace and edge `[._-]` and falls back to `"default"` if empty).
   - `applyProfileCrud (raw : String) (st : HostState) : Except ProfileError HostState` (requires `validProfileName raw = true`; never falls back to `"default"`).
3. **Window Geometry Clamping**:
   - `WindowRect { x, y : Int, w, h : Nat }`, `WindowBounds { x, y : Int, w, h, minW, minH : Nat }`
   - `fitAxis (pos origin : Int) (avail size : Nat) : Int`
   - `fitWindow (workArea : WindowRect) (win : WindowBounds) : WindowBounds`
4. **Tray Menu Projection**:
   - `MenuModel { ownerReady : Bool, warningCount : Nat, overflowCount : Nat, hasQuit : Bool }`
   - `buildMenuModel (st : HostState) : MenuModel` (caps individual warning rows at `3`, sets `overflowCount = failedInstances - 3` when `failedInstances > 3`).
5. **Qualified Navigation, Connection Mode & Optimistic Revision Guard**:
   - `DesktopSection := workflows | sessions | opsDeck | bots | tasksRoutines | plugins | modelsRemotes | settings`
   - `ConnectionMode := localHost | directServer (origin : String)`
   - `RouteContext { sessionId : String, remote : Option String, sourceId : Option String, configurationId : Option String }`
   - `applyProfiledMutation (expectedProfile : String) (expectedRevision : Nat) (st : HostState) : Except MutationError HostState`
6. **Live Node Stall Watchdog UI & Runner-Authoritative Recovery Guard (`D18`, importing `NokoSpec.Core.NodeStallWatchdog`)**:
   - `WatchdogBadge := active | quiet | nudgeSent | rerunTriggered | handoverRestart | stalledExhausted`
   - `WatchdogPanelInput { stepRunning, attemptMatchesLive, parentCancelled, deadlineExpired, policyEnabled : Bool, strategy : NokoSpec.Core.NodeStallWatchdog.StallStrategy, supportsFollowUp : Bool, consecutiveNudges, maxNudges, handoverRestarts, maxHandoverRestarts : Nat, lastEventStalled : Bool }`
   - `ManualWatchdogReject := notRunning | staleAttempt | parentCancelled | deadlineExpired | watchdogDisabled | strategyIsRerun | followUpUnavailable | nudgeBudgetExhausted | restartCapExhausted`
   - `decideManualNudge : WatchdogPanelInput -> Except ManualWatchdogReject Nat` (returns incremented `consecutiveNudges + 1` iff `stepRunning ∧ attemptMatchesLive ∧ ¬parentCancelled ∧ ¬deadlineExpired ∧ policyEnabled ∧ strategy = .nudge ∧ supportsFollowUp ∧ consecutiveNudges < maxNudges`, matching `Core.NodeStallWatchdog.nudgeEligible`; unconditionally rejects `maxNudges = 0`, `consecutiveNudges ≥ maxNudges`, `strategy = .rerun`, and `supportsFollowUp = false` with zero budget mutation).
   - `decideManualHandoverRestart : WatchdogPanelInput -> Except ManualWatchdogReject Nat` (returns incremented `handoverRestarts + 1` iff `stepRunning ∧ attemptMatchesLive ∧ ¬parentCancelled ∧ ¬deadlineExpired ∧ policyEnabled ∧ handoverRestarts < maxHandoverRestarts`; unconditionally rejects when `handoverRestarts ≥ maxHandoverRestarts`, with zero override).
   - `projectWatchdogBadge : WatchdogPanelInput -> WatchdogBadge`
7. **Plugins Manager, Download & Exec UI Security Guard (`D16`, `D20`, `D23`)**:
   - `UiPluginOp := install | link | unlink | update | uninstall | enable | disable | runAction`
   - `UiPluginState { isApple : Bool, isLinked : Bool, enabled : Bool, pinnedExecutable : String }`
   - `validateUiPluginOp : UiPluginState -> UiPluginOp -> String -> Except UiPluginError UiPluginOutcome` (rejects Apple `D16`, rejects `update` on `Linked`, ensures `unlink` sets `deleteSourceDir = false`, ensures `runAction` always returns `pinnedExecutable` independent of user arguments).
   - `UiDownloadState` guarded `Available -> Downloading -> Verifying -> Committing -> Installed` state machine keyed by `(requestId, targetHost)` (`startUiDownload`, `advanceToVerifying`, `advanceToCommitting`, `finishUiDownload`, `cancelUiDownload`) ensuring Apple `D16` rejection, trust+digest+commit-receipt verification, inability to cancel an already `Installed` plugin, and stale-callback rejection after cancel/retry/target switch.
   - `validateUiPluginExec` ensuring Apple `D16` rejection, `supportsCmd` opt-in, `[plugin.exec]` config denial agreement, `enabled` requirement, and immutable `pinnedExecutable` binding regardless of caller arguments.
8. **Direct Server Passkey Launch & Device-Exchange Lifecycle Guard**:
   - `PasskeyOrigin { isHttps, isLoopback, hasUserinfo : Bool }`, `validatePasskeyLaunch : PasskeyOrigin -> Nat -> Bool -> Bool` (requires `(isHttps ∨ isLoopback) ∧ ¬hasUserinfo`, exact 43-char length, and valid base64url alphabet).
   - `PendingDeviceLogin { generation : Nat, origin : String, hasDeviceSecret : Bool }`, `PasskeySessionState { targetOrigin : String, generation : Nat, pending : Option PendingDeviceLogin, hasBearerToken : Bool }`
   - `cancelPasskeyLogin`, `switchDirectServerTarget`, `completePasskeyPoll (pollGen : Nat) (pollOrigin : String) (st : PasskeySessionState) : PasskeySessionState` (installs bearer token and clears `pending` iff `pending` exists with matching `pollGen = st.generation ∧ pollOrigin = st.targetOrigin ∧ hasDeviceSecret = true`; cancel and target switch discard `pending` and increment `generation` so any stale poll is ignored).

### 6.2 Mandatory Substantive Theorems

1. `ownerReady_requires_ownerLock`: Starting from `initialHostState`, any reachable state with `st.phase = .ownerReady` satisfies `st.ownerLockHeld = true`.
2. `channelInsecure_and_terminated_absorbing`: Neither `channelInsecure` nor `terminated` transitions to `ownerReady` under any `HostAction`.
3. `graceful_quit_transitions_through_shuttingDown`: From `ownerReady`, `requestQuit` enters `shuttingDown` with `windowVisible = false` and `activationPolicy = .accessory`, and `shutdownDrained` enters `terminated` releasing `ownerLockHeld = false`.
4. `activation_policy_tracks_window_visibility`: Scoped strictly to `st.phase = .ownerReady`:
   - `openWindow` yields `windowVisible = true ∧ activationPolicy = .regular ∧ phase = .ownerReady`;
   - `hideWindow` yields `windowVisible = false ∧ activationPolicy = .accessory ∧ phase = .ownerReady`.
5. `window_actions_blocked_outside_owner_ready`: For any state with `st.phase ∈ {.phaseAInit, .waitingOwnerLock, .channelInsecure, .shuttingDown, .terminated}` and `st.windowVisible = false ∧ st.activationPolicy = .accessory`, neither `openWindow` nor `hideWindow` changes `phase`, `ownerLockHeld`, `windowVisible` (remains `false`), or `activationPolicy` (remains `.accessory`) — proving window actions can never acquire ownership, transition `waitingOwnerLock` to `ownerReady`, or reopen the console during `shuttingDown`.
6. `profile_name_safety_and_crud_no_fallback`: `validProfileName "." = false`, `validProfileName ".." = false`, `validProfileName "" = false`, `validProfileName "../prod" = false`, `validProfileName "a/b" = false`, `validProfileName "team.a" = true`, and `applyProfileCrud` rejects every invalid input without mutating `st` or falling back to `"default"`.
7. `menu_rebuild_deferred_while_open`: When `st.menuOpen = true`, `stepHost st .requestMenuRebuild` sets `menuRebuildPending = true` without applying a rebuild, and `stepHost ... .closeMenu` clears `menuOpen = false` and `menuRebuildPending = false`.
8. `menu_warning_rows_bounded`: For every `st`, `(buildMenuModel st).warningCount ≤ 3` and `(buildMenuModel st).warningCount + (buildMenuModel st).overflowCount = if st.phase == .ownerReady then st.failedInstances else 0`.
9. `fit_window_contained_in_work_area` & `fit_window_preserves_contained`: Whenever `workArea.w > 0 ∧ workArea.h > 0`, `fitWindow` clamps strictly within `workArea` and leaves any already-contained window unchanged.
10. `mutation_rejects_stale_revision_or_profile`: Mismatched `expectedProfile` or `expectedRevision` returns `.error`, and successful `applyProfiledMutation` increments `st.revision` by exactly `1`.
11. `manual_nudge_and_handover_restart_respect_cap_and_precedence`:
    - `decideManualNudge inp` returns `.error` whenever `inp.maxNudges = 0`, `inp.consecutiveNudges ≥ inp.maxNudges`, `inp.strategy = .rerun`, `inp.supportsFollowUp = false`, `inp.policyEnabled = false`, `inp.parentCancelled = true`, `inp.deadlineExpired = true`, `inp.attemptMatchesLive = false`, or `inp.stepRunning = false`; and whenever `decideManualNudge inp = .ok nextNudges`, `nextNudges = inp.consecutiveNudges + 1 ∧ nextNudges ≤ inp.maxNudges ∧ inp.strategy = .nudge ∧ inp.supportsFollowUp = true` (matching `Core.NodeStallWatchdog.nudgeEligible` and `bounded_nudges_invariant`);
    - `decideManualHandoverRestart inp` ALWAYS returns `.error` when `inp.handoverRestarts ≥ inp.maxHandoverRestarts` (explicitly including `inp.handoverRestarts = inp.maxHandoverRestarts`), when `inp.parentCancelled = true`, when `inp.deadlineExpired = true`, when `inp.attemptMatchesLive = false`, or when `inp.stepRunning = false`; and whenever `decideManualHandoverRestart inp = .ok nextRestarts`, `nextRestarts = inp.handoverRestarts + 1 ∧ nextRestarts ≤ inp.maxHandoverRestarts` (preserving `NodeStallWatchdog.shared_restart_cap_invariant`).
12. `plugin_ui_enforces_d16_and_d20`: `isApple = true` is rejected for every `UiPluginOp`; `unlink` always yields `deleteSourceDir = false`; `runAction` always binds `pinnedExecutable` regardless of caller arguments.
13. `passkey_launch_requires_safe_origin_and_43_chars`: `validatePasskeyLaunch orig len charsOk = true` implies `(orig.isHttps = true ∨ orig.isLoopback = true) ∧ orig.hasUserinfo = false ∧ len = 43 ∧ charsOk = true`.
14. `passkey_login_cancel_and_switch_discard_pending_and_block_stale_token`: Calling `cancelPasskeyLogin` or `switchDirectServerTarget` clears `pending = none` (zeroizing `deviceSecret`), increments `generation` (and `switchDirectServerTarget` clears `hasBearerToken = false`), and any subsequent `completePasskeyPoll` carrying a prior `generation` or non-matching `origin` leaves `st` unchanged without installing a bearer token.

---

## 7. Phase 8 Implementation Plan Partitioning

Visual design (tokens, top-bar pill navigation, Bento `OpsDeck` grammar, `canvas()` chart primitives, Live Cards, per-view styling) is specified in [design-gui-visual-system.md](design-gui-visual-system.md); `p8-gpui-shell-navigation.md` owns `theme/` and `components/pill_nav.rs`, `p8-gpui-workflow-watchdog-views.md` owns `components/{bento_card,charts}.rs`, `theme/aura.rs` and `views/ops_deck.rs`, and every view plan applies its §5 adaptation.

| Plan File (`impl-plans/active/`) | Crate(s) / Deliverables | Lean 4 Spec Reference |
|---|---|---|
| `p8-gpui-shell-navigation.md` | `crates/desktop/noko-desktop` shell, Tokio `RuntimeBridge`, `WorkspaceShell`, retained `noko-app-core::host_web` (loopback HTTP/GraphQL listener, browser CSRF/Host/Origin/profile auth, machine API-key GraphQL, configuration GraphQL chain, disjoint `/api/v1` app-host routes), `p8-app-instance-importer` default-profile bootstrap & importers, qualified `DesktopRoute` (`remote` + `source_id`/`configuration_id` + `#/runs/<id>[?remote=]`), `DesktopConnectionMode` (`LocalHost` vs `DirectServer`), `ProfileName` safe component contract, `MenuController`, `fit_window`, macOS/Linux tray & owner-ready activation policy, `bins/noko-app` | `Desktop.GpuiStateMachine` |
| `p8-gpui-workflow-watchdog-views.md` | Workflows catalog, DAG `WorkflowStudio`, typed launcher, Command Deck (`OpsDeck`), Sessions detail/trace, **Live Node Stall Watchdog Panel (`D18`)** with runner-authoritative `decideManualNudge` (enforcing `nudgeEligible` + shared accounting) & `decideManualHandoverRestart` (enforcing shared cap + precedence), Tasks/Events/Routines/Instances views | `Desktop.GpuiStateMachine`, `Core.NodeStallWatchdog` |
| `p8-gpui-plugins-agents-packaging.md` | **`herdr`-style Plugins Manager (`D20`)**, Bots 5-lane board/activity/memory/jobs/suggestions, Ask Noko drawer & confirmed actions, Models/Providers/Paired-Remotes (`ActiveRemoteFilter`), Direct-Server Passkey Device Exchange (`ServerLogin`: `device/start`, zeroized `device_secret`, 8-char code comparison, bounded `device/poll`, `device/cancel`, target-switch cleanup), Settings views, `packaging/desktop/*`, `scripts/build-app-bundle.sh`, `noko-app` cask (`D14`), Linux desktop package | `Desktop.GpuiStateMachine`, `Services.PluginSystem`, `Services.BotPairingAuth`, `Services.AskRouterPolicy` |

---

## 8. Inline Clarifications & Upstream Desktop Defect Remediations (`D21`)

All clarifications and desktop defect dispositions are recorded inline here (no external Q&A files required):

| ID | Upstream Source (`riela` / `vemna`) | Upstream Issue / Ambiguity | `noko` Resolution |
|---|---|---|---|
| `U-P8-01` | `riela/Sources/RielaApp/RielaDesktopController.swift`, `web/src-tauri/src/main.rs` | Two-process stdio JSON/base64 bridge imposed 8/16/32 MiB framing ceilings, request-ID maps, and WebView IPC fragility. | Single-process GPUI + Tokio runtime with typed in-memory `HostCommand` / `HostEvent` channels; stdio bridge removed completely. |
| `U-P8-02` | `vemna/impl-plans/active/p8-desktop-shell.md` (`DSK-SH-01` blocked) | Wails v3.1.0 dependency pin missing and WKWebView custom-scheme POST/headers/cookie/long-poll uncertainty required complex loopback fallback transport. | Native Rust `gpui` (`D17`, `D19`) eliminates Wails, cgo WebKit, and WebView custom-scheme hacks entirely on both macOS and Linux. |
| `U-P8-03` | `riela/Sources/RielaApp/EntryPoint+KaibaWorkflowReadiness.swift` | Kaiba readiness gate (`approvedDaemonWorkflowInstance`) sat on every instance start/autostart/import path. | Replaced cleanly with direct `noko-app-core` instance resolution; zero `kaiba` dependencies. |
| `U-P8-04` | `riela/Sources/RielaApp/DaemonWorkflowWindowController*.swift` (`A9`), `WorkflowEditorGeneration.swift` | 6,976 lines of unreachable AppKit windows and deleted editor-generation REST routes caused doc/code drift. | Excluded completely; single native GPUI console with Ask Noko `draft` mode replaces both. |
| `C-P8-01` | `riela` `app-web.md` open question #2 (Linux desktop support) | Upstream `RielaApp` compiled to an unsupported stub on Linux. | `noko-app` compiles and runs natively on BOTH macOS (Metal + AppKit tray/SMAppService) and Linux (Wayland/X11 + Vulkan/Blade + optional tray). |
| `C-P8-02` | `riela` `app-web.md` open question #5 (preinstalled default packages) | Upstream hardcoded 4 `riela-app` packages with `RIELA_*` env names and `"gmail-gateway-latest-mail"`. | Default profile initializes cleanly with optional D12/D14/D20-compliant starter templates (`noko/*` workflow IDs, `NOKO_*` env names, no `"gateway"` prose) only when the operator requests onboarding starters. |

---

## 9. References

- [decisions.md](decisions.md) — Binding owner decisions `D1`-`D21`
- [architecture.md](architecture.md) — Layered workspace crates, `noko-app-core`, and GPUI desktop architecture (§3.7)
- [command.md](command.md) — `noko plugin` CLI (§4.3), `noko-app` launch flags (§7), and `noko-app` Homebrew cask (§5)
- [design-gui-visual-system.md](design-gui-visual-system.md) — Binding visual language for `noko-desktop`: Luminous Porcelain tokens, pill navigation, Bento `OpsDeck`, Live Cards, and per-view adaptation
- [design-node-stall-recovery.md](design-node-stall-recovery.md) — D18 Node Stall Watchdog semantics and events
- [design-verification-cutover.md](design-verification-cutover.md) — 100% traceability audit, D21 remediation ledger, and cutover verification
- Read-only reference sources: `/Users/taco/gits/tacogips/vemna/design-docs/references/riela-source/{app-web.md,delta-53f3a229.md}` and `/Users/taco/gits/tacogips/riela/{Sources/RielaApp,Sources/RielaAppSupport,web}`
