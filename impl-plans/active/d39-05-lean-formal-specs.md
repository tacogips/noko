# Implementation Plan: D39-05 Lean 4 Formal Specifications, Proofs, and Oracle Wiring

- **Plan ID**: `d39-05-lean-formal-specs`
- **Status**: `Ready`
- **Wave**: `1`
- **Depends On**: `[]`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§7.1, §7.2, §7.3)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `formal/NokoSpec/Foundation/ConfigPaths.lean`
  - `formal/NokoSpec/Foundation.lean`
  - `formal/NokoSpec/Core/WorkflowRegistryDb.lean`
  - `formal/NokoSpec/Core/SessionStore.lean`
  - `formal/NokoSpec/Core.lean`
  - `formal/NokoSpec/Services/ContainerSelection.lean`
  - `formal/Oracle/Groups/Foundation/Codecs/ConfigPaths.lean`
  - `formal/Oracle/Groups/Foundation/Codecs.lean`
  - `formal/Oracle/Groups/Foundation/ConfigPaths.lean`
  - `formal/Oracle/Groups/Foundation/Eval.lean`
  - `formal/Oracle/Groups/Foundation/Registry.lean`
  - `formal/Oracle/Groups/Core/Codecs/WorkflowRegistryDb.lean`
  - `formal/Oracle/Groups/Core/Codecs/SessionStore.lean`
  - `formal/Oracle/Groups/Core/Codecs.lean`
  - `formal/Oracle/Groups/Core/WorkflowRegistryDb.lean`
  - `formal/Oracle/Groups/Core/SessionStore.lean`
  - `formal/Oracle/Groups/Core/Eval.lean`
  - `formal/Oracle/Groups/Core/Registry.lean`
  - `formal/Oracle/Groups/ServicesPlatform/Codecs/ContainerSelection.lean`
  - `formal/Oracle/Groups/ServicesPlatform/ContainerSelection.lean`
  - `formal/Oracle/Groups/ServicesPlatform/Eval.lean`
  - `formal/Oracle/Groups/ServicesPlatform/Registry.lean`
  - `formal/Oracle/Table.lean`
  - `formal/Oracle/Coverage.lean`
  - `formal/Oracle/Exclusions.lean`
  - `formal/Oracle.lean`
  - `formal/.lake`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `formal/.lake`

## 1. Intent & Repository Context

Author the sorry-free, warning-free Lean 4 formal specifications, proofs, and Oracle handlers under `formal/` for D39: (1) `NokoSpec.Foundation.ConfigPaths` (config-only path resolution and ad-hoc env non-interference), (2) `NokoSpec.Core.WorkflowRegistryDb` (concrete parsed JSON AST, compact serializer, joint `semanticValidWithPayloads`, `AdmittedRow` invariant, scoped package ownership isolation, caller project visibility, and atomic rejection), (3) `NokoSpec.Core.SessionStore` generation `15`, and (4) `NokoSpec.Services.ContainerSelection` config-sourced default container overrides.

## 2. Non-Goals & Forbidden Changes

- Do NOT use `sorry`, `admit`, custom axioms, `unsafe`, `implemented_by`, or `extern` anywhere under `formal/` (enforced by `Audit.lean` and `scripts/scan-sources.py`).
- Do NOT modify `crates/tooling/noko-formal-harness/` or `testdata/formal/` in this plan (harness adapters & vector snapshots are regenerated in `d39-06-formal-harness-vectors` once both Wave 1 Lean and Wave 1 Rust crates complete).
- Do NOT run `mise run formal:verify` in this Wave 1 plan: `formal/scripts/verify.sh` invokes Cargo (`noko-formal-harness`) and checks `testdata/formal/` manifest/registry snapshots owned by Wave 2 `d39-06-formal-harness-vectors`. This plan runs ONLY the Lean-only verification commands in §6, which write build outputs exclusively into `formal/.lake` with zero Cargo or `sccache` invocations.
- Do NOT alter `formal/Audit.lean` or weaken `formal/scripts/verify.sh` / `coverage.sh`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `formal/NokoSpec/Foundation/CliArgs.lean`, `formal/NokoSpec/Core/SessionStore.lean`, `formal/Oracle/Groups/Foundation/`, `formal/Oracle/Groups/Core/`.

