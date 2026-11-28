# Wave 6 Lean 4 Specification: Package Integrity and Multi-Scope Resolution (`PkgRegistryResolve.lean`)

**Plan ID**: `w6-lean-pkg-registry-resolve`
**Workflow Mode**: issue-resolution (Wave 6 Lean 4 specification execution; Phase 5 Rust plans remain gated under D17/D21)
**Status**: Completed
**Wave**: 1 (Parallelizable; zero dependencies)
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md#52-integrity-digests-and-lockfiles-d21-w6-06`, `#64-deterministic-multi-scope-resolution-catalog-coordinator-consolidation-service-definition-routine-and-graphql-seams`, `#74-formalnokospecruntimepkgregistryresolvelean`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author the complete, warning-free, zero-`sorry`, zero-`admit` Lean 4.36.0 formal specification and machine-checked proofs for `NokoSpec.Runtime.PkgRegistryResolve`, governing `crates/core/noko-pkgmanager` and `crates/core/noko-registry::catalog` (`impl-plans/active/p5-pkg-registry.md`).

### Scope and Write Ownership

- **Depends On**: None
- **Write Paths**: `formal/NokoSpec/Runtime/PkgRegistryResolve.lean`, `impl-plans/active/w6-lean-pkg-registry-resolve.md`
- **Shared Paths**: None
- **Artifact Roots**: None (uses pure Lean 4.36.0 core + `Std` with ZERO `NokoSpec.*` imports, verified directly via read-only `lean -DwarningAsError=true` with zero writes to `formal/.lake/`).
- **Non-Goals / Forbidden Changes**:
  - Do NOT edit `formal/NokoSpec/Runtime.lean`, `formal/NokoSpec.lean`, `formal/.lake/*`, `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `design-docs/*`, `impl-plans/active/p5-*.md`, or read-only reference repos.
  - Do NOT invoke `lake build` in Wave 1; Wave 2 `w6-lean-runtime-hub` runs full `lake build`.
  - Do NOT use `sorry`, `admit` (as tactic or identifier), custom `axiom`, `@[implemented_by]`, or Mathlib imports.

### Existing Patterns to Imitate

- `formal/NokoSpec/Foundation/Fsafe.lean` and `formal/NokoSpec/Foundation/CliArgs.lean`: pure core Lean 4.36.0 inductive types, length-prefixed/list injectivity proofs, deterministic resolution/order lemmas, and `#guard` assertions under `-DwarningAsError=true`.

---

## 2. Target File, Symbols, and Proof Obligations

### Deliverable: `formal/NokoSpec/Runtime/PkgRegistryResolve.lean` (`namespace NokoSpec.Runtime.PkgRegistryResolve`)

| Category | Required Symbols / Signatures |
|---|---|
| Framed package integrity (`noko-pkg-sha256-v1`) | `inductive PackageShape \| workflow \| plugin \| combined`; `structure PkgFileEntry` (`nfcPath : List Nat`, `execBit : Bool`, `content : List Nat`); `inductive DigestError \| duplicateNormalizedPath \| missingManifestForShape`; length-prefixed framing helpers `encodeLP (bs : List Nat) : List Nat := bs.length :: bs` (with injectivity lemma `encodeLP_append_inj`) and `encodeFramedPackage : PackageShape -> Option (List Nat) -> Option (List Nat) -> List PkgFileEntry -> Except DigestError (List Nat)` (validating shape-to-manifest presence, rejecting duplicate `nfcPath`, and encoding domain tag + shape tag + length-prefixed workflow/plugin metadata + file count + length-prefixed file entries) |
| Workflow multi-scope resolution | `inductive WorkflowScope \| project \| user \| auto`; `inductive SourceRank \| projectAuthored \| userAuthored \| projectPackage \| userPackage \| userMutable \| other` (with `SourceRank.toNat : SourceRank -> Nat`, `0..5`); `inductive Activation \| active \| deactivated`; `inductive DigestCheck \| verified \| mismatch \| unverified`; `structure WorkflowCandidate` (`originId workflowName : String`, `rank : SourceRank`, `activation : Activation`, `digestCheck : DigestCheck`); `structure ResolutionQuery` (`scope : WorkflowScope`, `targetName : String`, `includeDeactivated : Bool`); `inductive ResolveOutcome \| resolved (c : WorkflowCandidate) \| notFound \| deactivated \| digestMismatch`; `resolveWorkflow : ResolutionQuery -> List WorkflowCandidate -> ResolveOutcome` |
| D20 plugin multi-scope resolution | `inductive PluginScope \| projectPlugin \| userPlugin \| embeddedOfficial` (with `toNat : 0..2`); `structure PluginActionBinding` (`pluginId actionName : String`, `workflowIds : List String`, `pinnedExecutable : String`, `hostScopes : List String`); `structure PluginEntry` (`id : String`, `scope : PluginScope`, `enabled : Bool`, `digestCheck : DigestCheck`, `actions : List PluginActionBinding`); `inductive PluginResolveOutcome \| resolved (pluginId executable : String) (grantedScopes : List String) \| notFound \| pluginDisabled \| excludedStandaloneOnly \| digestMismatch \| ambiguousBinding`; `resolvePluginWorkflowId : String -> List String -> List String -> List PluginEntry -> PluginResolveOutcome` (taking `workflowId`, `excludedAppleIds`, `policyCeiling`, `entries`) |
| Lockfile replay & DAG topological sort | `structure LockEntry` (`name expectedDigest : String`); `inductive LockError \| missingPackage \| digestMismatch`; `verifyLockReplay : List LockEntry -> List (String × String) -> Except LockError Unit`; `inductive CycleError \| cycleDetected`; `topoSort : List (String × List String) -> Except CycleError (List String)` |
| Required proved theorems (all 6 groups) | 1. **`framed_encoding_injective` & `duplicate_nfc_rejected`**: If `encodeFramedPackage s1 w1 p1 fs1 = .ok out` and `encodeFramedPackage s2 w2 p2 fs2 = .ok out`, then `s1 = s2`, `w1 = w2`, `p1 = p2`, and `fs1 = fs2` (for canonically ordered file lists; ruling out `{"a": "alpha\npath:b\nbeta"}` vs `{"a": "alpha", "b": "beta"}` collisions and shape/workflow/plugin metadata tampering); whenever `fs` contains duplicate `nfcPath`, `encodeFramedPackage` returns `.error .duplicateNormalizedPath`. 2. **`resolveWorkflow_deterministic` & `resolveWorkflow_precedence_optimal`**: Permutation-equivalent unique-origin candidate lists yield the same `resolveWorkflow` outcome; whenever `resolveWorkflow q cs = .resolved w`, `w` has `rank.toNat ≤ c.rank.toNat` for every eligible active candidate `c ∈ cs`, and `q.scope = .project` never returns a user or mutable candidate. 3. **`resolveWorkflow_requires_verified_digest` & `resolvePlugin_requires_verified_digest`**: No candidate with `digestCheck ≠ .verified` is ever returned as `.resolved`, and a highest-precedence candidate with `.mismatch` causes `.digestMismatch` rather than falling through to a lower-precedence shadow. 4. **`resolvePlugin_unique_or_ambiguous`, `resolvePlugin_excluded_apple`, `resolvePlugin_executable_pinned`, & `resolvePlugin_scopes_bounded`**: Two enabled matching plugins in the winning scope yield `.ambiguousBinding`; any ID in `excludedAppleIds` yields `.excludedStandaloneOnly`; resolved `executable` equals the winning `PluginActionBinding.pinnedExecutable`; every granted scope lies in BOTH `action.hostScopes` and `policyCeiling`. 5. **`verifyLockReplay_accepts_iff_all_match`**: `verifyLockReplay locked actual = .ok ()` iff every `e ∈ locked` has a matching `(e.name, e.expectedDigest)` in `actual`. 6. **`topoSort_acyclic_order`**: Every successful `topoSort graph = .ok order` places every dependency strictly before its dependent in `order`; any graph with a directed cycle returns `.error .cycleDetected`. |

---

## 3. Key Pitfalls and Edge Cases

- **Clean framing injectivity**: Representing length-prefixed framing with `bs.length :: bs` over `List Nat` gives a crisp 5-line proof of `encodeLP_append_inj` (`a.length :: a ++ r1 = b.length :: b ++ r2 -> a = b ∧ r1 = r2`) that scales cleanly to `PackageShape`, optional workflow/plugin metadata, and arbitrary file lists without heavy bit-vector arithmetic!
- **Deterministic tie-breaking (`resolveWorkflow_deterministic`)**: Tie-break same-rank unique-origin candidates by the strict total order `(rank.toNat, originId)` per `design-docs/specs/design-work-pkg-registry.md` §6.4 so permutation invariance over unique-origin lists proves cleanly.
- **Higher-precedence `DigestMismatch` and disabled-shadow fail-closed ordering**:
  - In `resolveWorkflow`: skip deactivated entries unless `includeDeactivated = true` (returning `.deactivated` if matching entries exist only as deactivated), select the winning rank among matching eligible entries (tie-broken by `(rank.toNat, originId)`), and THEN check `digestCheck` on the winning entry so a higher-precedence `.mismatch`/`.unverified` package returns `.digestMismatch` instead of falling through to a lower-precedence shadow.
  - In `resolvePluginWorkflowId` (matching `design-docs/specs/design-work-pkg-registry.md` §6.4 line 491): (1) if `workflowId ∈ excludedAppleIds`, return `.excludedStandaloneOnly`; (2) collect ALL plugin entries matching `workflowId` (BOTH `enabled = true` AND `enabled = false` — do NOT filter out disabled plugins before selecting the winning scope); if empty, return `.notFound`; (3) select the highest-precedence (minimum `scope.toNat`) winning scope across all matching entries; (4) within that winning scope, partition into `enabledWinning` and `disabledWinning`: if `enabledWinning` is empty (every matching entry in the winning scope is disabled), return `.pluginDisabled` (blocking fallback to any enabled lower-scope plugin); if `enabledWinning` has `>= 2` matching entries/actions, return `.ambiguousBinding`; otherwise check `digestCheck` on the unique enabled winning entry (`.verified` -> `.resolved`, else `.digestMismatch` with zero fallthrough).
- **Cycle detection in `topoSort`**: Using Kahn's algorithm with explicit fuel `n = graph.length` (peeling nodes whose dependencies are all already emitted) makes termination structural in Lean 4.36.0 and makes BOTH dependency-before-dependent ordering AND cycle-implies-error straightforward to prove without `partial def`!
- **Concrete `#guard` sanity checks**: Include `#guard` checks for the collision fixture (`[("a", "alpha\npath:b\nbeta")]` vs `[("a", "alpha"), ("b", "beta")]`), workflow/plugin/combined shape separation, duplicate NFC rejection, higher-precedence `DigestMismatch` blocking lower-precedence shadow, disabled higher-scope plugin shadowing an enabled lower-scope plugin returning `.pluginDisabled`, `AmbiguousBinding`, `ExcludedStandaloneOnly`, scope ceiling intersection, lock replay mismatch, and cyclic vs acyclic `topoSort`.

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root:

1. `lean -DwarningAsError=true formal/NokoSpec/Runtime/PkgRegistryResolve.lean` -> exits `0` with zero warnings and zero errors.
2. `(grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Runtime/PkgRegistryResolve.lean; s=$?; test "$s" -eq 1)` -> exits `0` (zero matches).

### Completion Criteria

- [x] `formal/NokoSpec/Runtime/PkgRegistryResolve.lean` implements framed encoding, workflow & D20 plugin resolution, lock replay, acyclic `topoSort`, all 6 theorem groups, and `#guard` checks
- [x] Both verification commands exit `0` with zero warnings, zero `sorry`/`admit`, zero custom axioms
- [x] Progress Log below updated by the implementing worker

---

## 5. Progress Log

### Session: 2026-11-28 (PLAN-WAVE-6 Step 4 Plan Authoring)
**Tasks Completed**: Plan authored for Wave 1 parallel fanout execution.
**Notes**: Pure Lean 4.36.0 core + `Std` (zero `formal/.lake` writes during Wave 1).

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)

- **Blocker Resolved**: Reconciled the wording conflict between Section 3 of this plan (which previously grouped `resolveWorkflow` and `resolvePluginWorkflowId` under a single pre-filter clause) and `design-docs/specs/design-work-pkg-registry.md` §6.4 line 491 ("Disabled plugin -> `PluginDisabled` (fail closed; never falls through to a lower scope if explicitly disabled in higher scope unless uninstalled/unlinked)").
- **Authoritative Resolution Contract for `resolvePluginWorkflowId`**:
  1. Check `workflowId ∈ excludedAppleIds` first -> `.excludedStandaloneOnly`.
  2. Gather ALL plugin entries binding `workflowId` across ALL scopes regardless of `enabled` (`true` and `false` both included); if none exist -> `.notFound`.
  3. Pick the highest-precedence winning scope (minimum `PluginScope.toNat`) among all matching entries.
  4. Within that winning scope: if no matching entry is enabled (`enabledWinning = []`), return `.pluginDisabled` (blocking fallback to any enabled lower-scope plugin); if `>= 2` enabled matching entries/actions exist, return `.ambiguousBinding`; otherwise inspect the unique enabled winning entry's `digestCheck` (`.verified` -> `.resolved` with `action.hostScopes.filter (· ∈ policyCeiling)`, else `.digestMismatch` with zero lower-scope fallthrough).
  5. Add theorem `resolvePlugin_disabled_blocks_fallback` (alongside the 6 required theorem groups) and a `#guard` check confirming a disabled higher-scope plugin shadows an enabled lower-scope plugin and returns `.pluginDisabled`.
- **Unchanged Scope & Guardrails**: No design change is required (matches accepted `design-docs/specs/design-work-pkg-registry.md` §6.4 verbatim). `writePaths`, `sharedPaths`, `artifactRoots`, `dependsOn`, and verification commands remain unchanged. Previously accepted Wave 1 plans (`w6-lean-work-runtime`, `w6-lean-dirtxn-atomicity`, `w6-lean-retention-policy`) are recorded in `acceptedDependencies` and are not re-dispatched.

### Session: 2026-11-28 (PLAN-WAVE-6 Step 6 partial implementation)
**Tasks Completed**: Added D20 plugin scope selection and executable guards for disabled shadowing, exclusion, ambiguity, pinned executable and policy ceiling. Added exact-pair lock replay, its iff proof, and mismatch checks.
**Remaining**: Implement framed package encoding and proofs, workflow resolution and proofs, topological sort and proofs, and the required general plugin theorems and remaining guards. Complete final verification before review.

### Session: 2026-11-28 (PLAN-WAVE-6 Step 6 continuation 1)
**Tasks Completed**: Added framed package encoding with duplicate-path rejection and injectivity proofs; workflow scope, rank and digest resolution with membership, project confinement and rank-optimality proofs; and fuel-bounded graph sorting with dependency-order and cycle-rejection proofs. Added plugin exclusion, disabled-winning-scope, ambiguity and policy-ceiling theorems and executable regression guards.
**Additional proof**: Every resolved plugin has a matching enabled entry with verified digest, the pinned executable, and exactly the manifest scopes intersected with the policy ceiling.
**Completed**: Proved unique-origin permutation determinism and fail-closed winner digest handling. The standalone Lean compilation and prohibited-token scan both exited 0; logs are in `tmp/noko-plan-wave-6/w6-lean-pkg-registry-resolve/continuation1-final-lean.log` and `continuation1-final-prohibited.log`. Formal review and Wave 2 hub integration remain downstream.

## Related Plans

- **Next**: `w6-lean-runtime-hub.md` (Wave 2)
- **Governs**: `p5-pkg-registry.md`
