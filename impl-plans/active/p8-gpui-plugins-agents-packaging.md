# Phase 8 GPUI Plugins, Agents and Packaging Implementation Plan

> Roadmap status: Skipped for Noko. This Phase 8 plan is historical reference for a separate desktop project.

**Status**: Skipped for Noko
**Design Reference**: `design-docs/specs/design-gpui-desktop.md` §§2, 4.4–4.5, 4.7–4.8, 5–8; `design-docs/specs/design-gui-visual-system.md` §§5–6 (view styling); `design-docs/specs/design-verification-cutover.md` §§2.2.2, 2.5–2.6; decisions D12, D14, D16, D17, D19–D23
**Created / Last Updated**: 2026-11-30

## Scope and dependencies

Implement native GPUI views and distribution assets after GATE-0. Use GPUI Entity/Context/EventEmitter/Render/Task and the isolated Tokio RuntimeBridge and AppHostActor from `p8-gpui-shell-navigation.md`; typed messages cross the bridge, never block the UI thread. Consume the plugin, bot, Ask, remote and server APIs owned by their Phase 3–7 plans. `p8-gpui-workflow-watchdog-views.md` owns workflow and watchdog views. This plan specifies interfaces, not Rust function bodies. No WebView or embedded browser is introduced.

| Task | Deliverables | Depends on | Status |
|---|---|---|---|
| P1 | `crates/desktop/noko-desktop/src/views/plugins.rs` | shell, plugin services | NOT_STARTED |
| P2 | `crates/desktop/noko-desktop/src/views/{bots,ask}.rs` | shell, bot and Ask services | NOT_STARTED |
| P3 | `crates/desktop/noko-desktop/src/views/{models,remotes,server_login}.rs` | shell, remote and server services | NOT_STARTED |
| P4 | `crates/desktop/noko-desktop/src/views/settings.rs` | shell, profile and host services | NOT_STARTED |
| P5 | `packaging/desktop/*`, `scripts/build-app-bundle.sh`, release-unit cask rendering | release units, desktop binary | NOT_STARTED |
| P6 | focused view, protocol and packaging tests | P1–P5 | NOT_STARTED |

## P1: Plugins Manager, Unified Catalog & Download Screen (D20, D16, D23)

```rust
pub enum PluginSourceKind { DefaultCatalog, CustomRegistry(String), LocalInstalled, Linked }
pub enum PluginInstallState { Available, Downloading { progress_pct: u8 }, VerifyingChecksum, Installed, Linked, Failed(String) }
pub struct PluginCatalogRow { pub id: String, pub version: String, pub min_noko_version: String, pub source: PluginSourceKind, pub install_state: PluginInstallState, pub platforms: Vec<String>, pub enabled: bool, pub startup_running: bool, pub commands: Vec<String>, pub action_count: usize, pub event_count: usize }
pub struct PluginsEntity { pub query: String, pub filter: CatalogFilter, pub rows: Vec<PluginCatalogRow>, pub logs: VecDeque<PluginLogLine> }
pub fn search_catalog(query: &str, filter: CatalogFilter) -> Task<Result<Vec<PluginCatalogRow>, PluginError>>;
pub fn download_plugin(release: ReleaseId, request_id: u64, cancel: CancellationToken) -> Task<Result<ReleaseId, PluginError>>;
pub fn install_plugin(source: InstallSource, no_build: bool) -> Task<Result<PluginId, PluginError>>;
pub fn unlink_plugin(id: PluginId, delete_source_dir: bool) -> Task<Result<(), PluginError>>;
pub fn run_action(id: PluginId, action: ActionId, input: ActionInput) -> Task<Result<ActionRun, PluginError>>;
pub fn exec_command(cmd_name: &str, args: Vec<String>) -> Task<Result<ActionRun, PluginError>>;
```

