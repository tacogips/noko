# Wave 7 Child Plan: Lean 4 Specification for PluginSystem (D16, D20)

**Plan ID**: `wave7-lean-plugin-system`
**Status**: In Progress
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-server-cli-bots-ask.md` (§4, §5.1, §9 `PluginSystem.lean`, §11 `U-P6-08`/`U-P7-07`), `design-docs/specs/decisions.md` (D12, D13, D14, D16, D17, D20, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author one complete, sorry-free, warning-free Lean 4.36.0 specification and proof module:
1. `formal/NokoSpec/Services/PluginSystem.lean` (namespace `NokoSpec.Services.PluginSystem`)

This module formally specifies and proves the `D20` `herdr`-style manifest-and-subprocess plugin contract: manifest validation (rejecting excluded `kaiba/*`/Apple IDs and `sandbox = "none"`), plugin lifecycle safety (`unlink` source preservation, `disable` exclusion, `update` rejecting `Linked`), deterministic workflow-ID resolution and anti-escalation (caller arguments cannot alter the manifest-pinned executable), mandatory confinement under `SandboxIpcProfile.pluginIpc` with reserved owner path exclusion (even under ancestor mounts), unified `HostPaths` socket consistency, Stage 1 `noko_plg_` HTTP bearer dispatch without fallthrough, and unconditional denial of `ownerControl` operations on both `pluginSocket` and `apiHttp` transports (`W7-DES-02`).

The module MUST be standalone over Lean core/`Std` and `NokoSpec.Common.*` (NO cross-`NokoSpec.Services.*` imports) so Wave 1 typechecks cleanly via `lake env lean -DwarningAsError=true`.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Common/{AssocMap,ListLemmas,Rel}.lean`
- `formal/NokoSpec/Core/RunnerCore.lean` and `formal/NokoSpec/Core/SpecialistStore.lean` (for clean algebraic inductive models and non-vacuous theorem style under Lean 4.36.0 `-DwarningAsError=true`).

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Services.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling file.
- Do NOT run `lake build` in Wave 1 (use `lake env lean -DwarningAsError=true` only).
- Zero `sorry`, zero `admit` (and NEVER name any function or constructor `admit`), zero vacuous theorems, zero warnings under `-DwarningAsError=true`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable: `formal/NokoSpec/Services/PluginSystem.lean`
- **Namespace**: `NokoSpec.Services.PluginSystem`
- **Core Executable Definitions**:
  - `PluginId`, `SemVer` (`major minor patch : Nat`, `semVerGe`), `Platform` (`macos | linux`), `HostScope` (enum or structured scope type), `SandboxMode` (`auto | seatbelt | bubblewrap | container` — plus explicit `ManifestSandboxField` including `noneRejected` so manifest validation explicitly rejects `sandbox = "none"`).
  - `WorkflowIdKind` / exclusion predicates (`isExcludedWorkflowId` rejecting `kaiba/*` and Apple workflow IDs per D13/D16).
  - `ActionSpec` (`name`, `workflowIds`, `pinnedExecutable`, `declaredHostScopes`), `PluginManifest`, `validateManifest (hostPlatform : Platform) (hostVer : SemVer) (m : PluginManifest) : Except String PluginManifest`.
  - `InstallKind` (`installed | linked`), `PluginRecord` (`id`, `installKind`, `enabled`, `sourceDirDeleted : Bool`, `manifest`), `LifecycleOp` (`install | uninstall | update | link | unlink | enable | disable`), `applyLifecycle`.
  - `ResolveError` (`excluded | notFound | disabled | ambiguous`), `resolveWorkflowId (registry : List PluginRecord) (wfId : String) (callerArgs : List String) : Except ResolveError (String × String × String × List HostScope)` returning `(pluginId, actionName, pinnedExecutable, declaredHostScopes)`.
  - `HostPaths` (`appRoot`, `controlSocketPath`, `operatorSecretPath`, `apiAuthDir`, `webAuthDir`, `pluginSocketPath`), `SandboxIpcProfile` (`generalCommand | pluginIpc`), `ConfinementState` (`available : Bool`, `ipcProfile : SandboxIpcProfile`, `mountedPaths : List String`), `overlapsReservedOwnerPath (hp : HostPaths) (p : String) : Bool` (covering equal, descendant, and ancestor overlap with `controlSocketPath`, `operatorSecretPath`, `apiAuthDir`, `webAuthDir`), `launchPlugin` (failing closed when `!available`, when any mount overlaps a reserved owner path, or when `ipcProfile != .pluginIpc`; binding `injectedSocketPath := hp.pluginSocketPath`).
  - `PluginInvocationContext` (`pluginId`, `effectiveScopes`, `active : Bool`, `confinementEstablished : Bool`), `effectiveScopes (declared ceiling : List HostScope) : List HostScope`, `BearerTokenKind` (`pluginToken (digest : String) | clientKey (digest : String) | missing`), `HttpAuthPrincipal` (`plugin PluginInvocationContext | clientKey | denied401`), `dispatchHttpBearer` (Stage 1 `pluginToken` routed strictly to `PluginInvocationRegistry` with fail-closed `denied401` on unknown/revoked token and ZERO fallthrough to `clientKey`).
  - `HostTransport` (`pluginSocket | apiHttp`), `HostOperation` (`scoped (targetPlugin : Option String) (reqScope : HostScope) | ownerControl`), `authorizeHostCall (transport : HostTransport) (ctx : PluginInvocationContext) (op : HostOperation) : Bool`.
- **Mandatory Substantive Theorems**:
  1. `validateManifest_sound`: accepted manifest has valid non-excluded ID, zero excluded Apple/kaiba workflow IDs, unique action names, non-`"none"` sandbox mode, compatible `hostPlatform`, and `semVerGe hostVer m.minNokoVersion = true`.
  2. `unlink_preserves_linked_source`: applying `.unlink` to a `linked` plugin record never sets `sourceDirDeleted = true`.
  3. `update_rejects_linked`: applying `.update` to a `linked` plugin record always fails.
  4. `disable_blocks_resolution`: disabling a plugin prevents its workflow IDs from resolving to an enabled binding.
  5. `resolveWorkflowId_rejects_excluded`: any `kaiba/*` or Apple workflow ID always fails with `.excluded`.
  6. `resolveWorkflowId_fails_closed_on_ambiguous`: `>= 2` enabled matches always fail with `.ambiguous`.
  7. `resolveWorkflowId_invariant_to_caller_args`: `resolveWorkflowId reg wfId args1 = resolveWorkflowId reg wfId args2` (caller arguments cannot alter the manifest-pinned executable or scopes).
  8. `launchPlugin_fails_closed_without_confinement`: `launchPlugin` rejects whenever `available = false` or any mount overlaps a reserved owner path (including ancestor mounts).
  9. `launchPlugin_socket_path_matches_bound`: whenever `launchPlugin` succeeds, `injectedSocketPath = hp.pluginSocketPath`, `injectedSocketPath ≠ hp.controlSocketPath`, `ipcProfile = .pluginIpc`, and `confinementEstablished = true`.
  10. `dispatchHttpBearer_plugin_token_no_fallthrough`: an unknown or revoked `BearerTokenKind.pluginToken` ALWAYS yields `.denied401` regardless of `clientKey` store state; an active plugin token yields `.plugin ctx`.
  11. `effectiveScopes_subset_and_empty_default`: every scope in `effectiveScopes declared ceiling` belongs to both `declared` and `ceiling`, and `effectiveScopes [] ceiling = []`.
  12. `authorizeHostCall_revoked_denies_all`: when `ctx.active = false`, `authorizeHostCall t ctx op = false` for all `t` and `op`.
  13. `authorizeHostCall_owner_control_always_denied`: `authorizeHostCall t ctx .ownerControl = false` for EVERY transport (`pluginSocket` and `apiHttp`) and EVERY `PluginInvocationContext`.
  14. `authorizeHostCall_scoped_iff`: a scoped call succeeds iff `ctx.active = true`, `ctx.confinementEstablished = true`, `reqScope ∈ ctx.effectiveScopes`, and plugin-scoped target matches `ctx.pluginId`.

---

## Parallel Execution and Edit Safety Protocol
- Read `design-docs/specs/design-server-cli-bots-ask.md` §4 & §9 freshly before authoring.
- Touch ONLY this plan's declared `writePaths` (`sharedPaths: []`, `artifactRoots: []`):
  - `formal/NokoSpec/Services/PluginSystem.lean`
  - `impl-plans/active/wave7-lean-plugin-system.md`

---

## Verification Commands and Required Evidence

```bash
cd formal \
  && lake env lean -DwarningAsError=true NokoSpec/Services/PluginSystem.lean \
  && ! grep -rnE '\b(sorry|admit)\b' NokoSpec/Services/PluginSystem.lean
```
Expected evidence: exit status `0`, zero warnings/errors, zero `sorry`/`admit`.

---

## Completion Criteria
- [x] `formal/NokoSpec/Services/PluginSystem.lean` authored with all 14 mandatory theorem families proved cleanly without `sorry` or `admit`.
- [x] Standalone Lean verification command passes with exit status `0` under `-DwarningAsError=true`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored the standalone plugin model and 14 theorem families; standalone warning-as-error and forbidden-token verification passed (exit 0).
**Evidence**: `tmp/plan-wave7-server-cli-bots-ask/wave7-lean-plugin-system/verification-final-015.log`.
**Tasks In Progress**: Independent review; serial service wiring belongs to the downstream plan.
**Blockers**: None.
