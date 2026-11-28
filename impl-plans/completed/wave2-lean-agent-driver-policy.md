# Wave 2 Child Plan: Lean 4 AI Agent Driver Policy Specification

**Plan ID**: `wave2-lean-agent-driver-policy`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§1.2, §5.1, §5.2, §5.4, §5.5, §7.2 item 5), `design-docs/specs/decisions.md` (D12, D14, D17, D19, D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `formal/NokoSpec/Agents/AgentDriverPolicy.lean`
- `impl-plans/active/wave2-lean-agent-driver-policy.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Implement and prove `formal/NokoSpec/Agents/AgentDriverPolicy.lean` (`namespace NokoSpec.Agents.AgentDriverPolicy`) as a substantive, warning-clean, sorry-free Lean 4.36.0 specification covering all AI Agents vendor dispatch, readiness, environment isolation, CLI flag validation (`--permission` vs `--permissions` + `--agent`), reserved host-runtime env rejection, permission option selection, tool-policy presets, fail-closed template binding (missing/null vs shadowing/injection), and transcription failure classification invariants.

## Explicit Non-Goals & Forbidden Paths

- Do NOT edit `formal/NokoSpec/Agents.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, or `formal/NokoSpec/Common/*.lean` (Wave 2 `wave2-lean-wiring` owns umbrella/root wiring).
- Do NOT invoke `lake build` in this Wave 1 parallel plan (use read-only `LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true` to check this file without mutating `formal/.lake/`).
- Import ONLY `NokoSpec.Common.*` (`AssocMap`, `ListLemmas`).
- ZERO `sorry`, ZERO `admit`, ZERO custom `axiom` declarations, ZERO warnings under `-DwarningAsError=true`, ZERO emojis.

## Reference Patterns to Imitate

- Lean 4.36.0 style and helper reuse:
  - `formal/NokoSpec/Common/AssocMap.lean` (`AssocMap.Map`, `lookup`)
  - `formal/NokoSpec/Common/GoogleTokenSource.lean` (compact total inductive decision functions + decidable case proofs)
  - `formal/NokoSpec/Common/WriteRetry.lean`
- Authoritative semantics: `design-docs/specs/design-aiagents-acp.md` §1.2, §5.1, §5.2, §5.4, §5.5, §7.2 (5).

## Exact File-Level Deliverables & Theorem Inventory

### `formal/NokoSpec/Agents/AgentDriverPolicy.lean` (`namespace NokoSpec.Agents.AgentDriverPolicy`)
- **Imports**: `NokoSpec.Common.AssocMap`, `NokoSpec.Common.ListLemmas`.
- **Core Model**:
  - `Vendor` (all 9 ordered vendors): `claudeCode | codex | cursor | antigravity | cursorApi | openai | anthropic | gemini | openrouter`.
  - Total capability predicates: `isCLI`, `supportsMCP` (`claudeCode | codex`), `supportsModels` (`!isCLI`), `supportsUsage` (`claudeCode | codex`), `supportsTranscription` (`openai | gemini | openrouter`).
  - `DriverTarget` (9 distinct concrete targets) + total `dispatch : Vendor → DriverTarget`.
  - `ReadinessFacts` (`vendor`, `versionSupported : Bool`, `available : Bool`) + `ReadinessStatus` (`ready | unavailable (detail : ReadinessDetail)`) + `classifyReadiness` distinguishing unsupported version, missing CLI executable, and missing API credential.
  - `CliClientFlags` (`hasAgent : Bool`, `hasPermissions : Bool`, `hasPermissionPolicy : Bool`, `permissionsBeforeAgent : Bool`) + `CliParseResult` (`ok | usageError`) + `parseCliClientFlags`: rejects `hasPermissions = true ∧ hasAgent = true` as `usageError` (exit 2) regardless of flag order, while allowing `hasPermissionPolicy = true` (`--permission`) with `hasAgent = true`.
  - `EnvSupply` (`missing | provided (vars : AssocMap.Map String String)`) + `openSessionWithEnv : EnvSupply → SessionStartResult` (`envNotProvided` iff `missing`; `provided []` allowed).
  - `reservedRuntimeEnvVars : List String`: all 18 reserved names (`NOKO_*`, `RIELA_*`, `VEMNA_*` x `{AGENT_BACKEND, WORKFLOW_ID, SESSION_ID, STEP_ID, NODE_ID, EXECUTION_INDEX}`) + `validateProvider` rejecting any `apiKeyEnv ∈ reservedRuntimeEnvVars`.
  - `PermissionPolicy` (`cancel | allow | reject`), `PermissionOptionKind` (`allowOnce | allowAlways | rejectOnce | rejectAlways | other (s : String)`), `PermissionOption` (`id : String`, `kind : PermissionOptionKind`), `PermissionDecision` (`cancelled | selected (id : String)`), `selectPermissionOption`: `cancel` always returns `cancelled`; `allow`/`reject` only selects an option present in `offered` with matching allow/reject kind (never selects `other _`, never selects unoffered ID).
  - `ToolPolicyPreset` (`noTools | webSearch`), `supportsPreset : Vendor → ToolPolicyPreset → Bool` (`claudeCode | codex | openai | anthropic | gemini` support both; `cursorApi` supports `noTools` only; `cursor | antigravity` reject both).
  - `TemplateBindingState` (`missing | nullVal | present (val : String)`), `TemplateInput` (`hasTemplateRef : Bool`, `trustedBinding : TemplateBindingState`, `shadowedByUpstream : Bool`, `hasNulOrOversize : Bool`, `injectsNewline : Bool`, `startsWithTemplateAndDash : Bool`), `TemplateOutcome` (`ok | templateResolutionFailed | policyBlocked | invalidInput`), `checkTemplate`:
    - When `hasTemplateRef = true`: checks `trustedBinding` FIRST — `missing` or `nullVal` -> `templateResolutionFailed` (never falls back to empty string); then `shadowedByUpstream` -> `policyBlocked`; then `hasNulOrOversize` -> `invalidInput`; then `injectsNewline ∨ startsWithTemplateAndDash` -> `policyBlocked`; else `ok`.
    - When `hasTemplateRef = false` (literal argument): checks `hasNulOrOversize` -> `invalidInput`, else `ok`.
  - `TranscriptionFailureInput` (`transportError : Bool`, `vendorQuota : Bool`, `vendorRateLimit : Bool`, `httpStatus : Nat`) + `TranscriptionFailureKind` (`quotaExhausted | rateLimited | serverError | authFailed | invalidRequest | transport | unknown`) + `classifyTranscriptionFailure` (transport error -> `transport`; vendor quota/rate codes override generic HTTP status; `401`/`403` -> `authFailed`; `429` -> `rateLimited`; `500..=599` -> `serverError`; `400..=499` -> `invalidRequest`; else `unknown`).
- **Required Substantive Theorems (exact names)**:
  1. `dispatch_total_and_injective`: `∀ v₁ v₂ : Vendor, dispatch v₁ = dispatch v₂ → v₁ = v₂` (and every `Vendor` maps to a concrete `DriverTarget`).
  2. `readiness_iff_version_and_resource`: `classifyReadiness f = .ready ↔ f.versionSupported = true ∧ f.available = true`, plus CLI-vs-API unavailable detail distinction.
  3. `mcp_implies_cli`: `∀ v : Vendor, supportsMCP v = true → isCLI v = true`.
  4. `permissions_with_agent_rejected`: for any `CliClientFlags` with `hasPermissions = true ∧ hasAgent = true` (regardless of `permissionsBeforeAgent` or `hasPermissionPolicy`), `parseCliClientFlags flags = .usageError`.
  5. `missing_env_always_rejected`: `openSessionWithEnv .missing = .envNotProvided` and `openSessionWithEnv (.provided []) = .ok`.
  6. `reserved_env_rejected_in_provider`: any `apiKeyEnv ∈ reservedRuntimeEnvVars` is rejected by `validateProvider`.
  7. `permission_policy_only_selects_offered`: if `selectPermissionOption policy offered = .selected id`, then `∃ opt ∈ offered, opt.id = id` with matching non-`other` allow/reject kind; and `selectPermissionOption .cancel offered = .cancelled`.
  8. `preset_support_sound`: `antigravity` and `cursor` return `false` for all presets; `cursorApi` returns `false` for `webSearch` and `true` for `noTools`.
  9. `template_missing_or_null_rejected`: whenever `hasTemplateRef = true` and `trustedBinding` is `.missing` or `.nullVal`, `checkTemplate input = .templateResolutionFailed` (never `.ok`), while a clean present unshadowed trusted binding returns `.ok`.
  10. `template_injection_blocked`: whenever `hasTemplateRef = true` and `trustedBinding = .present _`, upstream shadowing (`shadowedByUpstream = true`) or (when `!hasNulOrOversize`) injected newlines or `{{`-originating leading `-` options yield `.policyBlocked`.
  11. `transcription_classification_precedence`: transport error -> `.transport`; vendor quota/rate overrides HTTP status; `401`/`403` -> `.authFailed`; `500 ≤ status ∧ status ≤ 599` (without transport/quota/rate override) -> `.serverError`.

## Critical Pitfalls to Avoid

- **W2-POLICY-BINDING**: Keep `template_missing_or_null_rejected` (`templateResolutionFailed`) strictly separate from `template_injection_blocked` (`policyBlocked`) and `invalidInput`; never collapse missing/null into `policyBlocked` or `ok`.
- Distinguish `--permission` (`hasPermissionPolicy`, allowed with `--agent`) from `--permissions` (`hasPermissions`, rejected with `--agent`).
- Unknown `PermissionOptionKind.other _` MUST NEVER be selected as allow or reject.
- Watch `-DwarningAsError=true` on unused variables and `simp` warnings.

## Edit Safety & Drift Protocol

- Read `formal/NokoSpec/Common/{AssocMap,ListLemmas}.lean` fresh before writing.
- Modify ONLY the two declared `writePaths`; update only this plan's Progress Log after verification succeeds.

## Tasks

### TASK-001: Implement and Prove `formal/NokoSpec/Agents/AgentDriverPolicy.lean`
**Status**: Completed
**Parallelizable**: No (single module)
**Deliverables**: `formal/NokoSpec/Agents/AgentDriverPolicy.lean`

## Completion Criteria

- [x] `formal/NokoSpec/Agents/AgentDriverPolicy.lean` implements all models and proves all 11 required theorems with zero `sorry`/`admit`/`axiom`.
- [x] File passes `LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true formal/NokoSpec/Agents/AgentDriverPolicy.lean` with exit code 0 and zero warnings.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave2`:
```bash
LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true formal/NokoSpec/Agents/AgentDriverPolicy.lean
! grep -rnE '\b(sorry|admit)\b|^\s*axiom\b' formal/NokoSpec/Agents/AgentDriverPolicy.lean
```
Expected evidence: both commands exit 0 with zero warnings and zero placeholder matches.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Plan specification created.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 implemented the driver policy models and all 11 proofs.
**Verification**: Standalone Lean warning-as-error and placeholder checks passed; no lake build was invoked.
**Notes**: Formal review and umbrella wiring remain downstream.
