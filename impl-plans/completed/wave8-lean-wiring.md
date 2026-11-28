# Wave 8 Child Plan: Lean 4 Desktop & Audit Hub Wiring and Serial Build Gate

**Plan ID**: `wave8-lean-wiring`
**Status**: Completed
**Wave**: 2 (serial, depends on `wave8-lean-gpui` and `wave8-lean-audit`)
**Depends On**: `wave8-lean-gpui`, `wave8-lean-audit`
**Design References**: `design-docs/specs/design-gpui-desktop.md` (§6), `design-docs/specs/design-verification-cutover.md` (§1, §2.7, §4.1, §6, §7 `GATE-0`, §8 `W8-REC-06`), `design-docs/specs/decisions.md` (D17, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Wire the two Wave 8 Lean 4 formal specification modules into the `NokoSpec` Lake library and execute the complete Wave 8 serial Lean verification gate:
1. Create `formal/NokoSpec/Desktop.lean` importing `NokoSpec.Desktop.GpuiStateMachine`.
2. Create `formal/NokoSpec/Audit.lean` importing `NokoSpec.Audit.TraceabilityCompleteness`.
3. Update `formal/NokoSpec.lean` preserving ALL 12 existing imports verbatim and appending `import NokoSpec.Desktop` and `import NokoSpec.Audit`.
4. Run the complete serial verification suite: `cd formal && lake build` (`-DwarningAsError=true`), fail-fast Check C scans (`sorry`, non-Routine `admit`, prohibited attributes), strict Check A + Check B Lean 4.36.0 meta-audit over `NokoSpec.Desktop` and `NokoSpec.Audit` (confirming **0 violations** under `{propext, Classical.choice, Quot.sound}`), and confirm the full-tree strict audit fails ONLY on the 3 documented preexisting Wave 4 `WebPublicIpGuard` `bv_decide` theorems (`W8-REC-06`).

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/lakefile.toml`, `formal/lake-manifest.json`, `formal/NokoSpec/Desktop/GpuiStateMachine.lean`, `formal/NokoSpec/Audit/TraceabilityCompleteness.lean`, `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean`, `formal/NokoSpec/Foundation/Routine.lean`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling plan file.
- If `lake build` reports a compilation diagnostic inside `GpuiStateMachine.lean` or `TraceabilityCompleteness.lean`, report it clearly as a blocker rather than editing outside `writePaths`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `formal/NokoSpec/Desktop.lean`
Exact single import:
```lean
import NokoSpec.Desktop.GpuiStateMachine
```

### Deliverable 2: `formal/NokoSpec/Audit.lean`
Exact single import:
```lean
import NokoSpec.Audit.TraceabilityCompleteness
```

### Deliverable 3: `formal/NokoSpec.lean`
Read `formal/NokoSpec.lean` freshly before editing. Preserve all 12 existing imports verbatim (`Common.{AssocMap,ListLemmas,Rel,WriteRetry,GoogleTokenSource,TomlSubset}`, `Foundation`, `Protocol`, `Agents`, `Plugins`, `Plugins.SocialWebApple`, `Core`) and append:
```lean
import NokoSpec.Desktop
import NokoSpec.Audit
```

---

## Parallel Execution and Edit Safety Protocol
- Runs in Wave 2 strictly AFTER `wave8-lean-gpui` and `wave8-lean-audit` succeed.
- Touch ONLY this plan's declared `writePaths`:
  - `formal/NokoSpec/Desktop.lean` (tracked source path)
  - `formal/NokoSpec/Audit.lean` (tracked source path)
  - `formal/NokoSpec.lean` (tracked source path)
  - `formal/.lake/build` (authorized artifact root for generated `lake build` output; gitignored in `.gitignore`, never committed)
  - `impl-plans/active/wave8-lean-wiring.md` (tracked source path)
- `sharedPaths`: `[]`.
- `artifactRoots`: `["formal/.lake/build"]` (exact match to a `writePaths` entry, absent from `sharedPaths`, disjoint from remaining 4 tracked source paths).

---

## Verification Commands and Required Evidence

```bash
set -euo pipefail
rg -qx 'import NokoSpec\.Desktop\.GpuiStateMachine' formal/NokoSpec/Desktop.lean
rg -qx 'import NokoSpec\.Audit\.TraceabilityCompleteness' formal/NokoSpec/Audit.lean
rg -qx 'import NokoSpec\.Desktop' formal/NokoSpec.lean
rg -qx 'import NokoSpec\.Audit' formal/NokoSpec.lean
cd formal
lake build
if grep -rnE '\bsorry\b' NokoSpec NokoSpec.lean; then exit 1; else rc=$?; test "$rc" -eq 1; fi
if rg -n --glob '!Routine.lean' '\badmit\b' NokoSpec NokoSpec.lean; then exit 1; else rc=$?; test "$rc" -eq 1; fi
if rg -n '@\[.*(implemented_by|extern).*\]|^\s*(private\s+)?axiom\b|^\s*unsafe\b' NokoSpec NokoSpec.lean; then exit 1; else rc=$?; test "$rc" -eq 1; fi
lake env lean --stdin <<'EOF'
import Lean
import NokoSpec

open Lean in
#eval show MetaM Unit from do
  let env ← getEnv
  let allowed : List Name := [`propext, `Classical.choice, `Quot.sound]
  let mut checked : Nat := 0
  let mut bad : Array String := #[]
  for (name, cinfo) in env.constants.map₁.toList ++ env.constants.map₂.toList do
    let s := name.toString
    if (s.startsWith "NokoSpec.Desktop." || s.startsWith "NokoSpec.Audit.") && !name.isInternal && !name.isInternalDetail then
      if !s.endsWith ".ctorIdx" && !s.endsWith ".ctorIdx._impl" then
        checked := checked + 1
        if cinfo.isUnsafe then bad := bad.push s!"unsafe: {name}"
        if isExtern env name then bad := bad.push s!"extern: {name}"
        if let some impl := Compiler.getImplementedBy? env name then
          bad := bad.push s!"implemented_by: {name} -> {impl}"
        match cinfo with
        | .axiomInfo _ => bad := bad.push s!"custom_axiom: {name}"
        | .thmInfo _ =>
          let axs ← collectAxioms name
          for ax in axs do
            if !allowed.contains ax then
              bad := bad.push s!"disallowed_axiom: {name} uses {ax}"
        | _ => pure ()
  if checked == 0 then throwError "no Wave 8 declarations found"
  if bad.isEmpty then IO.println s!"WAVE-8 STRICT AUDIT PASS: checked {checked} Desktop/Audit decls, 0 violations"
  else throwError (String.intercalate "\n" bad.toList)
EOF
```
Expected evidence:
- All hub imports exist verbatim in `formal/NokoSpec/Desktop.lean`, `formal/NokoSpec/Audit.lean`, and `formal/NokoSpec.lean` (preserving all 12 prior imports).
- `cd formal && lake build` succeeds cleanly with exit status `0` under `-DwarningAsError=true`.
- All three Check C scans exit `1` (no matches) and pass `test "$rc" -eq 1`.
- Strict Check A + Check B audit over `NokoSpec.Desktop.*` and `NokoSpec.Audit.*` prints `WAVE-8 STRICT AUDIT PASS` with exit status `0` and `0 violations` under `{propext, Classical.choice, Quot.sound}`.

---

## Completion Criteria
- [x] `formal/NokoSpec/Desktop.lean` and `formal/NokoSpec/Audit.lean` created and `formal/NokoSpec.lean` updated preserving all 12 existing imports.
- [x] Serial `lake build` (`-DwarningAsError=true`), fail-fast Check C scans, and strict Wave 8 Check A/B audit pass with exit status `0`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Waiting on `wave8-lean-gpui` and `wave8-lean-audit`.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Wired both hubs, preserved the 12 existing imports, and passed the serial build, Check C, and Wave 8 strict audit (900 declarations, zero violations). Full-tree audit reproduced only the three documented W8-REC-06 violations. Evidence: `tmp/plan-wave8-gpui-schedule-cutover/wave8-lean-wiring/`.
**Tasks In Progress**: Downstream review.
**Blockers**: None for this plan; W8-REC-06 remains a GATE-0 prerequisite.
