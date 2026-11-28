# Wave 1 Lean 4 Specification: Foundation Fsafe and Flock

**Plan ID**: `w1-lean-fsafe-flock`
**Status**: In Progress
**Wave**: 1 (Parallelizable; zero dependencies)
**Design Reference**: `design-docs/specs/design-lean-verification.md#41-foundationfsafelean`, `#44-foundationflocklean`; `design-docs/specs/architecture.md#31-layer-0-foundation-crates`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author complete, warning-free, zero-`sorry` Lean 4.36.0 formal specifications and machine-checked proofs for `NokoSpec.Foundation.Fsafe` and `NokoSpec.Foundation.Flock`, governing the Phase 0 crates `noko-fsafe` and `noko-flock`.

### Scope and Write Ownership

- **Write Paths**: `formal/NokoSpec/Foundation/Fsafe.lean`, `formal/NokoSpec/Foundation/Flock.lean`, `impl-plans/active/w1-lean-fsafe-flock.md`
- **Shared Paths**: None (do NOT edit `formal/NokoSpec/Foundation.lean` or `formal/NokoSpec.lean`; Wave 2 `w1-lean-foundation-hub` wires those imports).
- **Non-Goals / Forbidden Changes**:
  - Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `formal/NokoSpec/Common/*`, or read-only reference repos.
  - Do NOT run `lake build` concurrently from Wave 1 (use read-only `lake env lean -DwarningAsError=true` to avoid racing on `formal/.lake/`).
  - Do NOT use `sorry`, `admit`, custom `axiom`, `@[implemented_by]`, or external Mathlib imports (Lean 4.36.0 core + `Std` + `NokoSpec.Common.*` only).

### Existing Patterns to Imitate

- `formal/NokoSpec/Common/AssocMap.lean:lookup_insert_other`, `erase_unique`, `insert_unique` — idiomatic finite-map operations and frame lemmas under Lean 4.36.0 `-DwarningAsError=true`.
- `formal/NokoSpec/Common/ListLemmas.lean:fold_invariant`, `Prefix` — fold invariant style.
- Read-only reference for byte-path lemma structure: `/Users/taco/gits/tacogips/vemna/formal/VemnaSpec/Fsafe/{Model,Proofs}.lean` (cleanly adapted for Rust `noko` plus `OwnerCheck` policy).

---

## 2. Target Files, Symbols, and Proof Obligations

### Deliverable 1: `formal/NokoSpec/Foundation/Fsafe.lean` (`namespace NokoSpec.Foundation.Fsafe`)

| Category | Required Symbols / Signatures |
|----------|-------------------------------|
| Byte-path model | `abbrev Comp := List UInt8`; `abbrev Path := List UInt8`; constants `slash : UInt8 := 47`, `dot : UInt8 := 46`, `nul : UInt8 := 0`, `dotC`, `dotdot`; `split : Path -> List Comp`; `join : List Comp -> Path`; `validComponent : Comp -> Bool`; `rooted : Path -> Bool`; `validRel : Path -> Bool`; `splitRel : Path -> Option (List Comp)`; `splitLeaf : Path -> Option (Path × Comp)`; `hasParentComponent : Path -> Bool`; `trimRoot : Path -> Path -> Option Path`; `clean : Path -> Path`; `resolve : List Comp -> List Comp -> List Comp` |
| Ownership/mode policy | `inductive FileKind \| regular \| directory \| symlink \| special`; `structure FileMeta` (`kind : FileKind`, `uid : Nat`, `mode : Nat`, `nlink : Nat`); `structure OwnerCheck` (`wantDir : Bool`, `requireSingleLink : Bool`, `allowedPerm : Option Nat`); `inductive OwnerError \| symlink \| wrongKind \| notOwner \| permissiveMode \| hardLinked`; `checkOwnerPolicy (meta : FileMeta) (check : OwnerCheck) (euid : Nat) : Except OwnerError Unit` |
| Proved theorems | 1. **Root containment**: `validRel_resolve_prefix` — `validRel p = true -> root <+: resolve root (split p)` (and `resolve root (split p) = root ++ split p`). 2. **Component hygiene**: `validRel_hygiene` — `validRel p = true` implies `p ≠ []`, `rooted p = false`, `nul ∉ p`, and for every `c ∈ split p`: `c ≠ []`, `c ≠ dotC`, `c ≠ dotdot`, `slash ∉ c`, `nul ∉ c`. 3. **Cleaning idempotence**: `clean_idempotent` — `clean (clean p) = clean p` for all `p : Path`. 4. **`trimRoot` prefix soundness**: `trimRoot_sound` — `trimRoot p root = some rel` implies `p = root` (with `rel = []`) or `(rootWithSlash root) <+: p` and `p = rootWithSlash root ++ rel`. 5. **Fail-closed owner/mode/hardlink checks**: `checkOwnerPolicy_rejects_symlink`, `checkOwnerPolicy_rejects_special`, `checkOwnerPolicy_rejects_foreign_uid`, `checkOwnerPolicy_rejects_group_other_bits` (`mode % 64 ≠ 0` when `allowedPerm = none`, i.e., `mode &&& 0o077 ≠ 0`), and `checkOwnerPolicy_rejects_hardlink` (`check.wantDir = false`, `check.requireSingleLink = true`, `meta.nlink > 1`). |

