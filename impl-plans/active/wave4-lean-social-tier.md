# Wave 4 Child Plan: Lean 4 Social & Messaging Tier, Spend, Journal, and Retry Policy

**Plan ID**: `wave4-lean-social-tier`
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2, §2.1-§2.4, §3.1-§3.2, §7.1, §7.2 item 1, §8 `W4-D21-01`..`W4-D21-07`), `design-docs/specs/decisions.md` (D17, D20, D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`
- `impl-plans/active/wave4-lean-social-tier.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Implement and prove `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean` (`namespace NokoSpec.Plugins.SocialWebApple.SocialTierPolicy`) under Lean 4.36.0 (`-DwarningAsError=true`, zero `sorry`, zero `admit`, zero custom axioms). This module formally verifies the D20 crate dependency and compile-time tier isolation rules across all 6 tiered official plugins (X, Instagram, Meta Marketing 4-tier split, TikTok Business, Resend, Thread), Meta Marketing's `SpendSafety` / `DurableMutationJournal` / `F2` direct-apply fail-closed policy, Resend's write-retry and redirect rules, TikTok's timeout precedence, and fail-closed mutation confirmation gates.

## Explicit Non-Goals & Forbidden Paths

- Do NOT edit `formal/NokoSpec/Plugins/SocialWebApple.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, or any pre-existing `formal/NokoSpec/{Common,Foundation,Protocol,Agents}*` file (Wave 2 `wave4-lean-wiring` owns umbrella/root wiring).
- Do NOT create `formal/NokoSpec/Plugins.lean` (owned by Wave 3).
- Do NOT run `lake build` in this Wave 1 parallel plan (avoid mutating `formal/.lake/` concurrently); verify read-only into the repository using a `mktemp -d` `LEAN_PATH` build of the 3 imported baseline files (`ListLemmas`, `WriteRetry`, `GatewayKitTier`).
- Do NOT use `sorry`, `admit` (as tactic OR identifier name — use `allow`/`accept`/`permit`), custom `axiom`, or `@[implemented_by]`.
- Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `design-docs/specs/*`, or `p3-*.md` plans.

## Reference Patterns to Imitate

- `formal/NokoSpec/Common/WriteRetry.lean:Stage`, `Decision`, `decide`, `written_never_retries`, `unsafe_never_retries`, `unknown_never_retries`.
- `formal/NokoSpec/Protocol/GatewayKitTier.lean:CrateSpec`, `isIsolated`, `compile_time_isolation`, `linear_tier_isolation`, `writer_tier_isolation`.
- `formal/NokoSpec/Common/ListLemmas.lean:fold_invariant`.
- Authoritative specification: `design-docs/specs/design-plugins-social-web-apple.md` §1.2, §2.1-§2.4, §3.1-§3.2, §7.2(1).

## Exact File-Level Deliverables & Theorem Inventory

### `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`
- **Namespace**: `NokoSpec.Plugins.SocialWebApple.SocialTierPolicy`
- **Imports**: `NokoSpec.Common.WriteRetry`, `NokoSpec.Protocol.GatewayKitTier`
- **Core Computable Model**:
  1. **D20 Crate Graph & Transitive Tier Isolation (`SocialCrateGraph`)**:
     - `WorkspaceLayer` (`foundation | sdk | aiAgents | plugin | core | services | app | desktop | bin`), `CrateNode { id : String, layer : WorkspaceLayer, pluginId : Option String, directDeps : List String }`, `SocialCrateGraph := List CrateNode`.
     - Bounded fuel/graph transitive reachability `reachableDeps (g : SocialCrateGraph) (start : String) : List String` (or `reachableInFuel`).
     - D20 edge policy `edgeAllowed (src dst : CrateNode) : Bool` and `validPluginGraph (g : SocialCrateGraph) : Bool`: for plugin/bin crates with `pluginId = some p`, external edges are allowed ONLY to `foundation` or `sdk` (`dst.layer ∈ {.foundation, .sdk}`), approved intra-plugin edges require `dst.pluginId = some p` and `dst.layer = .plugin`, while cross-plugin edges (`dst.pluginId = some q` with `q ≠ p`) and Layer 2/4/5/6 edges (`aiAgents | core | services | app | desktop`) are rejected.
     - Per-binary forbidden transitive tier crate lists for X (`noko-x-reader` vs `noko-x-writer`), Instagram (`reader` vs `writer`), Meta Marketing (`reader`, `writer`, `deleter`, `trusted-head-broker` 4-way matrix), TikTok Business (`reader` vs `writer`), Resend (`reader` vs `writer`), and Thread (`reader` vs `writer`), integrated with `GatewayKitTier.CrateSpec` / `isIsolated`.
  2. **Meta Marketing Spend Safety, Journal State Machine, and `F2` Gate (`MetaSpendPolicy`)**:
     - `AccountMode` (`verifiedNonBillableTest | billable | unverified`), `RiskLevel` (`low | highImpact | spend | denied`), `TermKind` (`benign | highImpactTerm | spendTerm | deniedTerm`), `classifyRisk : List TermKind → RiskLevel`, `SpendDecision` (`authorized | denied`), `authorizeSpend (mode : AccountMode) (liabilityCents : Nat) : SpendDecision`.
     - `MetaJournalState` (`prepared | inFlight | succeeded | outcomeUnknown | failedSafeToRetry`), `JournalEvent` (`beginSend | http2xx | http4xxSafe | ambiguousOr3xx | reconcile (v : ReconcileVerdict)`), `ReconcileVerdict` (`verifiedEffect | verifiedNoEffect | pending | unavailable`), `applyTransition : MetaJournalState → JournalEvent → MetaJournalState`, `reconcile : MetaJournalState → ReconcileVerdict → MetaJournalState`.
     - `DirectApplyOutcome` (`policyDenied`), `applyDirectF2 : Bool → DirectApplyOutcome` (or over request/apply input returning `.policyDenied` unconditionally without reading credentials or transport).
  3. **Resend, TikTok, and Confirm Gates (`SocialWriteRetry`)**:
     - `ResendMethod` (`get | post | patch | put | delete`), `resendAllowsRetry (m : ResendMethod) (hasIdempotencyKey : Bool) : Bool`, `resendFollowsRedirect (m : ResendMethod) : Bool`.
     - `TikTokStage` (`noneStage | dns | connect | tls | requestWriting | responseReading`), `TikTokCause` (`timeout | offline | connectionRefused | reset | badUrl | other`), `TikTokMode` (`safeRead | write`), `TikTokClass` (`preDispatchPermanent | preDispatchTransient | unknownTransient | unknownPermanent`), `classifyTikTok (stage : TikTokStage) (cause : TikTokCause) : TikTokClass`, `tiktokAllowsRetry (mode : TikTokMode) (stage : TikTokStage) (cause : TikTokCause) : Bool` (using `WriteRetry.decide` or equivalent strict `unknown`/`write` gate).
     - `ConfirmGate`: `ConfirmCheck` (`instagram (yesFlag : Bool) | tiktok (status confirmStatus : String) | meta (adAccount confirmAccount : String)`), `checkConfirmGate : ConfirmCheck → Bool`.
- **Required Substantive Theorems (exact names)**:
  1. `social_plugin_d20_loose_coupling_with_intraplugin`: Legal intra-plugin edges (e.g., `x-read -> x-core`, `noko-x-reader -> {x-core, x-read, x-cli}`) satisfy `edgeAllowed` / `validPluginGraph`, while EVERY cross-plugin edge (`p ≠ q`), Layer 2/4/5/6 edge (`aiAgents`, `core`, `services`, `app`, `desktop`), and forbidden transitive tier edge (`noko-x-reader ->* x-write`, `noko-instagram-reader ->* instagram-write`, etc.) is rejected.
  2. `meta_four_tier_isolation`: Meta reader, deleter, writer, and trusted-head-broker satisfy exact pairwise transitive forbidden crate separation (`reader` forbids `write`/`deleter`/`journal`/`trustedhead`; `deleter` forbids `read`/`write`/`journal`/`trustedhead`; `broker` forbids `core`/`read`/`write`/`deleter`/`journal`; `writer` forbids `read`/`deleter`).
  3. `meta_denied_term_never_below_denied`: For any `terms : List TermKind`, if `.deniedTerm ∈ terms`, then `classifyRisk terms = .denied`.
  4. `meta_spend_only_verified_zero_liability`: `authorizeSpend mode liability = .authorized ↔ mode = .verifiedNonBillableTest ∧ liability = 0`.
  5. `meta_succeeded_is_terminal` and `meta_unknown_only_exits_via_verified_reconcile`: For every event `ev`, `applyTransition .succeeded ev = .succeeded`; `reconcile .outcomeUnknown .pending = .outcomeUnknown`, `reconcile .outcomeUnknown .unavailable = .outcomeUnknown`, and `reconcile .outcomeUnknown v ≠ .outcomeUnknown → v = .verifiedEffect ∨ v = .verifiedNoEffect`.
  6. `meta_f2_direct_apply_always_denied`: `applyDirectF2` unconditionally returns `.policyDenied`.
  7. `resend_delete_and_keyless_never_retry`: `∀ k, resendAllowsRetry .delete k = false` and `∀ m ∈ [.post, .patch, .put], resendAllowsRetry m false = false`.
  8. `resend_mutations_never_redirect`: `∀ m, m ≠ .get → resendFollowsRedirect m = false`.
  9. `tiktok_timeout_never_retries_write`: For EVERY `stage : TikTokStage` (explicitly including `.dns` and `.connect`), `classifyTikTok stage .timeout = .unknownTransient` and `tiktokAllowsRetry .write stage .timeout = false`.
  10. `confirm_gates_fail_closed`: `checkConfirmGate (.instagram false) = false`; `s ≠ c → checkConfirmGate (.tiktok s c) = false`; `a ≠ c → checkConfirmGate (.meta a c) = false`.
- **Executable Sanity Checks (`#guard`)**: Include `#guard` assertions covering concrete legal/forbidden D20 graph edges, Meta 4-tier specs, `authorizeSpend`, `resendAllowsRetry`, `classifyTikTok .dns .timeout`, and confirm gates.

## Key Pitfalls & Edge Cases

- Do NOT allow `StageDNS` or `StageConnect` to match before `CauseTimeout` in `classifyTikTok` (that was the exact upstream `W4-D21-05` bug!). Evaluate `badUrl` (`noneStage`) first, then `CauseTimeout` at ANY stage, then `offline`, then `dns`, then `connect + connectionRefused`, then `requestWriting+` `reset`, then other.
- Do NOT write vacuous graph theorems: `social_plugin_d20_loose_coupling_with_intraplugin` must prove BOTH universal edge-rule rejection for arbitrary cross-plugin / Layer 2/4/5/6 nodes AND concrete legal-topology acceptance + forbidden-tier rejection.
- Lean 4.36.0 `-DwarningAsError=true` treats unused variables, unused imports, and redundant `simp` lemmas as hard errors. Never name any symbol `admit`.

## Edit Safety & Drift Protocol

- Read `formal/NokoSpec/Common/WriteRetry.lean` and `formal/NokoSpec/Protocol/GatewayKitTier.lean` fresh before writing.
- Modify ONLY the two declared `writePaths`; update only this plan's Progress Log after verification passes.

## Tasks

### TASK-001: Implement and Prove `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`

## Completion Criteria

- [x] `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean` implements all models and proves all 11 named theorems (items 1-10, including both theorems in item 5) plus `#guard` checks.
- [x] Read-only standalone Lean check under `-DwarningAsError=true` exits 0 with zero warnings.
- [x] Zero `sorry`, zero `admit` (tactic or identifier), zero custom `axiom`, zero `implemented_by`.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave4` (writes zero files inside the repo):
```bash
tmp=$(mktemp -d) && trap 'rm -rf "$tmp"' EXIT && mkdir -p "$tmp/NokoSpec/Common" "$tmp/NokoSpec/Protocol" && \
  lean -o "$tmp/NokoSpec/Common/ListLemmas.olean" formal/NokoSpec/Common/ListLemmas.lean && \
  lean -o "$tmp/NokoSpec/Common/WriteRetry.olean" formal/NokoSpec/Common/WriteRetry.lean && \
  LEAN_PATH="$tmp" lean -o "$tmp/NokoSpec/Protocol/GatewayKitTier.olean" formal/NokoSpec/Protocol/GatewayKitTier.lean && \
  LEAN_PATH="$tmp" lean -DwarningAsError=true formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean
! grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean
```
Expected evidence: both commands exit 0 with zero warnings and zero prohibited-construct matches.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Child plan specification authored.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 implemented the social tier graph, Meta policy and journal, retry and confirmation models, proofs and executable guards.
**Verification**: Isolated temporary LEAN_PATH compilation with `-DwarningAsError=true` and prohibited-construct scan both exited 0. The shell rejected the specified cleanup trap; the equivalent check used a temporary directory outside the repository without the trap. Logs are under `tmp/plan-wave-4-plugins-social-web-apple/wave4-lean-social-tier/`.
**Notes**: Formal review and Wave 2 wiring remain downstream.