Provide a unified search/filter bar (`All`, `Installed`, `Available`, `Linked`, `CLI (cmd)`) and catalog table listing built-in default catalog plugins, custom registry plugins, and local installed/linked plugins identically — default plugins differ only in being pre-listed out of the box. Display compatibility badges (`min_noko_version`, macos/linux), install state, `CLI (cmd)` declared `[[commands]]` names, enabled toggle, `[[startup]]` indicator and action/command/event counts. The Download & Install modal previews parsed `noko-plugin.toml` (`[[actions]]`, `[[commands]]`, pinned executables, `host_scopes`, expected SHA-256 digest), streams download/verification progress with atomic cancel cleanup, and fails closed on checksum mismatch. Also support installing from directory, `.tar.gz`, `.zip` or git URL with `--no-build`. Link is zero-copy; Unlink always passes `delete_source_dir = false`, preserving the source. Disable Update for Linked and Available; uninstall offers `--purge-state` and returns cataloged plugins to `Available`; support Enable/Disable. Reject standalone `noko-apple` and `noko-apple-reader` as workflow plugins and show the D16 CLI-only banner.

The action and command runner pane displays read-only manifest-pinned `executable`, `workflow_ids`, `[[commands]]` names (with live `Denied by config` badge), and `host_scopes`; typed JSON variables/config/sandbox/args cannot override the executable or escalate scopes. Invoke the bounded `noko-plugin` subprocess with streamed stdout/stderr and cancellation. Open/create `NOKO_PLUGIN_CONFIG_DIR` with mode `0700` in the system file manager, never render secret contents. Bound structured `[[startup]]`, `[[actions]]`, `[[commands]]`, `[[events]]` logs to 10,000 lines with follow and action/severity filters. Enforce these boundaries (including `[plugin.exec]` denylist and sandbox policy) in the service as well as the view; disabled controls alone are insufficient.

## P2: Bots and Ask

```rust
pub enum BotLane { NeedsYou, InProgress, Waiting, Planned, Closed }
pub struct BotsEntity { pub lanes: Vec<BotLane>, pub group_by_workspace: bool }
pub enum ConfirmedActionKind { StopSession, RerunSession, AnswerBotRequest, SetBotPaused, ApplyWorkflow }
pub struct AskEntity { pub conversations: Vec<ConversationId>, pub active: Option<ConversationId>, pub open: bool }
pub fn resolve_permission(request: RequestId, option: PermissionOption) -> Task<Result<(), BotError>>;
pub fn confirm_action(id: ActionId) -> Task<Result<(), AskError>>;
```

Board lanes are Needs you, In progress, Waiting, Planned, Closed. Support workspace grouping, pin/unpin, drag and keyboard reorder, snooze, settle/unsettle, pause/resume and bot CRUD. Show `activity_requests` in Needs you and detail header, with offered options, Decline and live `permission_wait_ms` countdown; lock all buttons on dispatch and guarantee one resolution. Subscribe to `activity_events` with `acp`/`session` badges. Native Markdown `bot-<id>` memory editor supports Instructions/Notes, diff, history, undo, export and finished-session/task feedback. Show upkeep nightly/weekly/off and read-only look-around schedules, Run Now, job history and suggestion Accept, Accept & Run, Dismiss.

Cmd/Ctrl+J toggles the Ask drawer. Provide conversation switching, streamed transcript, `turns / 50` and `tool_calls / 400`, redacted input/output cards for 16 read and 2 proposal tools, and route chips. All five confirmed action cards (`stopSession`, `rerunSession`, `answerBotRequest`, `setBotPaused`, `applyWorkflow`) show a 24h expiry countdown, Confirm/Dismiss and live re-validation errors at confirmation. Never execute expired or stale proposals; do not expose tool secrets.

## P3: Models, federation and DirectServer login

```rust
pub enum ActiveRemoteFilter { Local, Paired(RemoteName), AllRemotes }
pub struct PendingDeviceLogin { pub generation: u64, pub origin: String, pub device_id: String, pub device_secret: SecretString, pub confirmation_code: String, pub expires_at: Instant, pub cancel_token: CancellationToken }
pub fn start_device_login(origin: ValidatedOrigin) -> Task<Result<PendingDeviceLogin, LoginError>>;
pub fn poll_device_login(pending: &PendingDeviceLogin) -> Task<Result<DevicePoll, LoginError>>;
pub fn cancel_device_login(pending: PendingDeviceLogin) -> Task<()>;
```

