# Wave 7 Child Plan: Phase 6 Plugin Host/Catalog & Phase 7 Primary noko CLI/Daemon Plans

> Historical Wave 7 planning record. The [D25 execution schedule](../SCHEDULE.md#d25-scope-and-merge-gate) controls current work and acceptance. Do not dispatch superseded scope from this record.

**Plan ID**: `wave7-plans-p6-plugin-p7-cli`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-server-cli-bots-ask.md` (§1, §4, §5, §6, §9, §10, §11 `U-P6-08`/`U-P7-01`..`U-P7-04`/`U-P7-07`/`U-P7-10`, §12 C2/C3), `design-docs/specs/decisions.md` (D1–D21), `design-docs/specs/command.md` (§1.1, §4)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two tightly-coupled Rust implementation plan documents so `HostPaths` (`control.sock`, `operator/control.secret`, `plugin/plugin-api.sock`), `D20` `herdr`-style plugin hosting, and the 35-subcommand `noko` CLI/daemon/events runtime stay 100% aligned:
1. `impl-plans/active/p6-plugin-host-catalog.md` (Crates: `noko-plugin`, `noko-adapter`)
2. `impl-plans/completed/p7-cli-noko-root.md` (Crates: `noko-app-core`, `noko-events`, `bins/noko`)

### Reference Sources to Imitate / Trace (Read-Only)
- Plan format & style to imitate: `impl-plans/active/p4-runner-core.md`, `impl-plans/active/p4-specialist-surface-observe.md` (concise executable contract, target `< 600` lines, hard cap `< 1000` lines per file, Rust trait/struct/enum signatures only, NO full function bodies).
- `p6-plugin-host-catalog.md` upstream refs: `/Users/taco/gits/tacogips/riela/Sources/RielaAddons/RielaAddons.swift`, `design-docs/specs/design-plugins-google-productivity.md`, `/Users/taco/gits/tacogips/vemna/impl-plans/active/{p6-addon-catalog,p6-adapter}.md` (if present).
- `p7-cli-noko-root.md` upstream refs: `design-docs/specs/command.md` (§1–§4), `design-docs/specs/architecture.md` (§3.7), `/Users/taco/gits/tacogips/vemna/impl-plans/active/{p7-cli1-events-sources,p7-cli3-serve}.md` (if present), `/Users/taco/gits/tacogips/riela/Sources/{RielaCLI,RielaEvents}/`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT write Rust production code in `src/` or edit `Cargo.toml`, `mise.toml`, `design-docs/`, `formal/`, `impl-plans/README.md`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT reintroduce Swift `dlopen` C ABI, standalone long-lived JSON-RPC addon worker (`__riela-addon-worker`), `sandbox = "none"`, `kaiba/*`, Apple workflow plugins (`D16`), or `"gateway"` in user-facing CLI/help/error/manifest descriptions (`D12`).
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/active/p6-plugin-host-catalog.md` (Crates: `noko-plugin`, `noko-adapter`)
Must specify task table, module trees, public Rust trait/struct/enum signatures, invariants, pitfalls, test matrices, verification commands, and Lean traceability (`PluginSystem.lean`) covering:
1. **`noko-plugin` Declarative `noko-plugin.toml` Manifest & Validation (`D20`, `W7-DES-02`)**:
   - Strict `toml` + `serde` schema (top-level metadata keys `id`/`name`/`version`/`min_noko_version`/`description`/`platforms`, `[[build]]`, `[[actions]]`, `[[events]]`, `[[startup]]`): rejects unknown fields, duplicate action/event/workflow IDs, invalid semver/platform/path constraints, Apple/kaiba workflow IDs (`D16`, `D1`-`D13`), and **`sandbox = "none"`** (permitted values strictly `auto | seatbelt | bubblewrap | container`).
2. **Owner-Only Plugin Registry & Full `noko plugin` Lifecycle**:
   - Registry at `~/.noko/plugins/` (`registry.json`, `installed/<id>/`, `config/<id>/`, `state/<id>/`, `logs/<id>/plugin.jsonl`) under `noko-fsafe::Root` (`0700`/`0600`) + `noko-flock`.
   - Exact 11 lifecycle operations (`install`, `uninstall`, `update`, `link`, `unlink`, `enable`, `disable`, `list`, `config-dir`, `action`, `log`): `unlink` NEVER deletes linked source directory; `update` rejects `Linked` plugins; `disable` excludes from workflow resolution; `--no-build` skips `[[build]]` hooks.
3. **Deterministic Workflow Identifier Resolution & Anti-Escalation**:
   - Normalizes `riela/<name>` / `vemna/<name>` legacy aliases silently (`mail-gateway[-read]` -> `gmail-read`), checks 66 built-ins first, then enabled external manifests; `0` matches -> `NotFound`/`Disabled`, `>= 2` matches -> `AmbiguousBinding`, `1` match -> unique `(plugin_id, action_name, pinned_executable, declared_host_scopes)`.
   - `pinned_executable` is bound strictly from manifest BEFORE reading workflow variables, `--config`, `--env`, or `-- [args...]`; caller arguments can NEVER alter executable or override reserved `NOKO_*` variables.
4. **Mandatory Confinement, Unified `HostPaths` & Dual-Transport Scoped Authorization (`W7-DES-02`, `U-P7-07`)**:
   - Every `[[actions]]`, `[[events]]`, `[[startup]]`, and untrusted `[[build]]` subprocess executes inside `noko-sandbox` under the **Plugin IPC Profile**; unavailable isolation fails closed with `PluginExecutionError::SandboxUnavailable` (`PolicyBlocked`) before spawn.
   - Derives `NOKO_SOCKET_PATH` from shared `noko-app-core::HostPaths::plugin_socket_path()` (`<app_root>/plugin/plugin-api.sock`, NEVER `<app_root>/control.sock`), rejecting any mount overlapping `<app_root>/control.sock`, `<app_root>/operator/`, `<app_root>/api-auth/`, or `~/.noko/web-auth/`.
   - Injects allowlisted `NOKO_*` env vars including `NOKO_PLUGIN_AUTH_TOKEN` (`noko_plg_<43-char-base64url>`, `Zeroizing`, SHA-256 digest stored in `PluginInvocationRegistry`, revoked immediately on exit/timeout) with `effective_scopes = manifest_entry.host_scopes ∩ caller_policy_ceiling` (empty default `∅`).
   - Enforces unconditional `403 Forbidden` denial of all owner-control operations on BOTH `plugin-api.sock` and `NOKO_API_URL` (Stage 1 `WebRequestSecurity` dispatch, zero fallthrough on revoked/unknown `noko_plg_` token).
5. **Complete 95-Identifier Partition (`66` Built-ins + `29` External Upstream Descriptors, `W7-DES-03`, `U-P7-03`)**:
   - Enumerate all 66 built-in identifiers across the 13 categories in §4.5 (including `noko/git-commit` private index + crash journal + CAS ref update, `noko/git-publish-branch` `noko/task/*` + legacy `riela/task/*`).
   - Include the complete **29-row 1-to-1 mapping table** of every retained external upstream descriptor from `RielaAddons.swift` (including all 6 Gmail descriptors: `gmail-gateway-read`, `gmail-gateway-reader`, `gmail-gateway-draft`, `gmail-gateway-sender`, `gmail-collect`, `gmail-digest`, plus 4 X with `U-P7-03` no-hardcoded-`@tacogips`, 2 YouTube, 3 Wrike, 2 Google Service, 3 Google Analytics, 6 Google Documents, 2 Notion, 1 Anydoc) to canonical `noko/*` ID, plugin package, manifest action, and pinned tier executable, plus the additional D20 official actions and 11 official dual-mode packages listed separately.
6. **`noko-adapter` (`NodeAdapter` & `FollowUpSender`)**:
   - Concrete dispatching adapter (`Agent` -> in-process `noko-ai-agents` ACP across all 7 backends, `Command`/`Stdio` -> `noko-procrun` + `noko-sandbox` + lock lease, `Container`, `Plugin`/wire alias `"addon"`, `Scenario`).
   - ACP `PermissionLifetime` critical cleanup ordering (`lt.cancel()` -> `lt.wait_for_replies(detached_cleanup_timeout)` -> `host.close()` outside cancelled turn token), `FollowUpSender` bound to non-empty `backend_session_id`, ACP `-32602` non-retryable mapping, `noko-redact` error scrubbing.

### Deliverable 2: `impl-plans/completed/p7-cli-noko-root.md` (Crates: `noko-app-core`, `noko-events`, `bins/noko`)
Must specify task table, module trees, public Rust trait/struct/enum signatures, invariants, pitfalls, test matrices, verification commands, and Lean traceability (`PluginSystem.lean`, `ServerAuthSandbox.lean`) covering:
1. **`noko-app-core` (Shared Host Support, `U-P7-07`, `W7-DES-02`)**:
   - Profiles & settings (`~/.noko/nokoapp/` with read-only fallback `~/.riela/rielaapp/`), assistant vendor resolution order.
   - Single authoritative `HostPaths` struct (macOS + Linux): `<app_root>/control.sock` (`0600`, strictly filesystem pathname socket, matching `architecture.md` §3.7 & `command.md` §4.9) authenticated by `<app_root>/operator/control.secret` (`0700`/`0600`, excluded from all plugin sandboxes), and `<app_root>/plugin/plugin-api.sock` (`0700`/`0600`, accepting ONLY active `noko_plg_` tokens).
   - Daemon & plugin `[[startup]]` supervision (`JoinSet` + `CancellationToken`, `never | on-failure | always`, JSONL logs); web workflow-editor runtime (omitting `/api/v1/workflow-editor/generations`).
2. **`noko-events` (Events Runtime, Native Sources & Reactive Hooks, `U-P7-01`, `U-P7-02`, C2)**:
   - Event contracts (`EventEnvelope`, `EventTrigger`, `EventRule`, `EventReceipt`, `EventReplay`), `noko events serve` live loop, receipts & replays, `--read-only` / `NOKO_EVENTS_READ_ONLY`.
   - Native sources: `cron`, `file-change`, `telegram`, `discord` (enforcing `filters.ignore_self` & `filters.require_mention` per `U-P7-02`), `slack`, `matrix` — ALL enforcing `event_root_relative` + `noko-fsafe::Root` (`O_NOFOLLOW`) on every `offsetPath` / cursor (`U-P7-01`).
   - Supervised `webhooky` plugin stream (`noko-webhooky` JSONL stdout -> fetched filter, `<source_id>:<sha256>` dedup, dispatch, zero compile-time coupling to `noko-events`) and outbound `[[events]]` plugin hooks (`NOKO_PLUGIN_EVENT_JSON`).
3. **Primary `noko` CLI (`bins/noko`, All 35 Top-Level Subcommands, `U-P7-04`, `U-P7-10`, `D12`/`D14`)**:
   - Hidden single-arg internal modes (`__noko-private-workflow-worker`, `__noko-node-worker`, legacy `__riela-*` aliases) + hidden `noko ask tool-server`; NO `__riela-addon-worker` (`D20`), NO Apple phone-audio modes (`D16`).
   - All 35 top-level subcommands matching `command.md` §1.1 & §4 verbatim with typed per-subcommand `clap` structs (`U-P7-11`), `noko-cliargs` scanner (`--`, `--opt=val`, `--remote`/`--all-remotes` mutual exclusion), `noko-surface` 100% route bijection test, `noko serve --help` stdout exit `0` (`U-P7-04`), `noko serve pairing {mint,list,revoke}`, `noko plugin {install..log}`, `noko hook {codex,claude,cursor,gemini}` (`U-P7-10`), `noko voice`, `noko setup container`, `noko doctor`/`storage`/`gc`, and `ratatui` TUI / headless runner.

---

## Parallel Execution and Edit Safety Protocol
- Read `design-docs/specs/design-server-cli-bots-ask.md` and `design-docs/specs/command.md` freshly before writing.
- Touch ONLY this plan's declared `writePaths` (`sharedPaths: []`, `artifactRoots: []`):
  - `impl-plans/active/p6-plugin-host-catalog.md`
  - `impl-plans/completed/p7-cli-noko-root.md`
  - `impl-plans/active/wave7-plans-p6-plugin-p7-cli.md`

---

## Verification Commands and Required Evidence

```bash
test -s impl-plans/active/p6-plugin-host-catalog.md \
  && test -s impl-plans/completed/p7-cli-noko-root.md \
  && wc -l impl-plans/active/p6-plugin-host-catalog.md impl-plans/completed/p7-cli-noko-root.md \
  && rg -n 'noko-plugin\.toml|SandboxUnavailable|noko_plg_|riela/gmail-gateway-draft|riela/gmail-gateway-sender|PermissionLifetime|PluginSystem\.lean' impl-plans/active/p6-plugin-host-catalog.md \
  && rg -n 'HostPaths|control\.sock|plugin/plugin-api\.sock|event_root_relative|ignore_self|require_mention|noko-webhooky|serve pairing revoke|PluginSystem\.lean' impl-plans/completed/p7-cli-noko-root.md
```
Expected evidence: both plan files exist, are non-empty, each `< 1000` lines, contain zero emojis, and both `rg` checks exit `0`.

---

## Completion Criteria
- [x] `impl-plans/active/p6-plugin-host-catalog.md` authored covering D20 manifest/lifecycle/confinement/dual-transport auth, all 66 built-ins + complete 29-row external descriptor table (`W7-DES-03`), `noko-adapter`, test matrix, and `PluginSystem.lean` traceability.
- [x] `impl-plans/completed/p7-cli-noko-root.md` authored covering `HostPaths` dual sockets (`W7-DES-02`), daemon/editor runtime, `noko-events` (`U-P7-01`, `U-P7-02`, `webhooky`), all 35 `noko` CLI subcommands (`U-P7-04`, `U-P7-10`), test matrix, and Lean traceability.
- [x] Verification command passes with exit status `0` and both files `< 1000` lines.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored both Phase 6 and Phase 7 plans, including catalog, confinement, host paths, events, command inventory, test matrices and Lean traceability.
**Verification**: Assigned content check exited 0; plan sizes 141 and 98 lines. Final-source check is recorded in plan-local evidence.
**Blockers**: None. Formal review and workflow finalization remain downstream.
