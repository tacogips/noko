# Wave 6 Lean 4 Specification: Package Integrity and Multi-Scope Resolution (`PkgRegistryResolve.lean`)

**Plan ID**: `w6-lean-pkg-registry-resolve`
**Workflow Mode**: issue-resolution (Wave 6 Lean 4 specification execution; Phase 5 Rust plans remain gated under D17/D21)
**Status**: Ready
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
- **Higher-precedence `DigestMismatch` fail-closed**: In `resolveWorkflow` and `resolvePluginWorkflowId`, select the winning rank/scope FIRST (among matching active/enabled entries), and THEN check `digestCheck` on the winning entry/entries so a tampered higher-precedence package ALWAYS returns `.digestMismatch` instead of falling through to a lower-precedence valid shadow!
- **Cycle detection in `topoSort`**: Using Kahn's algorithm with explicit fuel `n = graph.length` (peeling nodes whose dependencies are all already emitted) makes termination structural in Lean 4.36.0 and makes BOTH dependency-before-dependent ordering AND cycle-implies-error straightforward to prove without `partial def`!
- **Concrete `#guard` sanity checks**: Include `#guard` checks for the collision fixture (`[("a", "alpha\npath:b\nbeta")]` vs `[("a", "alpha"), ("b", "beta")]`), workflow/plugin/combined shape separation, duplicate NFC rejection, higher-precedence `DigestMismatch` blocking lower-precedence shadow, `AmbiguousBinding`, `ExcludedStandaloneOnly`, scope ceiling intersection, lock replay mismatch, and cyclic vs acyclic `topoSort`.

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root:

1. `lean -DwarningAsError=true formal/NokoSpec/Runtime/PkgRegistryResolve.lean` -> exits `0` with zero warnings and zero errors.
2. `(grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Runtime/PkgRegistryResolve.lean; s=$?; test "$s" -eq 1)` -> exits `0` (zero matches).

### Completion Criteria

- [ ] `formal/NokoSpec/Runtime/PkgRegistryResolve.lean` implements framed encoding, workflow & D20 plugin resolution, lock replay, acyclic `topoSort`, all 6 theorem groups, and `#guard` checks
- [ ] Both verification commands exit `0` with zero warnings, zero `sorry`/`admit`, zero custom axioms
- [ ] Progress Log below updated by the implementing worker

---

## 5. Progress Log

### Session: 2026-11-28 (PLAN-WAVE-6 Step 4 Plan Authoring)
**Tasks Completed**: Plan authored for Wave 1 parallel fanout execution.
**Notes**: Pure Lean 4.36.0 core + `Std` (zero `formal/.lake` writes during Wave 1).

## Related Plans

- **Next**: `w6-lean-runtime-hub.md` (Wave 2)
- **Governs**: `p5-pkg-registry.md`
