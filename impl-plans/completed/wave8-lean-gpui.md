# Wave 8 Child Plan: Lean 4 Desktop Specification (`GpuiStateMachine.lean`)

**Plan ID**: `wave8-lean-gpui`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Depends On**: None
**Design References**: `design-docs/specs/design-gpui-desktop.md` (§3, §4.1, §4.3, §4.7, §4.8, §6.1, §6.2), `design-docs/specs/decisions.md` (D16, D17, D18, D19, D20, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author one complete, sorry-free, warning-free Lean 4.36.0 formal specification and proof module:
1. `formal/NokoSpec/Desktop/GpuiStateMachine.lean` (namespace `NokoSpec.Desktop.GpuiStateMachine`)

This module formalizes the core native GPUI desktop invariants specified in `design-docs/specs/design-gpui-desktop.md` §6.1–§6.2 and imports prebuilt `NokoSpec.Core.NodeStallWatchdog` so the desktop manual watchdog controls bind directly to `D18`'s proved `StallStrategy` / `nudgeEligible` / shared restart cap semantics.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Core/NodeStallWatchdog.lean` (inductive types, pure decision functions, `omega`/`simp`/`cases` proofs, zero `sorry`, zero `admit`, strict `{propext, Classical.choice, Quot.sound}` axioms — NO `bv_decide`).
- `formal/NokoSpec/Common/ListLemmas.lean`.
- Spec contract: `design-docs/specs/design-gpui-desktop.md` (§6.1 and §6.2 — all 14 mandatory theorems).

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Desktop.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Core/*`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling file.
- Do NOT run `lake build` in Wave 1 (use read-only `cd formal && lake env lean -DwarningAsError=true NokoSpec/Desktop/GpuiStateMachine.lean` only; serial `lake build` runs in Wave 2 `wave8-lean-wiring`).
- Zero `sorry`, zero `admit` (do NOT use `admit` as a tactic OR as a function/constructor name), zero `@[implemented_by]`, zero `@[extern]`, zero `unsafe`, zero custom `axiom`, zero `bv_decide` (strictly `{propext, Classical.choice, Quot.sound}` axioms only).
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable 1: `formal/NokoSpec/Desktop/GpuiStateMachine.lean`
- **Namespace**: `NokoSpec.Desktop.GpuiStateMachine`
- **Imports**: `import NokoSpec.Core.NodeStallWatchdog` (already prebuilt in `formal/.lake/build`; no other non-Std/non-Common imports needed).
- **Modeled Data & Pure Functions (`design-gpui-desktop.md` §6.1)**:
  1. **Host Lifecycle, Deferred Launch Route & Activation Policy**:
     - `HostPhase := phaseAInit | waitingOwnerLock | channelInsecure | ownerReady | shuttingDown | terminated`
     - `ActivationPolicy := accessory | regular`
     - `HostState { phase : HostPhase, ownerLockHeld, windowVisible : Bool, activationPolicy : ActivationPolicy, pendingLaunchOpen, menuOpen, menuRebuildPending : Bool, failedInstances : Nat, activeProfile : String, revision : Nat, serverRunning : Bool }`
     - `initialHostState : HostState` (`phase := .phaseAInit`, `ownerLockHeld := false`, `windowVisible := false`, `activationPolicy := .accessory`, `pendingLaunchOpen := false`, `activeProfile := "default"`, `revision := 1`, etc.)
     - `HostAction := lockAcquired | lockSecurityFailed | openWindow | hideWindow | requestMenuRebuild | openMenu | closeMenu | requestQuit | shutdownDrained | forceQuit`
     - `stepHost : HostState -> HostAction -> HostState` implementing exact phase-scoped rules from `design-gpui-desktop.md` §6.1 item 1 (`openWindow` during `phaseAInit`/`waitingOwnerLock` sets `pendingLaunchOpen := true` while preserving `windowVisible = false`, `activationPolicy = .accessory`, and `phase`; `lockAcquired` transitions to `ownerReady` setting `ownerLockHeld := true` and opens iff `pendingLaunchOpen = true`; `openWindow`/`hideWindow` during `shuttingDown`/`channelInsecure`/`terminated` are strict no-ops; `requestQuit` enters `shuttingDown` clearing `windowVisible := false`, `activationPolicy := .accessory`, `pendingLaunchOpen := false`; `shutdownDrained` enters `terminated` clearing `ownerLockHeld := false`).
     - `stepHostTrace : List HostAction -> HostState -> HostState`.
  2. **Safe Profile Component Contract (`ProfileName`)**:
     - `ProfileError := invalidProfileName | containsSeparatorOrNul`
     - `isAsciiAlnum (c : Char) : Bool`, `isProfileChar (c : Char) : Bool` (`isAsciiAlnum c || c == '.' || c == '_' || c == '-'`)
     - `validProfileName (s : String) : Bool` (non-empty, length `≤ 64`, all chars `isProfileChar`, first and last chars `isAsciiAlnum` — structurally rejecting `""`, `"."`, `".."`, `"../prod"`, `"a/b"`, `"a\\b"`, NUL, leading/trailing punctuation while accepting `"team.a"`).
     - `resolveLaunchProfile (raw : String) : Except ProfileError String` (rejects `/`, `\`, NUL; trims whitespace and edge `[._-]`; falls back to `"default"` if empty).
     - `applyProfileCrud (raw : String) (st : HostState) : Except ProfileError HostState` (requires `validProfileName raw = true`; never falls back to `"default"`).
  3. **Window Geometry Clamping**:
     - `WindowRect { x, y : Int, w, h : Nat }`, `WindowBounds { x, y : Int, w, h, minW, minH : Nat }`
     - `fitAxis (pos origin : Int) (avail size : Nat) : Int`
     - `fitWindow (workArea : WindowRect) (win : WindowBounds) : WindowBounds`
  4. **Tray Menu Projection**:
     - `MenuModel { ownerReady : Bool, warningCount : Nat, overflowCount : Nat, hasQuit : Bool }`
     - `buildMenuModel (st : HostState) : MenuModel` (warning rows capped at `3`, `overflowCount = failedInstances - 3` when `ownerReady` and `failedInstances > 3`, both `0` outside `ownerReady`).
  5. **Qualified Navigation, Connection Mode & Optimistic Revision Guard**:
     - `DesktopSection := workflows | sessions | opsDeck | bots | tasksRoutines | plugins | modelsRemotes | settings`
     - `ConnectionMode := localHost | directServer (origin : String)`
     - `RouteContext { sessionId : String, remote : Option String, sourceId : Option String, configurationId : Option String }`
     - `MutationError := profileConflict | staleRevision`, `applyProfiledMutation (expectedProfile : String) (expectedRevision : Nat) (st : HostState) : Except MutationError HostState`.
  6. **Live Node Stall Watchdog UI & Runner-Authoritative Recovery Guard (`D18`)**:
     - `WatchdogBadge := active | quiet | nudgeSent | rerunTriggered | handoverRestart | stalledExhausted`
     - `WatchdogPanelInput { stepRunning, attemptMatchesLive, parentCancelled, deadlineExpired, policyEnabled : Bool, strategy : NokoSpec.Core.NodeStallWatchdog.StallStrategy, supportsFollowUp : Bool, consecutiveNudges, maxNudges, handoverRestarts, maxHandoverRestarts : Nat, lastEventStalled : Bool }`
     - `ManualWatchdogReject := notRunning | staleAttempt | parentCancelled | deadlineExpired | watchdogDisabled | strategyIsRerun | followUpUnavailable | nudgeBudgetExhausted | restartCapExhausted`
     - `decideManualNudge : WatchdogPanelInput -> Except ManualWatchdogReject Nat`
     - `decideManualHandoverRestart : WatchdogPanelInput -> Except ManualWatchdogReject Nat`
     - `projectWatchdogBadge : WatchdogPanelInput -> WatchdogBadge`
  7. **Plugins Manager UI Security Guard (`D16`, `D20`)**:
     - `UiPluginOp := install | link | unlink | update | uninstall | enable | disable | runAction`
     - `UiPluginState { isApple, isLinked, enabled : Bool, pinnedExecutable : String }`
     - `UiPluginError := appleExcludedD16 | linkedCannotUpdate | pluginDisabled`, `UiPluginOutcome { deleteSourceDir : Bool, boundExecutable : Option String }`
     - `validateUiPluginOp : UiPluginState -> UiPluginOp -> String -> Except UiPluginError UiPluginOutcome`
  8. **Direct Server Passkey Launch & Device-Exchange Lifecycle Guard**:
     - `PasskeyOrigin { isHttps, isLoopback, hasUserinfo : Bool }`, `validatePasskeyLaunch : PasskeyOrigin -> Nat -> Bool -> Bool`
     - `PendingDeviceLogin { generation : Nat, origin : String, hasDeviceSecret : Bool }`, `PasskeySessionState { targetOrigin : String, generation : Nat, pending : Option PendingDeviceLogin, hasBearerToken : Bool }`
     - `startPasskeyLogin`, `cancelPasskeyLogin`, `switchDirectServerTarget`, `completePasskeyPoll`.
- **All 14 Mandatory Substantive Theorems (`design-gpui-desktop.md` §6.2)**:
  1. `ownerReady_requires_ownerLock`
  2. `channelInsecure_and_terminated_absorbing`
  3. `graceful_quit_transitions_through_shuttingDown`
  4. `activation_policy_tracks_window_visibility` (scoped strictly to `st.phase = .ownerReady`)
  5. `window_actions_blocked_outside_owner_ready` (for all 5 non-`ownerReady` phases)
  6. `profile_name_safety_and_crud_no_fallback` (concrete negative proofs for `""`, `"."`, `".."`, `"../prod"`, `"a/b"`, positive proof for `"team.a"`, and universal CRUD no-fallback theorem)
  7. `menu_rebuild_deferred_while_open`
  8. `menu_warning_rows_bounded`
  9. `fit_window_contained_in_work_area` & `fit_window_preserves_contained`
  10. `mutation_rejects_stale_revision_or_profile`
  11. `manual_nudge_and_handover_restart_respect_cap_and_precedence` (including `maxNudges = 0`, `consecutiveNudges ≥ maxNudges`, `strategy = .rerun`, `handoverRestarts ≥ maxHandoverRestarts`, cancellation/deadline/stale-attempt rejection, and `+1` bounded accounting for both)
  12. `plugin_ui_enforces_d16_and_d20`
  13. `passkey_launch_requires_safe_origin_and_43_chars`
  14. `passkey_login_cancel_and_switch_discard_pending_and_block_stale_token`

### Pitfalls to Avoid
- Do NOT use `decide` on quantified goals that might hide assumptions, and do NOT use `bv_decide` (keep strictly to `propext`, `Classical.choice`, `Quot.sound`).
- Ensure `fitAxis` / `fitWindow` handle `Int` and `Nat` casts cleanly (`Int.ofNat` + `omega`) so both containment and preservation theorems close cleanly without warnings.
- Ensure `validProfileName` operates cleanly on `s.toList` so both concrete `rfl`/`decide` lemmas (`"."`, `".."`, `"team.a"`, etc.) and universal CRUD rejection theorems prove cleanly.

---

## Parallel Execution and Edit Safety Protocol
- Read `design-docs/specs/design-gpui-desktop.md` §6 and `formal/NokoSpec/Core/NodeStallWatchdog.lean` before writing.
- Touch ONLY this plan's declared `writePaths`:
  - `formal/NokoSpec/Desktop/GpuiStateMachine.lean`
  - `impl-plans/active/wave8-lean-gpui.md`
- `sharedPaths`: `[]`, `artifactRoots`: `[]`.

---

## Verification Commands and Required Evidence

```bash
set -euo pipefail
cd formal
lake env lean -DwarningAsError=true NokoSpec/Desktop/GpuiStateMachine.lean
if grep -rnE '\b(sorry|admit)\b' NokoSpec/Desktop/GpuiStateMachine.lean; then exit 1; else rc=$?; test "$rc" -eq 1; fi
if rg -n '@\[.*(implemented_by|extern).*\]|^\s*(private\s+)?axiom\b|^\s*unsafe\b|\bbv_decide\b' NokoSpec/Desktop/GpuiStateMachine.lean; then exit 1; else rc=$?; test "$rc" -eq 1; fi
```
Expected evidence: exit status `0`, zero warnings/errors under `-DwarningAsError=true`, zero `sorry`/`admit`/`@[implemented_by]`/`@[extern]`/`axiom`/`unsafe`/`bv_decide`, and all 14 mandatory theorem families proved.

---

## Completion Criteria
- [x] `formal/NokoSpec/Desktop/GpuiStateMachine.lean` authored with all 8 domain model sections and all 14 mandatory theorem families proved cleanly.
- [x] Standalone `lake env lean -DwarningAsError=true` and all forbidden-token scans pass with exit status `0`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored all eight GPUI domain models and the 14 required theorem families, including runner eligibility, cancellation/deadline arbitration precedence, geometry idempotence, and stale passkey poll guards.
**Verification**: Standalone Lean warning-as-error compilation and both prohibited-token scans passed. A separate `#print axioms` audit checked all 25 theorem declarations against the three-axiom allowlist. Evidence is in `tmp/plan-wave8-gpui-schedule-cutover/wave8-lean-gpui/`.
**Tasks In Progress**: Independent review and downstream Wave 2 module wiring remain pending.
**Blockers**: None for this implementation.

### Session: 2026-11-28 (Adversarial Review Revision)
**Finding Addressed**: W8-GPUI-001. Launch profile resolution now replaces disallowed characters, trims edge punctuation, truncates to 64 ASCII characters, and re-trims after truncation. The universal validity and separator rejection theorems and nine concrete regressions are proved.
**Verification**: Standalone warning-as-error Lean compilation, both prohibited-token scans, and the strict MetaM audit passed. Logs: `tmp/plan-wave8-gpui-schedule-cutover/wave8-lean-gpui/revision-{lean,terms,constructs,meta}-final.log`; the MetaM audit checked 551 declarations with zero violations.
**Next Step**: Independent review of this revision and downstream Wave 2 wiring.