1. `formal/NokoSpec/Foundation/ConfigPaths.lean` + import in `formal/NokoSpec/Foundation.lean`:
   - Types: `ConfigError`, `ConfigPathSource` (`.xdg | .home`), `ConfigLocation`, `DefaultContainerConfig`, `ConfigFile`, `ResolvedRuntimePaths`.
   - Executable functions: `isValidAbsPath (p : String) : Bool`, `resolveConfigPath (xdgConfigHome home : Option String) : Except ConfigError ConfigLocation`, `resolveRuntimePaths (home : String) (cfg : Option ConfigFile) : Except ConfigError ResolvedRuntimePaths` (with exact defaults from `design-config-db-workflows.md` §2.1/§2.3/§2.4: `database = <home>/.noko/nokoapp/sessions/runtime-message-log.sqlite`, `artifact_root = <home>/.noko/nokoapp/artifacts`, `event_root = <home>/.noko/nokoapp/events`, `web_auth_root = <home>/.noko/web-auth`).
   - Proved theorems (exact names from §7.1):
     1. `xdg_takes_precedence_over_home`
     2. `empty_or_none_xdg_uses_home`
     3. `relative_xdg_fails_closed`
     4. `missing_home_fails_closed`
     5. `relative_config_path_rejected`
     6. `adhoc_env_noninterference`
2. `formal/NokoSpec/Core/WorkflowRegistryDb.lean` + import in `formal/NokoSpec/Core.lean`:
   - Concrete JSON AST `JsonVal` (`null | bool | num | str | arr | obj`), executable `parseJson (raw : String) : Option JsonVal`, `renderCompact (v : JsonVal) : String`.
   - `WorkflowDoc`, `decodeWorkflow (v : JsonVal) : Option WorkflowDoc`, `semanticValidWithPayloads (doc : WorkflowDoc) (payloads : List (String × JsonVal)) : Bool` (enforcing workflow ID validity, non-empty steps, unique IDs, valid step->node refs, concrete node kinds, AND joint payload validation: every payload node exists in `doc.nodes`, payload is `.obj`, optional `"id"` matches nodeId, NO `"provider"` / `"providerProxy"` key, valid field schema).
   - `PackageScope` (`.user | .project`), `WorkflowOwner` (`.user | .package scope storeRoot pkg`), `WorkflowRow`, `WorkflowDb := List WorkflowRow`, `RegistryError`.
   - Executable functions: `validWorkflowId`, `isHex64`, `isCompactJson`, `admitWorkflow`, `ownerValid`, `isVisibleTo`, `registerUserWorkflow`, `updateUserWorkflow`, `deleteUserWorkflow`, `syncPackageInstall`, `syncPackageUpdate`, `syncPackageRemove`, `lookupActiveWorkflow`.
   - Proved theorems (exact names from §7.2):
     1. `renderCompact_preserves_and_compacts`
     2. `malformed_and_invalid_rejected_atomically`
     3. `mutations_preserve_admitted_row_invariant` (over joint `AdmittedRow r` binding BOTH `definitionJson` and `payloadsJson` through `parseJson`, `renderCompact`, `decodeWorkflow`, and `semanticValidWithPayloads`)
     4. `package_install_all_or_nothing`
     5. `package_scope_isolation`
     6. `project_visibility_enforced`
     7. `user_delete_cannot_delete_package_workflow`
3. `formal/NokoSpec/Core/SessionStore.lean`:
   - `def currentGeneration : Nat := 15`
   - `def registeredSources : List Nat := [2, 3, 9, 10, 11, 12, 13, 14]`
   - Extend `migratable_gens_complete` to include `hasCompletePath 15 currentGeneration registeredSources = true` (and verify `14` is in `registeredSources`).
