# Wave 7 Child Plan: Lean 4 Specification for AskRouterPolicy

> Historical Wave 7 planning record. The [D25 execution schedule](../SCHEDULE.md#d25-scope-and-merge-gate) controls current work and acceptance. Do not dispatch superseded scope from this record.

**Plan ID**: `wave7-lean-ask-router`
**Status**: Ready
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-server-cli-bots-ask.md` (§8, §9 `AskRouterPolicy.lean`, §11 `U-P7-06`/`U-P7-09`/`U-P7-13`), `design-docs/specs/design-workflow-runner.md` (§5.2 `delete_family_tx`), `design-docs/specs/decisions.md` (D17, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author one complete, sorry-free, warning-free Lean 4.36.0 specification and proof module:
1. `formal/NokoSpec/Services/AskRouterPolicy.lean` (namespace `NokoSpec.Services.AskRouterPolicy`)

This module formally specifies and proves the Ask Noko router and confirmation engine: single-context validation, `selectTransport` (`mcp | rounds`, refusing `official/cursor-sdk`), the exact 18-tool catalog (16 read + 2 proposal), host-authenticated `AskTurnAuthority` with `resolveMcpTurnAuthority` proving MCP-vs-rounds authorization equivalence and `{name, serverName, connection}` `remote_list` projection (`W7-DES-07`), numeric budget conservation invariants, proposal & confirm-time scope/live-revalidation soundness (`U-P7-09`), single-decision 24h expiry, retention-aware action-attributable crash recovery (`W7-DES-08`, classifying both unattributed matches and `prunableLookupIncomplete` as absorbing `indeterminate` with zero automatic replay), and draft secret non-exposure (`$rielaRetain`).

The module MUST be standalone over Lean core/`Std` and `NokoSpec.Common.*` (NO cross-`NokoSpec.Services.*` imports) so Wave 1 typechecks cleanly via `lake env lean -DwarningAsError=true`.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Common/{AssocMap,ListLemmas,Rel}.lean`
- `formal/NokoSpec/Core/NodeStallWatchdog.lean` and `formal/NokoSpec/Core/RunnerCore.lean` (for clean state-machine invariants and trace proofs under Lean 4.36.0 `-DwarningAsError=true`).

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Services.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling file.
- Do NOT run `lake build` in Wave 1 (use `lake env lean -DwarningAsError=true` only).
- Zero `sorry`, zero `admit` (and NEVER name any function or constructor `admit`), zero vacuous theorems, zero warnings under `-DwarningAsError=true`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable: `formal/NokoSpec/Services/AskRouterPolicy.lean`
- **Namespace**: `NokoSpec.Services.AskRouterPolicy`
- **Core Executable Definitions**:
  - **Context & Transport Selection**: `AskContext` (`none | session String | bot String | workflow String`), `validateContextFlags (hasSession hasBot hasWorkflow : Bool) : Bool` (at most one true); `AskBackend` (`codexAgent | claudeCodeAgent | cursorCliAgent | officialOpenAI | officialAnthropic | officialGemini | officialCursorSdk`), `ToolTransport` (`mcp | rounds`), `selectTransport (b : AskBackend) (absExe : Bool) (overrideRounds : Bool) (scripted : Bool) : Option ToolTransport` (returning `none` for `officialCursorSdk`, `some .mcp` iff `b ∈ {codexAgent, claudeCodeAgent} ∧ absExe ∧ !overrideRounds ∧ !scripted`, else `some .rounds`).
  - **Exact 18-Tool Catalog & Host-Authenticated `AskTurnAuthority` (`W7-DES-07`)**:
    - `AskToolName` inductive with all exact 18 constructors (`session_list`, `session_status`, `session_progress`, `session_health`, `session_logs`, `ops_overview`, `bot_list`, `bot_board`, `bot_activity`, `routine_list`, `workflow_list`, `workflow_inspect`, `workflow_validate`, `definition_history`, `model_catalog`, `remote_list`, `propose_action`, `propose_workflow`), `toolIsRead : AskToolName -> Bool` (16 true, 2 false).
    - `ApiScope` (`read | operate | admin`), `AskTurnAuthority` (`localOwner | paired ApiScope`), `TurnStatus` (`running | completed | cancelled | interrupted`), `TurnAuthRecord` (`turnId`, `status`, `tokenDigest`, `authority : AskTurnAuthority`), `McpHandoffInput` (`turnId`, `presentedDigest : Option String`, `workflowScopeArg : Option String`, `childIsHostUid : Bool`), `resolveMcpTurnAuthority (rec : TurnAuthRecord) (handoff : McpHandoffInput) : Option AskTurnAuthority` (returning `some rec.authority` iff `rec.status == .running ∧ handoff.presentedDigest == some rec.tokenDigest`, completely independent of `workflowScopeArg` and `childIsHostUid`).
    - `authorizeRemoteListTool (auth : Option AskTurnAuthority) : Bool` (`some .localOwner | some (.paired .admin) => true | _ => false`).
    - `RemoteRecordFull` (`name`, `serverName`, `connection`, `address`, `serverId`, `grantId`, `scope`, `lastSeenAt`), `RemoteListItem` (`name`, `serverName`, `connection`), `projectRemoteListItem : RemoteRecordFull -> RemoteListItem`.
  - **Budget Conservation**: `AskBudgets` (defaults `maxTurns := 50`, `maxMessages := 200`, `maxToolCallsPerTurn := 24`, `maxToolCallsPerConv := 400`, `maxToolBytesPerTurn := 262144`, `maxToolBytesPerConv := 4194304`), `AskUsage`, `checkTurnAdmission`, `reserveToolCall`, `addToolBytes`.
  - **Confirmed Actions, Scope Propagation & Retention-Aware Action-Attributable Recovery (`U-P7-06`, `U-P7-09`, `W7-DES-08`)**:
    - `ActionKind` (`stopSession | rerunSession | answerBotRequest | setBotPaused | applyWorkflowDraft | applyWorkflowStore`), `validateProposeAction (k : ActionKind) : Bool` (true iff operational kind, rejecting `applyWorkflowDraft`/`applyWorkflowStore`).
    - `ActionStatus` (`pending | confirming | confirmed | failed | indeterminate | dismissed`), `isTerminal : ActionStatus -> Bool`.
    - `RecoveryEvidence` (`attributedCommitted (actionId : String) | conclusiveNotApplied | prunableLookupIncomplete | unattributedOrUncertain`), `ActionRecord` (`actionId`, `kind`, `status`, `createdAt`, `replayCount : Nat`, `registryMutations : Nat`), `decideAction (act : ActionRecord) (now : Nat) (confirm : Bool) : Option ActionRecord` (requires `status == .pending ∧ now < createdAt + 86400`), `confirmAction (act : ActionRecord) (callerScope : ApiScope) (liveTargetMatches : Bool) (liveMutableValid : Bool) : Option ActionRecord`, `recoverConfirming (act : ActionRecord) (ev : RecoveryEvidence) : ActionRecord` (maps `attributedCommitted id` with `id == act.actionId` -> `confirmed`; mismatched `id` -> `indeterminate`; `conclusiveNotApplied` -> `failed`; `prunableLookupIncomplete` -> `indeterminate`; `unattributedOrUncertain` -> `indeterminate`; NEVER increments `replayCount`).
  - **Draft Secret Projection**: `DraftField` (`plain String | protectedSecret String`), `ProjectedField` (`plain String | retainHandle String | redacted`), `projectDraft (fields : List DraftField) : List ProjectedField`.
- **Mandatory Substantive Theorems**:
  1. `selectTransport_iff_and_cursor_refused`: `selectTransport .officialCursorSdk a r s = none`; `selectTransport b a r s = some .mcp ↔ (b = .codexAgent ∨ b = .claudeCodeAgent) ∧ a = true ∧ r = false ∧ s = false`.
  2. `mcp_authority_ignores_uid_and_workflow_scope`: `resolveMcpTurnAuthority` is invariant to `workflowScopeArg` and `childIsHostUid`, and returns `none` whenever `rec.status ≠ .running` or `presentedDigest ≠ some rec.tokenDigest`.
  3. `mcp_rounds_remote_list_equivalence`: with a valid running turn handoff, `authorizeRemoteListTool (resolveMcpTurnAuthority rec handoff) = authorizeRemoteListTool (some rec.authority)` across ALL principals (`localOwner`, `paired .admin`, `paired .operate`, `paired .read`); missing/invalid handoff always denies `remote_list`; `projectRemoteListItem` is invariant to `address`, `serverId`, `grantId`, `scope`, and `lastSeenAt`.
  4. `budgets_conserved`: `checkTurnAdmission`, `reserveToolCall`, and `addToolBytes` preserve all budget upper bounds (`turns ≤ 50`, `messages ≤ 200`, `toolCallsTurn ≤ 24`, `toolCallsConv ≤ 400`, `bytesTurn ≤ 262144`, `bytesConv ≤ 4194304`).
  5. `propose_and_confirm_soundness`: `validateProposeAction` rejects `applyWorkflowDraft` and `applyWorkflowStore`; `confirmAction` rejects insufficient `callerScope`, drifted `liveTargetMatches = false`, or `liveMutableValid = false`; `applyWorkflowDraft` produces `registryMutations = 0`.
  6. `action_single_decision_expiry_and_absorbing`: `decideAction` rejects at `now ≥ createdAt + 86400` and rejects any non-`pending` status; terminal states `{confirmed, failed, indeterminate, dismissed}` are absorbing under both `decideAction` and `recoverConfirming`.
  7. `recoverConfirming_action_attributable_and_retention_aware`: for a `confirming` action `act`, `recoverConfirming act ev` yields `.confirmed` **iff** `ev = .attributedCommitted act.actionId`, yields `.failed` **iff** `ev = .conclusiveNotApplied`, yields `.indeterminate` on `prunableLookupIncomplete`, `unattributedOrUncertain`, or wrong-action `attributedCommitted otherId`, AND preserves `replayCount` unchanged (`zero automatic replay`).
  8. `projectDraft_no_plaintext_secret`: no `protectedSecret` ever maps to `ProjectedField.plain`.

---

## Parallel Execution and Edit Safety Protocol
- Read `design-docs/specs/design-server-cli-bots-ask.md` §8 & §9 freshly before authoring.
- Touch ONLY this plan's declared `writePaths` (`sharedPaths: []`, `artifactRoots: []`):
  - `formal/NokoSpec/Services/AskRouterPolicy.lean`
  - `impl-plans/active/wave7-lean-ask-router.md`

---

## Verification Commands and Required Evidence

```bash
cd formal \
  && lake env lean -DwarningAsError=true NokoSpec/Services/AskRouterPolicy.lean \
  && ! grep -rnE '\b(sorry|admit)\b' NokoSpec/Services/AskRouterPolicy.lean
```
Expected evidence: exit status `0`, zero warnings/errors, zero `sorry`/`admit`.

---

## Completion Criteria
- [ ] `formal/NokoSpec/Services/AskRouterPolicy.lean` authored with all 8 mandatory theorem families proved cleanly without `sorry` or `admit`.
- [ ] Standalone Lean verification command passes with exit status `0` under `-DwarningAsError=true`.
- [ ] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.
