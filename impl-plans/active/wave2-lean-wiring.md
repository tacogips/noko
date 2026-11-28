# Wave 2 Child Plan: Lean 4 Root & Umbrella Module Wiring and Full Lake Verification

**Plan ID**: `wave2-lean-wiring`
**Status**: Ready
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§7, §8.1), `design-docs/specs/decisions.md` (D17, D21)
**Depends On**: `wave2-lean-acp`, `wave2-lean-gatewaykit`, `wave2-lean-agent-driver-policy`, `wave2-lean-codex-isolated-resume` (Wave 2)
**Write Paths**:
- `formal/NokoSpec/Protocol.lean`
- `formal/NokoSpec/Agents.lean`
- `formal/NokoSpec.lean`
- `impl-plans/active/wave2-lean-wiring.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Wire all six completed Wave 2 Lean 4 formal specification modules into the default `NokoSpec` Lake library target without modifying `formal/lakefile.toml`, and run the authoritative Wave 2 Lean 4 verification gate (`cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean`) under `-DwarningAsError=true`.

## Explicit Non-Goals & Forbidden Paths

- Do NOT edit `formal/lakefile.toml` (keep `defaultTargets = ["NokoSpec"]` and `moreLeanArgs = ["-DwarningAsError=true"]` untouched).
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
- Modify ONLY the four declared `writePaths`; update only this plan's Progress Log after verification passes.

## Tasks

### TASK-001: Create `formal/NokoSpec/Protocol.lean` and `formal/NokoSpec/Agents.lean`
**Status**: NOT_STARTED
**Parallelizable**: Yes
**Deliverables**: `formal/NokoSpec/Protocol.lean`, `formal/NokoSpec/Agents.lean`

### TASK-002: Update `formal/NokoSpec.lean` and Run Full Wave 2 Lake Build Gate
**Status**: NOT_STARTED
**Parallelizable**: No (depends on TASK-001)
**Deliverables**: `formal/NokoSpec.lean`, full `lake build` verification evidence

## Completion Criteria

- [ ] `formal/NokoSpec/Protocol.lean` imports all 4 `NokoSpec.Protocol.*` modules.
- [ ] `formal/NokoSpec/Agents.lean` imports both `NokoSpec.Agents.*` modules.
- [ ] `formal/NokoSpec.lean` preserves all 6 `NokoSpec.Common.*` imports and imports `NokoSpec.Protocol` and `NokoSpec.Agents`.
- [ ] `cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean` exits 0 with `-DwarningAsError=true`.
- [ ] Zero `axiom` declarations appear anywhere in `formal/NokoSpec/Protocol/` or `formal/NokoSpec/Agents/`.
- [ ] `formal/lakefile.toml` is unchanged and Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave2`:
```bash
rg -n '^defaultTargets|^moreLeanArgs|^import ' formal/lakefile.toml formal/NokoSpec.lean formal/NokoSpec/Protocol.lean formal/NokoSpec/Agents.lean
cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean
! grep -rnE '^\s*axiom\b' formal/NokoSpec/Protocol formal/NokoSpec/Agents
```
Expected evidence: all 8 imports in `NokoSpec.lean`, 4 in `Protocol.lean`, 2 in `Agents.lean`; `lake build` exits 0 with all baseline + 9 new Lean jobs compiled cleanly under `-DwarningAsError=true`; zero `sorry`/`admit`/`axiom` matches.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Plan specification created.
**Notes**: Runs in Wave 2 after all 4 Wave 1 Lean module plans complete.
