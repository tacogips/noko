# Wave 7 Child Plan: Lean 4 Services Module Aggregation & Root Wiring

**Plan ID**: `wave7-lean-wiring`
**Status**: Ready
**Wave**: 2 (serial, depends on all 4 Wave 1 `wave7-lean-*` plans)
**Depends On**: `wave7-lean-plugin-system`, `wave7-lean-server-publicweb`, `wave7-lean-bot-pairing`, `wave7-lean-ask-router`
**Design References**: `design-docs/specs/design-server-cli-bots-ask.md` (§9, §12 C4), `design-docs/specs/decisions.md` (D17, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Wire all 5 Wave 1 Lean 4 Services specification modules into the `NokoSpec` Lake library and execute the complete Wave 7 formal verification build gate:
1. Create `formal/NokoSpec/Services.lean` importing all 5 `NokoSpec.Services.*` modules.
2. Update `formal/NokoSpec.lean` to retain all 11 existing imports (`6 Common + Foundation + Protocol + Agents + Plugins + Core`) unchanged and add `import NokoSpec.Services`.
3. Run the full serial `cd formal && lake build` (`-DwarningAsError=true` configured in `formal/lakefile.toml`) plus per-module import verification and zero `sorry`/`admit` checks.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Core.lean` (exact hub import file style)
- `formal/NokoSpec.lean` (current root imports)
- `impl-plans/completed/wave5-lean-wiring.md` (serial wiring + `formal/.lake/build` artifact root pattern)

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/lakefile.toml`, `formal/lake-manifest.json`, `formal/NokoSpec/Common/*`, any existing `Foundation`/`Protocol`/`Agents`/`Plugins`/`Core` module, any of the 5 `formal/NokoSpec/Services/*.lean` files, `design-docs/`, `src/`, `Cargo.toml`, or any sibling plan file.
- If a compilation failure is discovered inside a `formal/NokoSpec/Services/*.lean` module, report it clearly as a blocker rather than editing outside `writePaths`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `formal/NokoSpec/Services.lean`
Exact 5 module imports (one per line, no extra unused declarations):
```lean
import NokoSpec.Services.PluginSystem
import NokoSpec.Services.ServerAuthSandbox
import NokoSpec.Services.PublicWebPolicy
import NokoSpec.Services.BotPairingAuth
import NokoSpec.Services.AskRouterPolicy
```

### Deliverable 2: `formal/NokoSpec.lean`
Read `formal/NokoSpec.lean` freshly before editing, retain ALL 11 existing imports unchanged, and append `import NokoSpec.Services`:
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
import NokoSpec.Plugins
import NokoSpec.Core
import NokoSpec.Services
```

---

## Parallel Execution and Edit Safety Protocol
- Runs in Wave 2 strictly AFTER all 4 `wave7-lean-*` Wave 1 plans succeed.
- Read `formal/NokoSpec.lean` freshly before editing to verify all 11 existing imports are preserved verbatim.
- Touch ONLY this plan's declared `writePaths` (`sharedPaths: []`, `artifactRoots: ["formal/.lake/build"]`):
  - `formal/NokoSpec/Services.lean` (tracked source path)
  - `formal/NokoSpec.lean` (tracked source path)
  - `formal/.lake/build` (authorized artifact root for generated `lake build` output; gitignored, never committed)
  - `impl-plans/active/wave7-lean-wiring.md` (tracked source path)
- Note on `admit` scan: pre-existing `formal/NokoSpec/Foundation/Routine.lean:65` defines a function named `def admit`, so global `\bsorry\b` is scanned across the entire `NokoSpec` tree while `\badmit\b` is scanned strictly across `NokoSpec/Services` and `NokoSpec/Services.lean` (matching `design-server-cli-bots-ask.md` §9 line 708).

---

## Verification Commands and Required Evidence

```bash
rg -qx 'import NokoSpec\.Services' formal/NokoSpec.lean \
  && (for m in PluginSystem ServerAuthSandbox PublicWebPolicy BotPairingAuth AskRouterPolicy; do \
        rg -qx "import NokoSpec\.Services\.${m}" formal/NokoSpec/Services.lean || exit 1; \
      done) \
  && (cd formal && lake build && ! grep -rnE '\bsorry\b' NokoSpec NokoSpec.lean && ! grep -rnE '\badmit\b' NokoSpec/Services NokoSpec/Services.lean)
```
Expected evidence:
- All 5 `import NokoSpec.Services.<Module>` lines exist verbatim in `formal/NokoSpec/Services.lean`.
- All 11 pre-existing imports plus `import NokoSpec.Services` exist verbatim in `formal/NokoSpec.lean`.
- `cd formal && lake build` succeeds cleanly with exit status `0` under `-DwarningAsError=true`.
- Zero `sorry` across `NokoSpec` / `NokoSpec.lean`, and zero `admit` across `NokoSpec/Services` / `NokoSpec/Services.lean`.

---

## Completion Criteria
- [ ] `formal/NokoSpec/Services.lean` created with all 5 `NokoSpec.Services.*` imports.
- [ ] `formal/NokoSpec.lean` updated retaining all 11 pre-existing imports and adding `import NokoSpec.Services`.
- [ ] Full serial verification gate passes with exit status `0`, zero warnings, zero `sorry`, and zero `admit` in `NokoSpec/Services`.
- [ ] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Waiting for Wave 1 `wave7-lean-*` plans.
**Blockers**: None.
