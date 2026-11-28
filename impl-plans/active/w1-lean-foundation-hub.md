# Wave 1 Lean 4 Specification: Foundation Hub and Full Lake Build Verification

**Plan ID**: `w1-lean-foundation-hub`
**Status**: Ready (Depends on Wave 1 Lean Plans)
**Wave**: 2 (Serial integration after all 4 Wave 1 Lean plans complete)
**Design Reference**: `design-docs/specs/design-lean-verification.md#2-toolchain-and-build-policy`, `#3-repository-layout-formal`, `#4-wave-1-foundation-specifications`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Wire all seven completed `NokoSpec.Foundation.*` Lean 4 specification modules into `formal/NokoSpec/Foundation.lean` and `formal/NokoSpec.lean`, then run the full authoritative `lake build` (`-DwarningAsError=true`) and zero-`sorry`/zero-`admit`/zero-custom-axiom verification across the entire `NokoSpec` library.

### Scope and Write Ownership

- **Depends On**: `w1-lean-fsafe-flock`, `w1-lean-httpx-retry`, `w1-lean-cron-routine`, `w1-lean-cliargs`
- **Write Paths**: `formal/NokoSpec/Foundation.lean`, `formal/NokoSpec.lean`, `impl-plans/active/w1-lean-foundation-hub.md`
- **Shared Paths**: None.
- **Non-Goals / Forbidden Changes**:
  - Do NOT modify any `formal/NokoSpec/Common/*.lean` file or rewrite the Wave 1 `Foundation/*.lean` modules (if any Wave 1 module fails `lake build`, report the exact compiler error as a blocker rather than silently weakening proofs).
  - Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, or read-only reference repos.

### Existing Patterns to Imitate

- `formal/NokoSpec.lean` lines 1-6: flat module import list with zero trailing comments or unused imports.

---

## 2. Target Files and Exact Imports

### Deliverable 1: `formal/NokoSpec/Foundation.lean`

Must import all seven Wave 1 Foundation modules in deterministic order:
- `import NokoSpec.Foundation.Fsafe`
- `import NokoSpec.Foundation.Httpx`
- `import NokoSpec.Foundation.Retry`
- `import NokoSpec.Foundation.Flock`
- `import NokoSpec.Foundation.Cron`
- `import NokoSpec.Foundation.Routine`
- `import NokoSpec.Foundation.CliArgs`

### Deliverable 2: `formal/NokoSpec.lean`

Must preserve all six existing `NokoSpec.Common.*` imports (`AssocMap`, `ListLemmas`, `Rel`, `WriteRetry`, `GoogleTokenSource`, `TomlSubset`) and add `import NokoSpec.Foundation`.

---

## 3. Verification Commands and Completion Criteria

Run in foreground from workspace root:

1. `cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean` -> exits `0` (all `NokoSpec` jobs compile cleanly under `-DwarningAsError=true` with zero warnings and zero `sorry`/`admit`).
2. `! grep -rnE '^\s*axiom\b|implemented_by' formal/NokoSpec formal/NokoSpec.lean` -> exits `0` (zero custom axioms or `@[implemented_by]` escapes).
3. `ls formal/NokoSpec/Foundation/{Fsafe,Httpx,Retry,Flock,Cron,Routine,CliArgs}.lean formal/NokoSpec/Foundation.lean formal/NokoSpec.lean` -> exits `0` (all 9 expected Lean files exist).

### Completion Criteria

- [ ] `formal/NokoSpec/Foundation.lean` imports all 7 Foundation modules
- [ ] `formal/NokoSpec.lean` imports all 6 Common modules plus `NokoSpec.Foundation`
- [ ] `cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean` exits `0` with zero warnings
- [ ] Zero custom axioms or `implemented_by` overrides across `formal/NokoSpec`
- [ ] Progress Log below updated by the implementing worker

---

## 4. Progress Log

### Session: 2026-11-28 (Wave 1 Plan Creation)
**Tasks Completed**: Plan authored for Wave 2 serial hub wiring and full `lake build` verification.

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)

- **Blocker Resolved**: Proactively aligned Wave 2 with the Wave 1 blocked-wave amendment (`workflowMode` changed from `"design-and-implement"` to `"issue-resolution"` so Step 6's admission gate succeeds cleanly after Wave 1 completes).
- **Authority & Workflow-Mode Decision**: Authoritative workflow mode is `issue-resolution` for Step 6 execution of `w1-lean-foundation-hub`. Once all four Wave 1 plans succeed, the implementing worker is authorized to create `formal/NokoSpec/Foundation.lean`, update `formal/NokoSpec.lean`, run full `cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean`, and update this file's Progress Log.
- **Unchanged Scope & Guardrails**: No extra `writePaths` are required (`sharedPaths` remains empty; `dependsOn` stays all four Wave 1 plans). The D17/D21 constraint forbidding edits to `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `formal/NokoSpec/Common/*`, and gated `p0-*.md` Rust plans remains strictly in force.

## Related Plans

- **Depends On**: `w1-lean-fsafe-flock.md`, `w1-lean-httpx-retry.md`, `w1-lean-cron-routine.md`, `w1-lean-cliargs.md`
