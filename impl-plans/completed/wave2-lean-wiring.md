# Wave 2 Child Plan: Lean 4 Root & Umbrella Module Wiring and Full Lake Verification

**Plan ID**: `wave2-lean-wiring`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§7, §8.1), `design-docs/specs/decisions.md` (D17, D21)
**Depends On**: `wave2-lean-acp`, `wave2-lean-gatewaykit`, `wave2-lean-agent-driver-policy`, `wave2-lean-codex-isolated-resume` (Wave 2)
**Write Paths**:
- `formal/NokoSpec/Protocol.lean`
- `formal/NokoSpec/Agents.lean`
- `formal/NokoSpec.lean`
- `formal/.lake/build`
- `impl-plans/active/wave2-lean-wiring.md`
**Shared Paths**: None
**Artifact Roots**:
- `formal/.lake/build`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Wire all six completed Wave 2 Lean 4 formal specification modules into the default `NokoSpec` Lake library target without modifying `formal/lakefile.toml`, and run the authoritative Wave 2 Lean 4 verification gate (`cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean`) under `-DwarningAsError=true`.

## Explicit Non-Goals & Forbidden Paths

- Do NOT edit `formal/lakefile.toml` (keep `defaultTargets = ["NokoSpec"]` and `moreLeanArgs = ["-DwarningAsError=true"]` untouched) or `formal/lake-manifest.json`.
- Do NOT write Lake outputs outside `formal/.lake/build` and do NOT stage or commit `formal/.lake/build` (it is gitignored under `formal/.lake/` in `.gitignore` and declared as an artifact root for native fanout tracking).
- Do NOT edit any of the six Wave 1 Lean 4 module files (`formal/NokoSpec/Protocol/*.lean`, `formal/NokoSpec/Agents/*.lean`) or `formal/NokoSpec/Common/*.lean`; if a Wave 1 module fails `lake build`, report the exact compiler error cleanly rather than editing outside `writePaths`.
- Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `design-docs/specs/*`, or any `p1-*.md`/`p2-*.md` plan.
- Write strictly in English without emojis or private email addresses.

## Reference Patterns to Imitate

- Existing root wiring file: `formal/NokoSpec.lean` (lines 1-6: six `import NokoSpec.Common.*` lines).
- Lake library configuration: `formal/lakefile.toml` (`defaultTargets = ["NokoSpec"]`, `moreLeanArgs = ["-DwarningAsError=true"]`).

## Exact File-Level Deliverables

### 1. `formal/NokoSpec/Protocol.lean`
Exact imports (no extra definitions, zero warnings):
```lean
import NokoSpec.Protocol.AcpWire
import NokoSpec.Protocol.AcpStateMachine
import NokoSpec.Protocol.GatewayKitTier
import NokoSpec.Protocol.GatewayKitGqlBudget
```

### 2. `formal/NokoSpec/Agents.lean`
Exact imports (no extra definitions, zero warnings):
```lean
import NokoSpec.Agents.AgentDriverPolicy
import NokoSpec.Agents.CodexIsolatedResume
```

### 3. `formal/NokoSpec.lean`
Preserve ALL six existing `NokoSpec.Common.*` imports verbatim and append the two Wave 2 umbrella imports:
```lean
import NokoSpec.Common.AssocMap
import NokoSpec.Common.ListLemmas
import NokoSpec.Common.Rel
import NokoSpec.Common.WriteRetry
import NokoSpec.Common.GoogleTokenSource
import NokoSpec.Common.TomlSubset
import NokoSpec.Protocol
import NokoSpec.Agents
```

## Critical Invariants & Pitfalls to Avoid

- Never drop any of the six pre-existing `NokoSpec.Common.*` imports (`AssocMap`, `ListLemmas`, `Rel`, `WriteRetry`, `GoogleTokenSource`, `TomlSubset`).
- Because `formal/lakefile.toml` sets `moreLeanArgs = ["-DwarningAsError=true"]`, even a benign warning in any imported module will fail `lake build`.
- Verify zero `sorry`, zero `admit`, and zero custom axioms (`axiom ` declarations) across the entire `formal/NokoSpec` tree.

## Edit Safety & Drift Protocol

- Read `formal/NokoSpec.lean` and `formal/lakefile.toml` fresh before editing.
- Modify ONLY the five declared `writePaths` (the four authored source files plus the gitignored `formal/.lake/build` artifact root populated by `cd formal && lake build`); update only this plan's Progress Log after verification passes.

## Tasks