### Deliverable 2: `formal/NokoSpec/Foundation/Flock.lean` (`namespace NokoSpec.Foundation.Flock`, imports `NokoSpec.Common.AssocMap`)

| Category | Required Symbols / Signatures |
|----------|-------------------------------|
| Lock registry model | `abbrev LockKey := String`; `abbrev HolderId := Nat`; `inductive LockMode \| exclusive \| shared`; `structure HolderEntry` (`holder : HolderId`, `depth : Nat`); `structure LockEntry` (`mode : LockMode`, `osLocked : Bool`, `holders : List HolderEntry`); `abbrev Registry := AssocMap.Map LockKey LockEntry`; `totalDepth : LockEntry -> Nat`; `ValidEntry : LockEntry -> Prop`; `ValidRegistry : Registry -> Prop`; `inductive AcquireAction \| acquiredOs \| reentered \| contended`; `acquire (reg : Registry) (key : LockKey) (holder : HolderId) (mode : LockMode) : Registry × AcquireAction`; `inductive ReleaseAction \| releasedOs \| decremented \| notHeld`; `release (reg : Registry) (key : LockKey) (holder : HolderId) : Registry × ReleaseAction` |
| Proved theorems | 1. **Depth non-negativity & OS lock exactness**: `validEntry_osLocked_iff_pos` (`e.osLocked = true <-> totalDepth e > 0`) and `acquire_preserves_valid` / `release_preserves_valid`. 2. **Exact last-holder release (order-independent)**: `release_os_iff_last` — `release reg key holder` produces `.releasedOs` (and clears the OS lock) if and only if `holder` was the sole remaining holder with `depth = 1`; releasing a list of held tokens in any permutation releases the OS lock exclusively on the final release. 3. **Re-entrant stability**: `acquire_reentrant_no_os_call` — when `holder` already holds `key` in a valid registry (with compatible mode), `acquire` returns `.reentered`, increments `holder`'s depth by `1`, and leaves `osLocked = true` without issuing `.acquiredOs`. 4. **Exclusive mutual exclusion**: `validEntry_exclusive_unique_holder` — if `e.mode = .exclusive` and `ValidEntry e`, then `e.holders` has at most one distinct `HolderId` (no second holder can be admitted while exclusive is held: `acquire_exclusive_contended`). 5. **Frame preservation**: `acquire_frame` and `release_frame` — for `other ≠ key`, `AssocMap.lookup other reg' = AssocMap.lookup other reg`. |

---

## 3. Key Pitfalls and Edge Cases

- **Lean 4.36.0 warnings**: `-DwarningAsError=true` treats unused variables, unused imports (`import Lean` if unused), and unused `simp` hypotheses as hard errors. Check every lemma cleanly.
- **Fsafe `clean` edge cases**: Empty path `[]` cleans to `[dot]` (`"."`), rooted `"/.."` cleans to `"/"`, relative `"a/../.."` cleans to `".."`. Ensure `clean_idempotent` holds universally for ALL `p : Path`, including rooted, empty, repeated slashes, and leading `..` segments.
- **Flock `HolderEntry` invariants**: Enforce `depth > 0` for every entry in `e.holders` and nodup `HolderId` inside `ValidEntry`; removing a holder when `depth` drops from `1` to `0` keeps `totalDepth` exact and prevents zero-depth ghost holders.
- **Concrete `#guard` sanity checks**: Include executable `#guard` assertions for `validRel` (empty, rooted, `..`, NUL, valid nested), `clean` (`"/a/../b"`, `"a/./b"`, `""`), `checkOwnerPolicy` (symlink, `0o644`, `nlink = 2`), and `Flock` (re-enter + release twice, contended exclusive, two shared holders released in reverse order).

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root (read-only against `formal/.lake` to avoid parallel Lake contention):