Merge bundled, provider-reported and custom models; provider CRUD includes id, driver, label, account, provider_name, provider_proxy, `api_key_env` name only and custom_models. Refresh is a passive health probe. Paired federation is orthogonal to `DesktopConnectionMode`: enroll single-use `rp1.*`, display name/address/server_id/verified/last_seen and Use/Remove; require verified server_id and anti-re-forwarding (U-P7-12). In LocalHost with active server, mint codes for validated HTTPS or private-IP HTTP addresses and read/operate/admin scopes, render native QR and copyable code, show 10-minute expiry and grant Revoke; zeroize secret on dismiss and never log it.

`DesktopConnectionMode::DirectServer { origin, bearer_token: Option<SecretString> }` uses `DesktopRoute::ServerLogin { endpoint }`. Validate HTTPS or loopback HTTP origin, path `/`, no userinfo/query/fragment; reject redirects, forward no cookies, permit only authorization/content-type/accept/x-noko-csrf/x-noko-profile headers, cap request/response at 8/24 MiB and set 15s connect/120s total timeouts for 25s long polls. Switching targets clears prior bearer and reloads entities; hide local daemon management and local API-key administration.

1. POST `/api/v1/auth/device/start` with `{}`. Validate exact 43-character `[A-Za-z0-9_-]` deviceID, eight-character uppercase code and origin; server TTL is 300s. Increment generation and hold `PendingDeviceLogin` only in zeroized process memory; never persist or log `deviceSecret` or include it in a URL.
2. Display `Confirm this code in your browser:`, code, waiting state, `Open browser again` and `Cancel`. Launch only the locally constructed `<origin>/#/auth/device/<deviceID>` with `/usr/bin/open` or `xdg-open`; do not trust an arbitrary returned verification URL.
3. POST `/api/v1/auth/device/poll` with `{"deviceID", "deviceSecret"}` every 1500 ms until expiry or cancellation. Pending schedules another poll; on token, check generation and active origin again, atomically clear and zeroize pending state, install bearer, attach Authorization and Origin on requests and reload views. On expiry or HTTP error show the error and clear pending state.
4. Cancel, unmount, Quit or target switch cancels polling, increments generation, sends best-effort POST `/api/v1/auth/device/cancel` with `{"deviceID", "deviceSecret"}`, and zeroizes/discards pending credentials; target switch also clears the prior bearer. A late poll response must never install a token. Ensure cancellation's request can hold its secret only as long as needed and then zeroizes it.

## P4: Settings

```rust
pub enum Appearance { Dark, Light, System }
pub fn create_profile(name: &str) -> Task<Result<(), ProfileError>>;
pub fn switch_profile(name: &str) -> Task<Result<(), ProfileError>>;
pub fn remove_profile(name: &str) -> Task<Result<(), ProfileError>>;
```

All profile CRUD uses `ProfileName::parse_strict`; invalid input never falls back to `default`. Include a **Plugin Execution & Catalog (`[plugin.exec]`, D23)** settings section allowing operators to manage user-level `denied_commands` (whole command names and subcommand paths, with read-only display of project-level monotonic additions), toggle `sandbox` for interactive `noko plugin exec` (default `true`, user-only, with warning banner that workflow actions/events/startup/build remain unconditionally sandboxed), toggle `auto_install` on first exec (default `true`), and view/manage plugin registries (built-in `default` catalog + custom registries). Expose workflow directories and storage path; embedded HTTP/GraphQL enable/disable, port `1..=65535`, Restart Required and Open in Browser; worker controller.json editor, Start/Stop and connected worker capacity/leases; local API key create with read/operate/admin scope, one-time token display and revoke; `doctor storage` top consumers and dry-run/apply `storage compact` and `gc`. Do not display stored credential values.

## P5: Native packaging (D14)

