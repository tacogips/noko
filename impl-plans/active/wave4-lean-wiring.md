# Wave 4 Child Plan: Lean 4 SocialWebApple Umbrella Wiring & Full Lake Verification

**Plan ID**: `wave4-lean-wiring`
**Status**: Ready
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§7.1, §7.2, §9.1), `design-docs/specs/decisions.md` (D17, D21)
**Depends On**: `wave4-lean-social-tier`, `wave4-lean-web-guard`, `wave4-lean-webhooky`, `wave4-lean-s3-anydoc-apple` (Wave 2)
**Write Paths**:
- `formal/NokoSpec/Plugins/SocialWebApple.lean`
- `formal/NokoSpec.lean`
- `formal/.lake/build`
- `impl-plans/active/wave4-lean-wiring.md`
**Shared Paths**: None
**Artifact Roots**:
- `formal/.lake/build`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Wire all five completed Wave 4 Lean 4 formal specification modules under `formal/NokoSpec/Plugins/SocialWebApple/` into the default `NokoSpec` Lake library target via `formal/NokoSpec/Plugins/SocialWebApple.lean` and a single new import line in `formal/NokoSpec.lean`, WITHOUT creating `formal/NokoSpec/Plugins.lean` (owned by Wave 3) and WITHOUT editing `formal/lakefile.toml`. Then run the authoritative Wave 4 formal verification gate (`cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean`) under `-DwarningAsError=true`.

## Explicit Non-Goals & Forbidden Paths

- **CRITICAL CROSS-WAVE BOUNDARY**: Do NOT create or touch `formal/NokoSpec/Plugins.lean` (owned by Wave 3). Import `NokoSpec.Plugins.SocialWebApple` directly from `formal/NokoSpec.lean`.
- Do NOT edit `formal/lakefile.toml` (keep `defaultTargets = ["NokoSpec"]` and `moreLeanArgs = ["-DwarningAsError=true"]` untouched) or `formal/lake-manifest.json`.
- Do NOT write Lake outputs outside `formal/.lake/build` and do NOT stage or commit `formal/.lake/build` (it is gitignored under `formal/.lake/` in `.gitignore` and tracked strictly as an `artifactRoots` digest/count manifest).
- Do NOT edit any Wave 1 Lean 4 module (`formal/NokoSpec/Plugins/SocialWebApple/*.lean`) or any pre-existing `formal/NokoSpec/{Common,Foundation,Protocol,Agents}*` file; if any Wave 1 module fails `lake build`, report the exact compiler error as a blocker rather than editing outside `writePaths`.
- Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `design-docs/specs/*`, or any `p3-*.md` plan.
- Write strictly in English without emojis or private email addresses.

## Reference Patterns to Imitate

- Existing root wiring file: `formal/NokoSpec.lean` (lines 1-9: 6 `NokoSpec.Common.*` + `Foundation` + `Protocol` + `Agents`).
- Existing umbrella modules: `formal/NokoSpec/Foundation.lean`, `formal/NokoSpec/Protocol.lean`, `formal/NokoSpec/Agents.lean` (flat import lists with zero extra definitions or warnings).
- Prior Wave 2 wiring precedent: `impl-plans/completed/wave2-lean-wiring.md` (including `formal/.lake/build` declared in both `writePaths` and `artifactRoots`).

## Exact File-Level Deliverables

### 1. `formal/NokoSpec/Plugins/SocialWebApple.lean`
Exact imports (no extra definitions, zero warnings):
```lean
import NokoSpec.Plugins.SocialWebApple.SocialTierPolicy
import NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard
import NokoSpec.Plugins.SocialWebApple.WebhookySecurity
import NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy
import NokoSpec.Plugins.SocialWebApple.ApplePlatformGate
```

### 2. `formal/NokoSpec.lean`
Preserve ALL 9 existing imports verbatim and append the single Wave 4 umbrella import:
```lean
import NokoSpec.Common.AssocMap
import NokoSpec.Common.ListLemmas
import NokoSpec.Common.Rel
import NokoSpec.Common.WriteRetry
import NokoSpec.Common.GoogleTokenSource
import NokoSpec.Common.TomlSubset
import NokoSpec.Foundation
import NokoSpec.Protocol
import NokoSpec.Agents
import NokoSpec.Plugins.SocialWebApple
```

## Critical Invariants & Pitfalls to Avoid

- Never drop any of the 9 pre-existing imports in `formal/NokoSpec.lean`.
- Never create `formal/NokoSpec/Plugins.lean`; verify `test ! -e formal/NokoSpec/Plugins.lean` passes.
- Because `formal/lakefile.toml` enforces `-DwarningAsError=true`, any warning in any imported module fails `lake build`.
- Verify zero `sorry`, zero `admit` (tactic or identifier), zero custom `axiom` declarations, and zero `@[implemented_by]` escapes across `formal/NokoSpec/Plugins/SocialWebApple/`.

## Edit Safety & Drift Protocol

- Read `formal/NokoSpec.lean` and `formal/lakefile.toml` fresh before editing.
- Modify ONLY the four declared `writePaths` (three authored source files plus the gitignored `formal/.lake/build` artifact root populated by `cd formal && lake build`); update only this plan's Progress Log after verification passes.

## Tasks

### TASK-001: Create `formal/NokoSpec/Plugins/SocialWebApple.lean`
**Status**: Pending
**Parallelizable**: Yes
**Deliverables**: `formal/NokoSpec/Plugins/SocialWebApple.lean`

### TASK-002: Update `formal/NokoSpec.lean` and Run Authoritative Wave 4 Lake Build Gate
**Status**: Pending
**Parallelizable**: No (depends on TASK-001)
**Deliverables**: `formal/NokoSpec.lean`, full `lake build` verification evidence

## Completion Criteria

- [ ] `formal/NokoSpec/Plugins/SocialWebApple.lean` imports all 5 `NokoSpec.Plugins.SocialWebApple.*` modules.
- [ ] `formal/NokoSpec.lean` preserves all 9 existing imports and imports `NokoSpec.Plugins.SocialWebApple`.
- [ ] `formal/NokoSpec/Plugins.lean` does NOT exist (`test ! -e formal/NokoSpec/Plugins.lean`).
- [ ] `cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean` exits 0 under `-DwarningAsError=true`.
- [ ] Zero custom `axiom` or `implemented_by` declarations appear in `formal/NokoSpec/Plugins/SocialWebApple/`.
- [ ] `formal/lakefile.toml` is unchanged and Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave4`:
```bash
test ! -e formal/NokoSpec/Plugins.lean
rg -n '^defaultTargets|^moreLeanArgs|^import ' formal/lakefile.toml formal/NokoSpec.lean formal/NokoSpec/Plugins/SocialWebApple.lean
cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean
! grep -rnE '^\s*axiom\b|implemented_by' formal/NokoSpec/Plugins/SocialWebApple
```
Expected evidence: `formal/NokoSpec/Plugins.lean` absent; 10 imports in `formal/NokoSpec.lean` and 5 in `SocialWebApple.lean`; `lake build` exits 0 with zero warnings under `-DwarningAsError=true`; zero `sorry`/`admit`/`axiom`/`implemented_by` matches.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Child plan specification authored.
**Notes**: Runs in Wave 2 after all 4 Wave 1 Lean module plans complete; `formal/.lake/build` pre-authorized in `writePaths` and `artifactRoots`.
