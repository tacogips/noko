# Wave 1 Lean 4 Specification: Foundation CliArgs

**Plan ID**: `w1-lean-cliargs`
**Status**: In Progress
**Wave**: 1 (Parallelizable; zero dependencies)
**Design Reference**: `design-docs/specs/design-lean-verification.md#47-foundationcliargslean`; `design-docs/specs/command.md#2-global-conventions`; `design-docs/specs/architecture.md#31-layer-0-foundation-crates`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author the complete, warning-free, zero-`sorry` Lean 4.36.0 formal specification and machine-checked proofs for `NokoSpec.Foundation.CliArgs` (flag-grammar scanner primitives, `--` terminator barrier, leading-dash value guard, and remote-selector validation), governing `noko-cliargs`.

### Scope and Write Ownership

- **Write Paths**: `formal/NokoSpec/Foundation/CliArgs.lean`, `impl-plans/active/w1-lean-cliargs.md`
- **Shared Paths**: None (do NOT edit `formal/NokoSpec/Foundation.lean` or `formal/NokoSpec.lean`; Wave 2 `w1-lean-foundation-hub` wires those imports).
- **Non-Goals / Forbidden Changes**:
  - Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `formal/NokoSpec/Common/*`, or read-only reference repos.
  - Do NOT run `lake build` concurrently from Wave 1 (use read-only `lake env lean -DwarningAsError=true`).
  - Do NOT use `sorry`, `admit`, custom `axiom`, `@[implemented_by]`, or Mathlib imports.

### Existing Patterns to Imitate

- `formal/NokoSpec/Common/TomlSubset.lean:tokenize`, `parse`, `#guard` — clean string-tokenization and decidable theorem style under Lean 4.36.0 `-DwarningAsError=true`.

---

## 2. Target Files, Symbols, and Proof Obligations

### Deliverable 1: `formal/NokoSpec/Foundation/CliArgs.lean` (`namespace NokoSpec.Foundation.CliArgs`)

| Category | Required Symbols / Signatures |
|----------|-------------------------------|
| Scanner & token model | `inductive Token \| longFlag (name : String) \| shortFlag (name : String) \| attachedValue (flag value : String) \| terminator \| positional (value : String)`; `structure ScanState` (`args : List String`, `afterTerminator : Bool`); `isHelpToken (t : Token) : Bool` (`longFlag "help"` or `shortFlag "h"`); `classifyArg (arg : String) : Token` (`"--"` -> `.terminator`; `"--" ++ rest` split on first `'='` -> `.attachedValue` or `.longFlag`; single `"-"` or non-dash -> `.positional`; `"-x"` -> `.shortFlag`); `nextToken (st : ScanState) : Option (Token × ScanState)` (when `st.afterTerminator = true`, always emits `.positional arg`; when `classifyArg arg = .terminator`, sets `afterTerminator := true`); `inductive ValueError \| missingValue \| leadingDashValue`; `consumeValue (st : ScanState) (rejectLeadingDash : Bool) : Except ValueError (String × ScanState)`; `scanAll (args : List String) : List Token` |
| Remote selector model | `inductive RemoteSelector \| localHost \| named (name : String) \| allRemotes`; `inductive RemoteSelectorError \| mutuallyExclusive \| wildcardRejected \| emptyName`; `validateRemoteSelector (remote : Option String) (allRemotes : Bool) : Except RemoteSelectorError RemoteSelector` |
| Proved theorems | 1. **Termination & strict consumption**: `nextToken_decreases_length` — whenever `nextToken st = some (tok, st')`, `st'.args.length < st.args.length` (specifically `st'.args.length + 1 = st.args.length`), ensuring `scanAll` terminates structurally on every `List String` and preserves output length `(scanAll args).length = args.length`. 2. **Terminator barrier**: `afterTerminator_only_positional` — whenever `st.afterTerminator = true`, every token produced by scanning `st` is `.positional _` (specifically `scanFrom { args, afterTerminator := true } = args.map Token.positional`) and `isHelpToken` is `false` for every emitted token, so `--help` and `--flag` after `--` are never parsed as flags or help requests. 3. **Leading-dash value safety**: `attachedValue_allows_leading_dash` (`classifyArg ("--" ++ flag ++ "=" ++ val)` with non-empty `flag` without `'='` returns `.attachedValue flag val` even when `val` starts with `"-"`) and `consumeValue_rejects_leading_dash` (when `rejectLeadingDash = true` and head arg starts with `"-"`, `consumeValue` returns `.error .leadingDashValue`). 4. **Remote selector exclusivity**: `validateRemoteSelector_no_conflict` (`remote = some r`, `allRemotes = true` -> `.error .mutuallyExclusive`); `validateRemoteSelector_rejects_wildcard` (`remote = some "*"` -> `.error _`); `validateRemoteSelector_rejects_empty` (`remote = some ""` -> `.error _`); `validateRemoteSelector_named_valid` (`validateRemoteSelector (some name) false = .ok (.named name) -> name ≠ "" ∧ name ≠ "*"`). |