1. `cd formal && lake env lean -DwarningAsError=true NokoSpec/Foundation/Fsafe.lean && lake env lean -DwarningAsError=true NokoSpec/Foundation/Flock.lean` -> exits `0` with zero warnings and zero errors.
2. `! grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Foundation/Fsafe.lean formal/NokoSpec/Foundation/Flock.lean` -> exits `0` (zero matches).

### Completion Criteria

- [x] `formal/NokoSpec/Foundation/Fsafe.lean` implements all model functions, `checkOwnerPolicy`, and all 5 required proved theorems + `#guard` checks
- [x] `formal/NokoSpec/Foundation/Flock.lean` implements the re-entrant lock registry model and all 5 required proved theorems + `#guard` checks
- [x] Both files pass `lake env lean -DwarningAsError=true` with zero warnings, zero `sorry`/`admit`, zero custom axioms
- [x] Progress Log below updated by the implementing worker (no edits to `src/`, `Cargo.toml`, `Foundation.lean`, or `NokoSpec.lean`)

---

## 5. Progress Log

### Session: 2026-11-28 (Wave 1 Plan Creation)
**Tasks Completed**: Plan authored for Wave 1 fanout execution.
**Notes**: Verified read-only `lake env lean -DwarningAsError=true` succeeds against pre-built `NokoSpec.Common.*`.

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)

- **Blocker Resolved**: Wave 1 Step 6 worker blocked because `impl-plans/active/noko-plan-wave-1-dispatch.json` declared `workflowMode: "design-and-implement"` while Step 6's admission gate requires `workflowMode: "issue-resolution"`.
- **Authority & Workflow-Mode Decision**: Authoritative workflow mode is amended to `issue-resolution` for Step 6 execution of `w1-lean-fsafe-flock` to resolve `noko-plan-wave-1`'s Lean 4 Foundation specification deliverable. The implementing worker is authorized to create `formal/NokoSpec/Foundation/Fsafe.lean`, create `formal/NokoSpec/Foundation/Flock.lean`, run the plan's read-only Lean verification commands, and update this file's Progress Log.
- **Unchanged Scope & Guardrails**: No extra `writePaths` are required (`sharedPaths` remains empty). The D17/D21 constraint forbidding edits to `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `formal/NokoSpec/Common/*`, `formal/NokoSpec/Foundation.lean`, `formal/NokoSpec.lean`, and gated `p0-*.md` Rust plans remains strictly in force.

## Related Plans

- **Next**: `w1-lean-foundation-hub.md` (Wave 2)
- **Governs**: `p0-foundation-fs-flock.md`


### Session: 2026-11-28 (Wave 1 implementation)
**Tasks Completed**: Adapted the byte-path model and proofs; added ownership policy, rejection proofs, trim-root soundness, and executable checks. Created the lock registry model, action-level re-entry and contention proofs, frame proofs, and executable examples.
**Tasks In Progress**: Prove registry validity preservation, exact re-entrant depth change, last-holder release equivalence and arbitrary release-order property; strengthen lock examples to check intermediate actions. Review the full assigned acceptance criteria before completion.
**Notes**: A distinct `joinedShared` action represents joining an existing shared OS lock without claiming another OS acquisition. Full formal review and hub integration remain downstream.


### Session: 2026-11-28 (Wave 1 continuation)
**Tasks Completed**: Strengthened registered-entry validity to exclude empty ghost entries; proved acquisition and release preserve validity, re-entry increments holder depth while retaining the OS lock, exact last-holder release clears the entry, and every permutation of held tokens releases the OS lock only at the final step. Added intermediate lock-action and path-cleaning edge checks.
**Notes**: Read-only Lean compilation and prohibited-construct checks are recorded in plan-local evidence. Formal review and Wave 2 hub integration remain downstream.
