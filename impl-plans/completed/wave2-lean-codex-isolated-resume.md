# Wave 2 Child Plan: Lean 4 Codex Isolated Resume & Guarded Auth Write-Back Specification

**Plan ID**: `wave2-lean-codex-isolated-resume`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§5.3, §6, §7.2 item 6, §8.2 item 2), `design-docs/specs/decisions.md` (D1-D13, D15, D17, D19, D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `formal/NokoSpec/Agents/CodexIsolatedResume.lean`
- `impl-plans/active/wave2-lean-codex-isolated-resume.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Implement and prove `formal/NokoSpec/Agents/CodexIsolatedResume.lean` (`namespace NokoSpec.Agents.CodexIsolatedResume`) as a substantive, warning-clean, sorry-free Lean 4.36.0 formal specification covering Codex `app-server` total flag translation, isolated `CODEX_HOME` provisioning, private `0600` file-backed `auth.json` staging (never symlinked), ephemeral vs non-ephemeral session linking, shared-writer coordination gating, durability confirmation (`FailedBeforePublish | PublishedUnconfirmed | Durable`), unchanged-stage cleanup vs changed-stage conflict preservation, two-process serialized close safety, symlink-safe teardown, ephemeral crash finality, and fail-closed approval refusal.

## Explicit Non-Goals & Forbidden Paths

- Do NOT edit `formal/NokoSpec/Agents.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, or `formal/NokoSpec/Common/*.lean` (Wave 2 `wave2-lean-wiring` owns umbrella/root wiring).
- Do NOT invoke `lake build` in this Wave 1 parallel plan (use read-only `LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true` to check this file without mutating `formal/.lake/`).
- Import ONLY `NokoSpec.Common.*` (`ListLemmas`).
- ZERO `sorry`, ZERO `admit`, ZERO custom `axiom` declarations, ZERO warnings under `-DwarningAsError=true`, ZERO emojis.

## Reference Patterns to Imitate

- Lean 4.36.0 style and helper reuse:
  - `formal/NokoSpec/Common/ListLemmas.lean`
  - `formal/NokoSpec/Common/GoogleTokenSource.lean`, `formal/NokoSpec/Common/WriteRetry.lean`
- Authoritative semantics: `design-docs/specs/design-aiagents-acp.md` §5.3, §6, §7.2 (6), §8.2 item 2.

## Exact File-Level Deliverables & Theorem Inventory

### `formal/NokoSpec/Agents/CodexIsolatedResume.lean` (`namespace NokoSpec.Agents.CodexIsolatedResume`)
- **Imports**: `NokoSpec.Common.ListLemmas`.
- **Core Model**:
  - `CodexFlag` (mapped flags: `config`, `enable`, `disable`, `strictConfig`, `sandbox`, `askForApprovalValid`, `askForApprovalOnFailure`, `fullAuto`, `dangerouslyBypass`, `profile`, `image`, `model`, `cd`, `outputSchema`, `ignoreUserConfig`, `ignoreRules`, `ephemeral`; documented no-ops: `skipGitRepoCheck`, `json`, `color`; unknown/positional: `unsupported (name : String)`), `TranslateOutcome` (`mapped | noop | invalidParams (-32602)`), `translateFlag`, `translateSession (flags : List CodexFlag) (hasResumeId : Bool)`.
  - `HomeEntry` (`authJson | sessions | sessionIndex | threadWriterLocks | configToml | rules | agentsMd | prompts | skills | plugins | sqliteState`), `AuthStageMode` (`privateFileCopy | absentOptional`), `IsolationPlan` (`privateHome : Bool`, `ephemeral : Bool`, `authStageMode : AuthStageMode`, `linkedEntries : List HomeEntry`), `planIsolation`.
  - `ChildWriteKind` (`inPlaceRewrite | atomicRename`) + `applyChildWrite` showing shared `user_home/auth.json` stays untouched during child execution because `authStageMode` is never a symlink.
  - `StagedAuthState` (`absent | unchanged | changedPrivateRegular | untrustedOrInvalid`), `CoordinationState` (`verified | unavailable`), `SharedAuthState` (`digest : Nat`, `durable : Bool`), `WriteBackResult` (`failedBeforePublish | publishedUnconfirmed | durable`), `SyncResult` (`ok | failed`), `CleanupAction` (`noWriteRemove | confirmAndRemove | writeAndRemove | keepHomeWithError`), `cleanup (baseline candidate : Nat) (stagedAuth : StagedAuthState) (coord : CoordinationState) (shared : SharedAuthState) (wb : WriteBackResult) (sync : SyncResult) : SharedAuthState × CleanupAction`:
    - `absent` -> `(shared, .noWriteRemove)`
    - `unchanged` -> `(shared, .noWriteRemove)` (preserves any externally refreshed `shared.digest = E ≠ baseline` and removes `private_home`!)
    - `untrustedOrInvalid` -> `(shared, .keepHomeWithError)`
    - `changedPrivateRegular`:
      - if `coord = .unavailable` -> `(shared, .keepHomeWithError)`
      - if `coord = .verified`:
        - if `shared.digest = baseline`:
          - `wb = .durable` -> `({ digest := candidate, durable := true }, .writeAndRemove)`
          - `wb = .publishedUnconfirmed` -> `({ digest := candidate, durable := false }, .keepHomeWithError)`
          - `wb = .failedBeforePublish` -> `(shared, .keepHomeWithError)`
        - else if `shared.digest = candidate`:
          - `sync = .ok` -> `({ digest := candidate, durable := true }, .confirmAndRemove)`
          - `sync = .failed` -> `(shared, .keepHomeWithError)`
        - else (`shared.digest ≠ baseline ∧ shared.digest ≠ candidate`, conflict):
          - `(shared, .keepHomeWithError)`
  - `TeardownOp` (`unlinkSymlink (e : HomeEntry) | removePrivateContainer`), `teardownPlan` proving symlinks are unlinked before container removal without modifying `userHome` targets.
  - `SessionPhase` (`open_ | running | interrupted | crashed | dead | closed`), `onCrash (ephemeral : Bool)`, `canStartTurn`.
  - `ApprovalInput` (`cancelled | unknownOption | permissionNone | approved | declined`), `ApprovalResponse` (`accept | refuseOrCancel`), `mapApproval`.
- **Required Substantive Theorems (exact names — all 18)**:
  1. `translate_total_no_silent_drop`: every `CodexFlag` maps to `.mapped`, is one of the 3 documented no-ops (`skipGitRepoCheck | json | color`), or returns `.invalidParams`.
  2. `isolation_flags_imply_private_home`: presence of `ignoreUserConfig` or `ignoreRules` sets `privateHome = true`.
  3. `ephemeral_resume_rejected`: `ephemeral` flag combined with `hasResumeId = true` returns invalid-params error (`-32602`).
  4. `isolated_links_exclude_user_config_and_auth`: `linkedEntries` never contains `authJson`, `configToml`, `rules`, `agentsMd`, `prompts`, `skills`, `plugins`, or `sqliteState`.
  5. `child_writes_confined_until_guarded_close`: for both `inPlaceRewrite` and `atomicRename`, child writes inside `private_home` leave shared `user_home/auth.json` unchanged.
  6. `ephemeral_omits_thread_storage_links`: when `ephemeral = true`, `sessions`, `sessionIndex`, and `threadWriterLocks` are absent from `linkedEntries`.
  7. `non_ephemeral_isolated_links_sessions`: when `privateHome = true ∧ ephemeral = false`, `HomeEntry.sessions ∈ linkedEntries`.
  8. `uncoordinated_shared_writer_refuses_publish_and_keeps_home`: `stagedAuth = .changedPrivateRegular ∧ coord = .unavailable → cleanup ... = (shared, .keepHomeWithError)`.
  9. `credentials_never_discarded`: whenever `(cleanup ...).2` removes `private_home` (`noWriteRemove`, `confirmAndRemove`, or `writeAndRemove`), either `stagedAuth = .absent`, `stagedAuth = .unchanged`, or (`stagedAuth = .changedPrivateRegular ∧ coord = .verified ∧ ((shared.digest = baseline ∧ wb = .durable) ∨ (shared.digest = candidate ∧ sync = .ok))`), and in the `changedPrivateRegular` removal cases the resulting `shared'` has `shared'.digest = candidate ∧ shared'.durable = true`.
  10. `post_rename_sync_failure_keeps_home`: `changedPrivateRegular` + `verified` + `shared.digest = baseline` + `wb = .publishedUnconfirmed` yields `({ digest := candidate, durable := false }, .keepHomeWithError)`.
  11. `equal_retry_requires_durability_confirmation`: under `verified`, `changedPrivateRegular`, `shared.digest = candidate` (with `candidate ≠ baseline`): returns `({ digest := candidate, durable := true }, .confirmAndRemove)` iff `sync = .ok`, and `(shared, .keepHomeWithError)` when `sync = .failed`.
  12. `unchanged_stage_removes_home_and_preserves_shared` (**W2-CODEX-CONFLICT**): for any `shared` (including externally refreshed `shared.digest ≠ baseline`), `stagedAuth = .unchanged → cleanup ... = (shared, .noWriteRemove)`.
  13. `untrusted_or_conflicted_preserves_shared_and_keeps_home` (**W2-CODEX-CONFLICT**): whenever `stagedAuth = .untrustedOrInvalid ∨ (stagedAuth = .changedPrivateRegular ∧ shared.digest ≠ baseline ∧ shared.digest ≠ candidate)`, `cleanup ... = (shared, .keepHomeWithError)`.
  14. `serialized_concurrent_closes_never_clobber`: under `coord = .verified`, starting from `shared0 = { digest := b, durable := true }` with `r1 ≠ b`, if Close 1 publishes `r1` (`wb1 = .durable` or `.publishedUnconfirmed`), then for Close 2 (`changedPrivateRegular`, candidate `r2`): when `r2 ≠ r1`, Close 2 preserves `digest = r1` and returns `.keepHomeWithError`; when `r2 = r1`, Close 2 returns `.confirmAndRemove` with `durable = true` iff `sync2 = .ok` and otherwise returns `.keepHomeWithError`.
  15. `pre_rename_failure_preserves_baseline_eligibility`: under `coord = .verified`, starting from `shared0.digest = b`, if Close 1 leaves `shared.digest = b` (either `stagedAuth1 = .unchanged` or `wb1 = .failedBeforePublish`), Close 2 observes `digest = b` and follows the baseline rule for all `r2`/`wb2` cases.
  16. `symlinks_unlinked_before_destroy`: every `unlinkSymlink` precedes `removePrivateContainer` and leaves `userHome` targets untouched.
  17. `ephemeral_crash_is_terminal`: crashing in ephemeral mode transitions to `.dead` (never resumable); non-ephemeral crash transitions to `.crashed` (resumable); `canStartTurn .closed = false` and `canStartTurn .dead = false`.
  18. `approval_cancel_never_accepts`: `cancelled`, `unknownOption`, and `permissionNone` never map to `.accept`.

## Critical Pitfalls to Avoid

- **W2-CODEX-CONFLICT**: `untrusted_or_conflicted_preserves_shared_and_keeps_home` MUST guard its digest-conflict disjunct with `stagedAuth = .changedPrivateRegular` so it does NOT contradict `unchanged_stage_removes_home_and_preserves_shared` when an external writer refreshes shared auth `E ≠ b` while staged auth is `.unchanged`.
- Notice in `equal_retry_requires_durability_confirmation`: when `candidate = baseline` vs `candidate ≠ baseline`, check how `cleanup` orders `shared.digest = baseline` vs `shared.digest = candidate`! Because `changedPrivateRegular` represents a changed credential (`candidate ≠ baseline`), stating `(hneq : candidate ≠ baseline)` (or ordering `if shared.digest = candidate` vs `if shared.digest = baseline`) makes `equal_retry_requires_durability_confirmation` and `serialized_concurrent_closes_never_clobber` completely airtight!
- Watch `-DwarningAsError=true` on unused variables and `simp` warnings.

## Edit Safety & Drift Protocol

- Read `formal/NokoSpec/Common/ListLemmas.lean` fresh before writing.
- Modify ONLY the two declared `writePaths`; update only this plan's Progress Log after verification succeeds.

## Tasks

### TASK-001: Implement and Prove `formal/NokoSpec/Agents/CodexIsolatedResume.lean`
**Status**: Completed
**Parallelizable**: No (single module)
**Deliverables**: `formal/NokoSpec/Agents/CodexIsolatedResume.lean`

## Completion Criteria

- [x] `formal/NokoSpec/Agents/CodexIsolatedResume.lean` implements the full model and proves all 18 required theorems with zero `sorry`/`admit`/`axiom`.
- [x] File passes `LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true formal/NokoSpec/Agents/CodexIsolatedResume.lean` with exit code 0 and zero warnings.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave2`:
```bash
LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true formal/NokoSpec/Agents/CodexIsolatedResume.lean
! grep -rnE '\b(sorry|admit)\b|^\s*axiom\b' formal/NokoSpec/Agents/CodexIsolatedResume.lean
```
Expected evidence: both commands exit 0 with zero warnings and zero placeholder matches.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Plan specification created.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 implementation and scoped verification.
**Notes**: Implemented the 18 specified theorems, private auth staging, coordinated conflict handling, and durability confirmation. Read-only Lean verification and placeholder scan passed; formal review and umbrella wiring remain downstream.