---

## 3. Key Pitfalls and Edge Cases

- **Single hyphen `"-"`**: `"-"` alone (e.g., stdin marker in `cache put --entries-file -`) MUST classify as `.positional "-"`, NOT `.shortFlag ""`.
- **`--flag=` with empty value or `=` in value**: Splitting only on the **first** `'='` ensures `--opt=a=b` yields `.attachedValue "opt" "a=b"` and `--opt=-x` yields `.attachedValue "opt" "-x"`.
- **Lean 4.36.0 `String` API**: Avoid deprecated `String.trim` (use `String.trimAscii.toString` as in `TomlSubset.lean`) and operate cleanly on `List Char` (`s.toList`) when proving character-level properties so proofs stay concise and warning-free.
- **Concrete `#guard` sanity checks**: Verify `scanAll ["--output=json", "--", "--help", "-h"]`, `consumeValue` rejecting `"-x"` vs allowing `"val"`, and `validateRemoteSelector` across conflict, `"*"`, `""`, `none/false`, `none/true`, and `some "prod"/false`.

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root (read-only against `formal/.lake`):

1. `cd formal && lake env lean -DwarningAsError=true NokoSpec/Foundation/CliArgs.lean` -> exits `0` with zero warnings and zero errors.
2. `! grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Foundation/CliArgs.lean` -> exits `0` (zero matches).

### Completion Criteria

- [x] `formal/NokoSpec/Foundation/CliArgs.lean` implements scanner, `consumeValue`, `scanAll`, `validateRemoteSelector`, and all 4 required theorem groups + `#guard` checks
- [x] Passes `lake env lean -DwarningAsError=true` with zero warnings, zero `sorry`/`admit`, zero custom axioms
- [x] Progress Log below updated by the implementing worker

---

## 5. Progress Log

### Session: 2026-11-28 (Wave 1 Plan Creation)
**Tasks Completed**: Plan authored for Wave 1 fanout execution.

### Session: 2026-11-28 (CliArgs implementation)
**Tasks Completed**: Scanner, value consumption, selector validation, four theorem groups, and executable guards. The module compiled with warnings treated as errors; prohibited constructs were checked.
**Notes**: Formal review and Wave 2 hub wiring remain downstream.

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)

- **Blocker Resolved**: Wave 1 Step 6 worker blocked because `impl-plans/active/noko-plan-wave-1-dispatch.json` declared `workflowMode: "design-and-implement"` while Step 6's admission gate requires `workflowMode: "issue-resolution"`.
- **Authority & Workflow-Mode Decision**: Authoritative workflow mode is amended to `issue-resolution` for Step 6 execution of `w1-lean-cliargs` to resolve `noko-plan-wave-1`'s Lean 4 Foundation specification deliverable. The implementing worker is authorized to create `formal/NokoSpec/Foundation/CliArgs.lean`, run the plan's read-only Lean verification commands, and update this file's Progress Log.
- **Unchanged Scope & Guardrails**: No extra `writePaths` are required (`sharedPaths` remains empty). The D17/D21 constraint forbidding edits to `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `formal/NokoSpec/Common/*`, `formal/NokoSpec/Foundation.lean`, `formal/NokoSpec.lean`, and gated `p0-*.md` Rust plans remains strictly in force.

## Related Plans

- **Next**: `w1-lean-foundation-hub.md` (Wave 2)
- **Governs**: `p0-foundation-cron-cliargs.md`
