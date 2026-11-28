# Wave 8 Child Plan: Phase 8 Plan for GPUI Plugins Manager, Bots/Ask/Settings & Native Packaging

**Plan ID**: `wave8-p8-plans-plugins-packaging`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Depends On**: None
**Design References**: `design-docs/specs/design-gpui-desktop.md` (§4.4, §4.5, §4.7, §4.8, §5, §6–§8), `design-docs/specs/design-verification-cutover.md` (§2.2.2, §2.5, §2.6), `design-docs/specs/decisions.md` (D12, D14, D16, D17, D19, D20, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author one complete, portable, idiomatic Rust Phase 8 implementation plan document:
1. `impl-plans/active/p8-gpui-plugins-agents-packaging.md`

This plan covers the remaining native GPUI desktop views (**`herdr`-style Plugins Manager per `D20`**, **Bots 5-lane board/activity/memory/jobs/suggestions**, **Ask Noko conversational drawer & 5 confirmed action cards**, **Models/Providers**, **Paired-Remotes `ActiveRemoteFilter` & QR minting**, **DirectServer Passkey Device Exchange `ServerLogin`**, and **Settings**) plus **macOS `Noko.app` bundle, inside-out signing/notarization, `noko-app` Homebrew cask (`D14`), and Linux Vulkan/Blade desktop packaging**.

### Reference Sources to Imitate / Trace (Read-Only)
- Plan style and conciseness: `impl-plans/active/p4-node-stall-recovery.md` (keep plan under 400 lines; hard cap < 1,000 lines; pin signatures and data shapes only, NO full Rust function bodies).
- Accepted design specs: `design-docs/specs/design-gpui-desktop.md` (§4.4, §4.5, §4.7, §4.8, §5, §6, §7, §8), `design-docs/specs/command.md` (§5, §7).
- Read-only upstream references: `/Users/taco/gits/tacogips/vemna/impl-plans/active/p8-{desktop-packaging,web-carryover}.md`, `/Users/taco/gits/tacogips/riela/Sources/RielaServer/RielaPasskeyService+Desktop.swift`, `/Users/taco/gits/tacogips/riela/web/src/views/ServerLoginView.tsx`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT write Rust production code in `src/` or `crates/`, or edit `Cargo.toml`, `mise.toml`, `design-docs/`, `formal/`, `impl-plans/README.md`, `impl-plans/SCHEDULE.md`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT allow Apple standalone tools (`noko-apple`, `noko-apple-reader`) to be installed or executed as workflow plugins (`D16`), do NOT persist passkey `device_secret` or bearer tokens to disk, and do NOT include `"gateway"` in any user-facing UI/cask/packaging copy (`D12`).
- Write in English with zero emojis and zero private emails. Do NOT run git commands.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/active/p8-gpui-plugins-agents-packaging.md`
Must specify subtasks (`P1`–`P6`), module paths under `crates/desktop/noko-desktop/src/views/` + `packaging/desktop/` + `scripts/`, exact Rust signatures/data shapes, invariants, pitfalls, test matrix, and verification commands covering:
1. **First-Class `herdr`-Style Plugins Manager (`D20`, `D16`) (`P1`)**:
   - `PluginsEntity`, catalog table listing user- and project-scoped plugins (official `crates/plugins/*` and third-party) with ID, version, `min_noko_version` compatibility badge, source kind (`Official | Installed | Linked`), platform compatibility (`macos | linux`), `Enabled` toggle, `[[startup]]` process indicator, and declared action/event counts.
   - Lifecycle modals/controls: `Install Plugin` (local dir, `.tar.gz`/`.zip`, git URL with `noko-plugin.toml` manifest preview showing pinned `executable`s and `host_scopes`, optional `--no-build`), `Link Local Directory` (zero copy), `Unlink` (`delete_source_dir = false` strictly enforced), `Update` (disabled for `Linked` plugins), `Uninstall` (optional `--purge-state`), `Enable`/`Disable`.
   - Action Runner pane: displays read-only manifest-pinned `executable`, `workflow_ids`, and `host_scopes`; executes bounded subprocess via `noko-plugin` with live streaming stdout/stderr and `Cancel` (caller arguments can NEVER override `pinned_executable` or escalate `host_scopes`).
   - `Open Config Dir` (`0700` `NOKO_PLUGIN_CONFIG_DIR` in Finder/file manager without rendering secret file contents), bounded `10_000`-line structured log viewer (`[[startup]]`, `[[actions]]`, `[[events]]`), and explicit `D16` banner explaining standalone macOS `noko-apple` CLI tools cannot be installed as workflow plugins.
2. **Bots 5-Lane Board & Ask Noko Conversational Drawer (`P2`)**:
   - `BotsEntity`: 5 lanes (`Needs you`, `In progress`, `Waiting`, `Planned`, `Closed`), workspace grouping toggle, pin/unpin, reorder, snooze, settle/unsettle, pause/resume, CRUD; interactive permission approval cards (`activity_requests`) with live `permission_wait_ms` countdown and single-resolution button lock; live `activity_events` stream (`acp` vs `session` badge); native Markdown Bot Memory editor (`bot-<id>`) with diff/history/undo/export/feedback; `upkeep` & read-only `look-around` job controls and suggestions (`Accept`, `Accept & Run`, `Dismiss`).
   - `AskEntity`: collapsible drawer (`Cmd/Ctrl+J`), multi-conversation switcher, streaming transcript, budget counters (`turns / 50`, `tool_calls / 400`), redacted tool-call cards (16 read + 2 proposal tools), entity route chips, and Confirmed Action Cards for all 5 kinds (`stopSession`, `rerunSession`, `answerBotRequest`, `setBotPaused`, `applyWorkflow`) with 24h expiry countdown and confirm-time live re-validation errors.
3. **Models, Providers, Paired Remotes (`ActiveRemoteFilter`) & DirectServer Passkey Device Exchange (`ServerLogin`) (`P3`)**:
   - Models & Providers catalog (`bundled + provider-reported + custom`, provider CRUD showing `api_key_env` name only, passive `Refresh`).
   - Paired-Remote Federation (`ActiveRemoteFilter::Local | Paired(RemoteName) | AllRemotes`): `rp1.*` enrollment, verified `server_id` badge, anti-re-forwarding (`U-P7-12`), `LocalHost` `Mint Pairing Code` with native GPUI QR canvas + 10-minute expiry timer (secret zeroized on dismiss, never logged) + grants `Revoke`.
   - **Direct Desktop Server Passkey Device Exchange (`DesktopConnectionMode::DirectServer` + `DesktopRoute::ServerLogin { endpoint }`)**:
     - `PendingDeviceLogin { generation: u64, origin: String, device_id: String, device_secret: SecretString, confirmation_code: String, expires_at: Instant, cancel_token: CancellationToken }` held strictly in zeroized process memory (never written to disk, never logged, never embedded in the browser URL).
     - Full protocol lifecycle bound to Wave 7 `noko-server` (`RielaPasskeyService+Desktop.swift` / `ServerLoginView.tsx`): `POST /api/v1/auth/device/start` (`{}`) -> validate HTTPS/loopback origin (no userinfo/query/fragment) + 43-char `[A-Za-z0-9_-]` `deviceID` -> render `"Confirm this code in your browser:"` + 8-char `code` + `"Open browser again"` + `"Cancel"` -> open ONLY `<origin>/#/auth/device/<deviceID>` via `/usr/bin/open` or `xdg-open` -> bounded `1500 ms` `POST /api/v1/auth/device/poll` carrying `{"deviceID", "deviceSecret"}` -> install `bearer_token: Some(SecretString)` ONLY if `generation` and `origin` still match -> `POST /api/v1/auth/device/cancel` carrying `{"deviceID", "deviceSecret"}` + generation increment + zeroization on `Cancel`, view unmount, `Quit`, or connection target switch (blocking stale poll completions).
     - Explicitly disable/hide local-only controls (local daemon management, local API keys) in `DirectServer` mode.
4. **Settings Views (`P4`)**:
   - Appearance (`Dark | Light | System`), Profile management (`Create | Switch | Remove` strictly via `ProfileName::parse_strict` — zero silent `"default"` mutation), Workflow directories/storage, Embedded HTTP/GraphQL Server controls (`Enable/Disable`, port `1..=65535`, `Restart Required` badge, `Open in Browser`), Distributed Worker Controller settings, Local API Keys (one-time token display + `Revoke`), Storage & Retention diagnostics (`doctor storage`, dry-run/apply `storage compact` & `gc`).
5. **macOS `Noko.app` Bundle, Signing/Notarization, `noko-app` Cask (`D14`) & Linux Desktop Packaging (`P5`)**:
   - `packaging/desktop/bundle.toml`, `packaging/desktop/Info.plist.tmpl` (8 macOS TCC `NS*UsageDescription` strings worded for `Noko`, `LSUIElement = true`, `LSMinimumSystemVersion = 14.0`, `com.tacogips.noko.app`, stripped semver `CFBundleShortVersionString`), `packaging/desktop/entitlements.plist` (minimal Hardened Runtime only; zero WebKit/JIT entitlements), `scripts/build-app-bundle.sh` (`Noko.app/Contents/MacOS/{noko-app,noko}`, `NokoAppIcon.icns`, inside-out signing order `noko -> noko-app -> Noko.app -> zip/notarytool/stapler -> DMG -> sign/notarize/stapler -> spctl -> .sha256`, plus CI `NOKO_PACKAGING_DRY_RUN=1` ordering assertion).
   - Rendered Homebrew cask `Casks/noko-app.rb` via `noko-release-units` (`cask "noko-app"`, `arch arm:`, `depends_on macos: :sonoma`, `app "Noko.app"`, `binary "#{appdir}/Noko.app/Contents/MacOS/noko"`, D12-clean description, CLI-only caveat).
   - Linux `noko-app-<version>-linux-{arm64,x64}.tar.gz` (`bin/noko-app`, `share/applications/noko-app.desktop`, `share/icons/hicolor/512x512/apps/noko-app.png`, Vulkan/Blade backend, zero macOS `objc2`/AppKit code compiled on Linux).
6. **Test Matrix & Lean Traceability (`P6`)**:
   - Input -> expected outcome cases for: Apple plugin rejected (`D16`), `Update` disabled on `Linked`, `Unlink` preserves source dir, `runAction` ignores caller exe override (`D20`), Bot permission single-resolution lock, Ask 5 confirmed action cards & expiry, Passkey launch origin/43-char rejection, `PendingDeviceLogin` cancel/target-switch discarding `device_secret` and ignoring stale poll token, `DirectServer` hiding local-only settings, `NOKO_PACKAGING_DRY_RUN=1` inside-out signing sequence + 8 TCC plist keys + zero `"gateway"` strings; Lean cross-references to `Desktop.GpuiStateMachine`, `Services.PluginSystem`, `Services.BotPairingAuth`, `Services.AskRouterPolicy`.

---

## Parallel Execution and Edit Safety Protocol
- Read the latest `design-docs/specs/design-gpui-desktop.md` and `design-docs/specs/design-verification-cutover.md` freshly before writing.
- Touch ONLY this plan's declared `writePaths`:
  - `impl-plans/active/p8-gpui-plugins-agents-packaging.md`
  - `impl-plans/active/wave8-p8-plans-plugins-packaging.md`
- `sharedPaths`: `[]`, `artifactRoots`: `[]`.

---

## Verification Commands and Required Evidence

```bash
set -euo pipefail
test -s impl-plans/active/p8-gpui-plugins-agents-packaging.md
lines=$(wc -l < impl-plans/active/p8-gpui-plugins-agents-packaging.md)
echo "p8-gpui-plugins-agents-packaging.md: $lines lines"
test "$lines" -lt 1000
rg -n 'noko-plugin\.toml|delete_source_dir|D16|PendingDeviceLogin|deviceSecret|device/cancel|Confirm this code|Noko\.app|noko-app|NOKO_PACKAGING_DRY_RUN|GpuiStateMachine\.lean' impl-plans/active/p8-gpui-plugins-agents-packaging.md
```
Expected evidence: plan file exists and is non-empty, `< 1000` lines (target `< 400` lines), and `rg` contract check exits `0`.

---

## Completion Criteria
- [x] `impl-plans/active/p8-gpui-plugins-agents-packaging.md` written covering D20 Plugins Manager, Bots/Ask/Models/Remotes/Settings, full DirectServer Passkey Device Exchange, macOS `Noko.app` + `noko-app` cask + Linux desktop packaging, test matrix, and Lean traceability.
- [x] Verification commands pass with exit status `0` and file under 1,000 lines.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored the P1–P6 Phase 8 plan against the accepted desktop design, including protocol lifecycle, packaging, test matrix and Lean traceability.
**Tasks In Progress**: Downstream review.
**Verification**: Size and contract checks passed (exit 0); complete logs are in `tmp/plan-wave8-gpui-schedule-cutover/wave8-p8-plans-plugins-packaging/`.
**Blockers**: None.