- `packaging/desktop/bundle.toml` defines Noko.app, `noko-app`, CLI `noko`, `com.tacogips.noko.app`, minimum macOS 14.0, `NokoAppIcon`, cask `noko-app`, `noko-app-{version}-{target}.dmg` and notary profile `noko-release`.
- `packaging/desktop/Info.plist.tmpl` sets executable, identifier, name/display name, `LSUIElement = true`, high resolution, minimum 14.0 and semver `CFBundleShortVersionString` stripped of `-`/`+` suffixes. Include Noko-worded TCC usage descriptions for AppleEvents, Contacts, Calendars, CalendarsFullAccess, Reminders, RemindersFullAccess, Microphone and SpeechRecognition. `entitlements.plist` uses minimal Hardened Runtime, no WebKit/JIT or unsigned executable memory.
- `scripts/build-app-bundle.sh` assembles `Noko.app/Contents/MacOS/{noko-app,noko}` and `Resources/NokoAppIcon.icns` generated with sips/iconutil. Sign inside-out: `noko`, `noko-app`, app with runtime and timestamp, zip/notarytool/stapler, DMG creation/sign/notarize/staple, `spctl --assess`, then `.sha256`. `NOKO_PACKAGING_DRY_RUN=1` records and asserts the exact ordering without credentials.
- Render `Casks/noko-app.rb` through `noko-release-units`: `cask "noko-app"`, `arch arm:`, `depends_on macos: :sonoma`, `app "Noko.app"`, `binary "#{appdir}/Noko.app/Contents/MacOS/noko"`; use the D12-clean description and CLI-only `brew install tacogips/tap/noko` caveat.
- Linux arm64/x64 Vulkan/Blade Wayland/X11 archives `noko-app-<version>-linux-{arm64,x64}.tar.gz` contain `bin/noko-app`, `share/applications/noko-app.desktop`, `share/icons/hicolor/512x512/apps/noko-app.png`. Gate macOS objc2/AppKit code from Linux compilation. User-facing copy contains no gateway terminology.

## P6: Test matrix and formal traceability

| Input or event | Expected outcome |
|---|---|
| Install Apple standalone tool | D16 rejection; no workflow plugin registered |
| Linked Update; Unlink | Update disabled and rejected by service; source directory survives unlink |
| Caller supplies executable or scope override | Pinned executable/scopes remain authoritative; bounded stream cancels |
| Two permission clicks or late response | One resolution; controls locked immediately |
| Each of five Ask actions, expired/stale action | Confirmation revalidates; expiry and errors prevent execution |
| Invalid origin, redirect, or malformed 43-char deviceID | No browser launch or secret disclosure |
| Cancel, unmount, quit or target switch during poll | Secret cleared, best-effort cancellation and stale token discarded |
| DirectServer settings | Local-only controls (including plugin lifecycle, downloads, registries, and `[plugin.exec]` settings) hidden/disabled; target switch clears bearer and invalidates in-flight callbacks/saves |
| D23 download & exec UI | Guarded `Downloading -> Verifying -> Committing -> Installed` flow with `ReleaseId` confirmation; stale callbacks after cancel/retry/target switch ignored; `Installed` cannot be cancelled to `Available`; `exec_command` reflects service denylist/disabled/cmd-opt-in decisions |
| Strict invalid profile name | Error without mutation or fallback |
| Dry-run packaging | Exact inside-out sequence, eight TCC keys and D12-clean copy |
| Linux package | Required files present; no macOS-only compilation |

Trace plugin lifecycle/pinning to `formal/NokoSpec/Services/PluginSystem.lean`, pairing and exchange to `formal/NokoSpec/Services/BotPairingAuth.lean`, Ask proposals to `formal/NokoSpec/Services/AskRouterPolicy.lean`, and desktop lifecycle/login state to `formal/NokoSpec/Desktop/GpuiStateMachine.lean`. The implementation tests exercise concrete UI/service boundaries; the Lean models do not replace them. Coordinate D21 trace rows with the cutover audit plan.

## Verification and completion

After implementation, run focused tests for each view and protocol above with `CARGO_TERM_QUIET=true cargo nextest run -p noko-desktop`; run `CARGO_TERM_QUIET=true cargo clippy -p noko-desktop --all-targets -- -D warnings`, `CARGO_TERM_QUIET=true cargo fmt --all -- --check`, and `NOKO_PACKAGING_DRY_RUN=1 scripts/build-app-bundle.sh`. Validate the rendered plist, archive contents and cask on their target platforms; run Linux target build and macOS signing/notarization in their release environments. Record actual command outcomes and any unavailable platform prerequisites. Never claim dry-run proves real signing.

- [ ] P1–P5 implemented with service-side enforcement and focused tests.
- [ ] P6 matrix passes, including cancellation races and packaging dry run.
- [ ] Platform packaging, Lean traceability and D21 audit evidence recorded.
- [ ] Required checks pass; update progress and hand off for review.

## Progress Log

### 2026-11-28: Plan authored
Scope and dependencies specified; implementation begins only after GATE-0. No production code is part of this planning wave.
