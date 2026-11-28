# Wave 6 Lean 4 Specification: Runtime Hub and Full Lake Build Verification

**Plan ID**: `w6-lean-runtime-hub`
**Workflow Mode**: issue-resolution (Wave 6 Lean 4 specification execution; Phase 5 Rust plans remain gated under D17/D21)
**Status**: Completed
**Wave**: 2 (Serial integration after all 4 Wave 1 Lean plans complete)
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md#7-lean-4-formal-specifications-formalnokospecruntime`, `#75-mandatory-formal-verification-command`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Wire all four completed Wave 6 `NokoSpec.Runtime.*` Lean 4.36.0 specification modules into `formal/NokoSpec/Runtime.lean` and `formal/NokoSpec.lean`, then execute the full authoritative `cd formal && lake build` (`-DwarningAsError=true`) and fail-closed dual-grep verification gate across the entire `NokoSpec` library.

### Scope and Write Ownership

- **Depends On**: `w6-lean-work-runtime`, `w6-lean-dirtxn-atomicity`, `w6-lean-retention-policy`, `w6-lean-pkg-registry-resolve`
- **Write Paths**: `formal/NokoSpec/Runtime.lean`, `formal/NokoSpec.lean`, `impl-plans/active/w6-lean-runtime-hub.md`, `formal/.lake/build`
- **Shared Paths**: None
- **Artifact Roots**: `formal/.lake/build` (generated Lake build outputs written by `cd formal && lake build`).
- **Non-Goals / Forbidden Changes**:
  - Do NOT modify `formal/NokoSpec/Common/*`, `formal/NokoSpec/Foundation/*`, `formal/NokoSpec/Protocol/*`, `formal/NokoSpec/Agents/*`, `formal/NokoSpec/Plugins/*`, or rewrite Wave 1 `Runtime/*.lean` modules (if any Wave 1 module fails `lake build`, report the exact compiler error as a blocker rather than weakening proofs).
  - Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `design-docs/*`, `impl-plans/active/p5-*.md`, or read-only reference repos.

### Existing Patterns to Imitate

- `formal/NokoSpec/Plugins.lean` and `formal/NokoSpec/Foundation.lean`: flat module import hub with zero trailing comments or unused imports.
- `formal/NokoSpec.lean` lines 1-10: flat top-level import list preserving all existing Common, Foundation, Protocol, Agents, and Plugins imports.

---

## 2. Target Files and Exact Imports

### Deliverable 1: `formal/NokoSpec/Runtime.lean`

Must import all four Wave 6 Runtime modules in deterministic order:
- `import NokoSpec.Runtime.WorkRuntime`
- `import NokoSpec.Runtime.DirTxnAtomicity`
- `import NokoSpec.Runtime.RetentionPolicy`
- `import NokoSpec.Runtime.PkgRegistryResolve`

### Deliverable 2: `formal/NokoSpec.lean`

Must preserve all ten existing imports (`NokoSpec.Common.{AssocMap,ListLemmas,Rel,WriteRetry,GoogleTokenSource,TomlSubset}`, `NokoSpec.Foundation`, `NokoSpec.Protocol`, `NokoSpec.Agents`, `NokoSpec.Plugins`) and append:
- `import NokoSpec.Runtime`

---

## 3. Key Pitfalls and Verification Rationale

- **Dual-grep fail-closed check**: Read-only Wave 1 `formal/NokoSpec/Foundation/Routine.lean` legitimately defines `def admit`, so global scans check `\bsorry\b` across all of `NokoSpec NokoSpec.lean` (`test "$s" -eq 1`), while Wave 6 scans check `\b(sorry|admit)\b` across `NokoSpec/Runtime NokoSpec/Runtime.lean NokoSpec.lean` (`test "$s" -eq 1`). Using explicit `s=$?; test "$s" -eq 1` distinguishes "no matches" (exit `1`) from grep syntax/path errors (exit `2`).
- **No silent file absence**: Explicitly assert existence of all 6 Wave 6 Lean files and all 5 import edges before running `lake build`.

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root:

1. `cd formal && for f in NokoSpec.lean NokoSpec/Runtime.lean NokoSpec/Runtime/WorkRuntime.lean NokoSpec/Runtime/DirTxnAtomicity.lean NokoSpec/Runtime/RetentionPolicy.lean NokoSpec/Runtime/PkgRegistryResolve.lean; do test -f "$f" || { echo "MISSING: $f" >&2; exit 1; }; done && grep -qE '^import NokoSpec\.Runtime$' NokoSpec.lean && grep -qE '^import NokoSpec\.Runtime\.WorkRuntime$' NokoSpec/Runtime.lean && grep -qE '^import NokoSpec\.Runtime\.DirTxnAtomicity$' NokoSpec/Runtime.lean && grep -qE '^import NokoSpec\.Runtime\.RetentionPolicy$' NokoSpec/Runtime.lean && grep -qE '^import NokoSpec\.Runtime\.PkgRegistryResolve$' NokoSpec/Runtime.lean && lake build && (grep -rnE '\bsorry\b' NokoSpec NokoSpec.lean; s=$?; test "$s" -eq 1) && (grep -rnE '\b(sorry|admit)\b' NokoSpec/Runtime NokoSpec/Runtime.lean NokoSpec.lean; s=$?; test "$s" -eq 1)` -> exits `0` with zero warnings and zero errors.
2. `(grep -rnE '^\s*axiom\b|implemented_by' formal/NokoSpec formal/NokoSpec.lean; s=$?; test "$s" -eq 1)` -> exits `0` (zero custom axioms or `@[implemented_by]` overrides).

### Completion Criteria

- [x] `formal/NokoSpec/Runtime.lean` imports all 4 `NokoSpec.Runtime.*` modules
- [x] `formal/NokoSpec.lean` preserves all 10 prior imports and adds `import NokoSpec.Runtime`
- [x] Full `cd formal && lake build` (`-DwarningAsError=true`) and dual-grep verification exit `0`
- [x] Global custom-axiom / `implemented_by` scan exits `0`
- [x] Progress Log below updated by the implementing worker

---

## 5. Progress Log

### Session: 2026-11-28 (PLAN-WAVE-6 Step 4 Plan Authoring)
**Tasks Completed**: Plan authored for Wave 2 serial hub wiring and full `lake build` verification.

### Session: 2026-11-28 (PLAN-WAVE-6 Step 6 Implementation)
**Tasks Completed**: Added the ordered runtime hub imports and appended the runtime hub to the top-level imports. Full Lake build and both fail-closed scans exited 0. Formal review remains pending.

## Related Plans

- **Depends On**: `w6-lean-work-runtime.md`, `w6-lean-dirtxn-atomicity.md`, `w6-lean-retention-policy.md`, `w6-lean-pkg-registry-resolve.md`
- **Governs**: `p5-work-runtime.md`, `p5-dirtxn-retention.md`, `p5-pkg-registry.md`