### TASK-001: Create `formal/NokoSpec/Protocol.lean` and `formal/NokoSpec/Agents.lean`
**Status**: COMPLETED
**Parallelizable**: Yes
**Deliverables**: `formal/NokoSpec/Protocol.lean`, `formal/NokoSpec/Agents.lean`

### TASK-002: Update `formal/NokoSpec.lean` and Run Full Wave 2 Lake Build Gate
**Status**: COMPLETED
**Parallelizable**: No (depends on TASK-001)
**Deliverables**: `formal/NokoSpec.lean`, full `lake build` verification evidence

## Completion Criteria

- [x] `formal/NokoSpec/Protocol.lean` imports all 4 `NokoSpec.Protocol.*` modules.
- [x] `formal/NokoSpec/Agents.lean` imports both `NokoSpec.Agents.*` modules.
- [x] `formal/NokoSpec.lean` preserves all 6 `NokoSpec.Common.*` imports and imports `NokoSpec.Protocol` and `NokoSpec.Agents`.
- [x] `cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean` exits 0 with `-DwarningAsError=true`.
- [x] Zero `axiom` declarations appear anywhere in `formal/NokoSpec/Protocol/` or `formal/NokoSpec/Agents/`.
- [x] `formal/lakefile.toml` is unchanged and Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave2`:
```bash
rg -n '^defaultTargets|^moreLeanArgs|^import ' formal/lakefile.toml formal/NokoSpec.lean formal/NokoSpec/Protocol.lean formal/NokoSpec/Agents.lean
cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean
! grep -rnE '^\s*axiom\b' formal/NokoSpec/Protocol formal/NokoSpec/Agents
```
Expected evidence: all 8 imports in `NokoSpec.lean`, 4 in `Protocol.lean`, 2 in `Agents.lean`; `lake build` exits 0 with all baseline + 9 new Lean jobs compiled cleanly under `-DwarningAsError=true`; zero `sorry`/`admit`/`axiom` matches.

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)

- **Trigger**: Wave 3 (`implementation-wave-outcome`) reported an `implementation-dependency` blocker on `wave2-lean-wiring` (`Authorized Lake build-output location`): running `cd formal && lake build` writes compiled `.olean`/`.ilean`/`.trace`/`.c`/`.hash`/`.setup.json` artifacts to `formal/.lake/build`, which was not declared in `writePaths` or `artifactRoots`.
- **Decision**:
  1. Authorize `formal/.lake/build` in `wave2-lean-wiring`'s `writePaths` and declare `formal/.lake/build` in `artifactRoots`.
  2. Keep the four authored source files (`formal/NokoSpec/Protocol.lean`, `formal/NokoSpec/Agents.lean`, `formal/NokoSpec.lean`, `impl-plans/active/wave2-lean-wiring.md`) as full-content source snapshot paths, while `formal/.lake/build` is tracked strictly as a bounded digest/count artifact root manifest (never as source content).
  3. Keep `sharedPaths` empty (`[]`), keep `formal/lakefile.toml` and `formal/lake-manifest.json` read-only and unmodified, and keep `formal/.lake/build` uncommitted (already ignored by `.gitignore` entry `formal/.lake/`).
  4. Keep all seven previously accepted Wave 1 plans (`wave2-plans-p1-acp-tool-kit`, `wave2-plans-p1-oauth-p2-core`, `wave2-plans-p2-codex-agent-cli`, `wave2-lean-acp`, `wave2-lean-gatewaykit`, `wave2-lean-agent-driver-policy`, `wave2-lean-codex-isolated-resume`) unchanged as `acceptedDependencies`; no other plan owns or writes `formal/.lake/build`, so there is zero write contention.
- **Verification Contract**: Run the exact verification commands above in foreground from `/Users/taco/gits/tacogips/noko-wave2`, confirming `cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean` exits 0 under `-DwarningAsError=true`, all generated Lake build outputs stay within `formal/.lake/build`, and `git status --short` shows only the four authored source files among `wave2-lean-wiring`'s tracked/untracked changes.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Plan specification created.
**Notes**: Runs in Wave 2 after all 4 Wave 1 Lean module plans complete.

### Session: 2026-11-28 (Step 4 Checkpoint Amendment, Round 1)
**Tasks Completed**: Authorized `formal/.lake/build` in `writePaths` and `artifactRoots` to unblock `cd formal && lake build` verification.
**Notes**: Bounded `blocked-wave-scope-or-contract` amendment; no design changes and no changes to the 7 accepted Wave 1 plans.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 and TASK-002.
**Notes**: Added both umbrella modules and root imports; preserved all six Common imports. The import inventory, full Lake build with zero placeholders, and custom axiom checks passed. Formal review and workflow finalization remain downstream.