4. `formal/NokoSpec/Services/ContainerSelection.lean`:
   - Align override input struct naming/doc comments to config-sourced `[sandbox.default_container]` (`ConfigOverrides` / keep wire field names `profile`, `runtime`, `image` clean and preserve all existing fail-closed theorems!).
5. `formal/Oracle/`:
   - Add `formal/Oracle/Groups/Foundation/{Codecs/ConfigPaths.lean,ConfigPaths.lean}` and wire them in `Foundation/{Codecs.lean,Eval.lean,Registry.lean}`.
   - Add `formal/Oracle/Groups/Core/{Codecs/WorkflowRegistryDb.lean,WorkflowRegistryDb.lean}` and wire them in `Core/{Codecs.lean,Eval.lean,Registry.lean}`, updating `Core/{Codecs/SessionStore.lean,SessionStore.lean}` for gen 15.
   - Update `ServicesPlatform/{Codecs/ContainerSelection.lean,ContainerSelection.lean,Eval.lean,Registry.lean}` if `ContainerSelection` struct/function signatures change.
   - Update `Oracle/Table.lean`, `Oracle/Coverage.lean`, `Oracle/Exclusions.lean` (pure model helpers only), and `Oracle.lean` so `bash scripts/coverage.sh all` reports ZERO missing modules or uncovered functions.

## 4. Key Pitfalls & What Not To Do

- Do NOT model `isCompactJson` with a naive whitespace check on raw strings: `"x"` would pass and `"{\"msg\":\"hello  world\"}"` would fail! It MUST parse via `parseJson` and compare `s == renderCompact v`.
- Do NOT make `parseJson` partial (Lean's `partial def` blocks theorem proving and fails `Audit.lean` or prevents structural induction!): write a total, fuel-bounded or well-founded recursive `parseJson` so `renderCompact_preserves_and_compacts` and `mutations_preserve_admitted_row_invariant` prove cleanly with zero `sorry` and zero `partial`.
- Do NOT forget `-DwarningAsError=true` (check `lakefile.toml` — unused variables or linter warnings fail the build).

## 5. Test Cases

- `lake build NokoSpec Oracle Oracle.Coverage noko-oracle` compiles with zero warnings and zero errors.
- `scripts/scan-sources.py` and `scripts/test-scan-sources.py` pass with zero `sorry`/`admit`.
- `bash scripts/coverage.sh all` reports zero `MISSING` modules or uncovered functions.
- `lake env lean Audit.lean` reports zero disallowed axioms, custom axioms, `implemented_by`, `unsafe`, or `extern`.

## 6. Verification Commands

(Lean-only verification — do NOT run `mise run formal:verify` here; full aggregate `mise run formal:verify` runs in Wave 2 `d39-06-formal-harness-vectors` once Rust crates and `testdata/formal/` vectors are updated.)

- `mise exec -- bash -c 'cd formal && lake build NokoSpec Oracle Oracle.Coverage noko-oracle'` — exit `0`, zero warnings (writes build outputs exclusively inside authorized `formal/.lake`).
- `mise exec -- bash -c 'cd formal && python3 scripts/scan-sources.py && python3 scripts/test-scan-sources.py && bash scripts/coverage.sh all && bash scripts/audit-fixture.sh && lake env lean Audit.lean'` — exit `0`, zero missing coverage, zero audit violations.

## 7. Completion Criteria

- [ ] `ConfigPaths.lean` (6 theorems) and `WorkflowRegistryDb.lean` (7 theorems) created, imported, and proved sorry-free.
- [ ] `SessionStore.lean` updated to generation `15` and `ContainerSelection.lean` aligned to config-sourced overrides.
- [ ] Oracle groups, table, and coverage updated with zero `MISSING` items and clean `Audit.lean`.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 1)

- **Blocker addressed**: `lake build` writes generated Lean build outputs to `formal/.lake`, which was absent from `writePaths` and `artifactRoots`.
- **Decision**: Authorized `formal/.lake` in both `writePaths` and `artifactRoots` for `d39-05-lean-formal-specs` (tracked as a bounded digest/count artifact manifest, never full-content source snapshots; disjoint from all sibling Wave 1 plans). Also explicitly pinned `web_auth_root = <home>/.noko/web-auth` in `ConfigPaths.lean` to match `design-config-db-workflows.md` (§2.1, §2.3, §2.4) and amended `d39-01-config-paths-core`.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Blocker addressed**: Worker interpreted `reviewContext.constraints` as requiring Wave 1 `d39-05-lean-formal-specs` to run `mise run formal:verify`, which invokes Cargo (`noko-formal-harness`) and writes outside `formal/.lake` (and would fail on Wave 2 `testdata/formal/` manifest/registry checks).
- **Decision**: Clarified explicitly in §2, §6, and `reviewContext.constraints` that `d39-05-lean-formal-specs` verifies ONLY with its two Lean-only commands (`lake build ...` and `scan-sources.py`/`test-scan-sources.py`/`coverage.sh all`/`audit-fixture.sh`/`lake env lean Audit.lean`), producing generated outputs exclusively inside `formal/.lake` with zero Cargo or `sccache` invocations. Full aggregate `mise run formal:verify` (with authorized `formal/.lake`, `target/d39-build/d39-06-formal-harness-vectors`, and `NOKO_SCCACHE=0`) is owned by Wave 2 `d39-06-formal-harness-vectors`.

## Progress Log

- 2026-12-12: Updated SessionStore to generation 15 and aligned container override type with configuration. ConfigPaths and WorkflowRegistryDb are partial; Oracle wiring, proofs and final verification remain pending. The first prescribed build could not select Lean because Homebrew elan precedes the mise-managed toolchain on PATH.

- Current partial models: ConfigPaths rejects all configured catalog URLs and lacks full oracle wiring; WorkflowRegistryDb lacks a total JSON parser, admission, complete mutations, the required proofs, and oracle wiring. The first build with corrected PATH observed a moving tree and failed when the newly imported ConfigPaths object had not been scheduled; a stable-tree rerun is required.

- Stable Lean build passed after updating generation 15 oracle examples. Scanner regression tests passed (4 tests); coverage failed with two missing ConfigPaths functions (resolveConfigPath and resolveRuntimePaths), so the chained fixture and Audit.lean commands did not run. Complete the registry model and oracle wiring, then rerun both required commands.

- Continuation 1: imported the partial registry model and added Oracle ID/digest validators; added ConfigPaths location/runtime Oracle codecs and cases, URL validation, stronger invalid-home proof, registry shape and conservative payload checks, ownership validation, and user-delete proof. Full JSON parser/serializer, exact payload semantics, registry admission/mutations and required proofs remain open; IPv4-embedded IPv6 URL parity remains open. Verification must be rerun against these changes.

- Continuation 1 verification: Lake build passed (1130 jobs); scanner tests passed (4). Coverage reports 14 missing registry declarations now that the model is imported; the chained audit fixture and Audit.lean did not execute. Registry completion and coverage remain required.

- Continuation 2: added fuel-bounded JSON parsing, terminating compact rendering, a shape decoder and conservative admission; expanded registry Oracle examples and IPv4-embedded IPv6 URL handling. JSON number canonicalization, duplicate-key parity, full workflow/payload validation, remaining DB mutations and required round-trip/invariant proofs remain incomplete. Required aggregate verification is pending.

- Continuation 2 verification: final Lake build passed; scanner tests passed (4), and Oracle coverage failed with 9 missing declarations (five registry functions and four compiler-generated JsonVal recursion helpers). Audit fixture and Audit.lean were not reached. Required registry semantics, mutations, proofs, and final verification remain open.
