# Wave 2 Child Plan: Lean 4 Tool SDK Kit Tier Isolation & GraphQL Budget Specifications

**Plan ID**: `wave2-lean-gatewaykit`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§3, §6, §7.1, §7.2 items 3-4), `design-docs/specs/decisions.md` (D12, D17, D19, D20, D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `formal/NokoSpec/Protocol/GatewayKitTier.lean`
- `formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean`
- `impl-plans/active/wave2-lean-gatewaykit.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Implement and prove two substantive, warning-clean, sorry-free Lean 4.36.0 formal specification modules for `noko-tool-kit` under `formal/NokoSpec/Protocol/`:

1. `formal/NokoSpec/Protocol/GatewayKitTier.lean` (`namespace NokoSpec.Protocol.GatewayKitTier`) — compile-time Cargo crate/feature isolation (`CrateSpec`), `(OpKind, OpName)` kind-scoped authorization, all-or-nothing pre-execution denial (`CAPABILITY_DENIED`, 0 invoked resolvers, `data = none`, `exitCode = 1`), authorized-only resolver completeness (D19), zero schema capability leakage (`printedSchema`), and read-only tier mutation prohibition.
2. `formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean` (`namespace NokoSpec.Protocol.GatewayKitGqlBudget`) — exact GraphQL subset resource limits (`262144`, `20000`, `32`, `1000`, `64`, `1000`, `10000`, `10000`, `8`), typed `ResourceLimitKind` exact-maximum reporting (D21), cumulative input-node budget across AST args (variables = 0) + variables + materialized defaults, mutation single-root rule, pre-projection result budget over unselected keys + finite-float check, total exit-code partition (`0`/`1`/`2`), bounded query concurrency (`≤ 8`) with document-order preservation, bounded `Diagnostics` (`100..=599`, `0..=99999`), and fail-safe two-shape `Envelope` classification.

## Explicit Non-Goals & Forbidden Paths

- Do NOT edit `formal/NokoSpec/Protocol.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, or `formal/NokoSpec/Common/*.lean` (Wave 2 `wave2-lean-wiring` owns umbrella/root wiring).
- Do NOT invoke `lake build` in this Wave 1 parallel plan (use read-only `LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true` to check each file without mutating `formal/.lake/`).
- Import ONLY `NokoSpec.Common.*` (`AssocMap`, `ListLemmas`) — do NOT cross-import between `GatewayKitTier.lean` and `GatewayKitGqlBudget.lean` so both verify independently read-only before Wave 2 `lake build`.
- ZERO `sorry`, ZERO `admit`, ZERO custom `axiom` declarations, ZERO warnings under `-DwarningAsError=true`, ZERO emojis.
- **D20**: Use `"plugin"` terminology in doc comments (never `"addon"`).

## Reference Patterns to Imitate

- Pure Lean 4.36.0 style and helper reuse:
  - `formal/NokoSpec/Common/ListLemmas.lean` (`boundedFold`, `bounded_length`, `fold_invariant`)
  - `formal/NokoSpec/Common/AssocMap.lean` (`AssocMap.Map`, `lookup`)
  - `formal/NokoSpec/Common/GoogleTokenSource.lean`, `formal/NokoSpec/Common/WriteRetry.lean`
- Authoritative semantics: `design-docs/specs/design-aiagents-acp.md` §3.2-§3.6, §6, §7.2 (3)-(4).

## Exact File-Level Deliverables & Theorem Inventory

### 1. `formal/NokoSpec/Protocol/GatewayKitTier.lean` (`namespace NokoSpec.Protocol.GatewayKitTier`)
- **Imports**: `NokoSpec.Common.ListLemmas`.
- **Core Model**:
  - `OpKind` (`query | mutation | command`), `OpKey := OpKind × String`.
  - `CrateSpec` (`name : String`, `transitiveDeps : List String`, `forbiddenCrates : List String`) and `isIsolated (spec : CrateSpec) : Prop := ∀ c ∈ spec.forbiddenCrates, c ∉ spec.transitiveDeps` (plus linear-tier `Tier` `reader | writer | admin` corollary).
  - `Catalog` (`operations : List OpKey`, `isReadOnly : Bool`), `RuntimeConfig` (`fullCatalog : Catalog`, `authorizedCatalog : Catalog`, `resolvers : List OpKey`), `ExecOutcome` (`ok (invoked : List OpKey) (exitCode : Nat) | capabilityDenied (denied : List OpKey) (invoked : List OpKey) (data : Option String) (exitCode : Nat) | missingResolver (missing : OpKey)`).
  - `isAuthorized (cfg : RuntimeConfig) (op : OpKey) : Bool := op ∈ cfg.authorizedCatalog.operations` (via `BEq`).
  - `execute (cfg : RuntimeConfig) (rootFields : List OpKey) : ExecOutcome`: checks ALL `rootFields` against `authorizedCatalog` BEFORE invoking any resolver; if any is unauthorized returns `capabilityDenied denied [] none 1`; otherwise checks `resolvers` for each authorized root field and returns `ok rootFields 0` (or `missingResolver`).
  - `printedSchema (cfg : RuntimeConfig) : List OpKey := cfg.authorizedCatalog.operations`.
- **Required Substantive Theorems (exact names)**:
  1. `compile_time_isolation`: if `spec` excludes all `forbiddenCrates` from `transitiveDeps`, no forbidden crate is reachable; plus linear-tier corollary (`reader` excludes write/admin crates, `writer` excludes admin crate).
  2. `kind_scoped_authorization`: authorizing `(.query, name)` alone does NOT authorize `(.mutation, name)`.
  3. `all_or_nothing_pre_exec_denial`: if any `op ∈ rootFields` is not authorized in `cfg.authorizedCatalog`, `execute cfg rootFields` returns `capabilityDenied` with `invoked = []`, `data = none`, `exitCode = 1`.
  4. `no_unauthorized_execution`: whenever `execute cfg rootFields = .ok invoked _`, every `op ∈ invoked` is authorized in `cfg.authorizedCatalog`.
  5. `authorized_resolver_completeness`: when every `op ∈ cfg.authorizedCatalog.operations` has a resolver in `cfg.resolvers`, `execute cfg rootFields` NEVER returns `.missingResolver _` (even when `fullCatalog` contains unauthorized operations without resolvers).
  6. `schema_no_capability_leak`: every operation in `printedSchema cfg` belongs to `cfg.authorizedCatalog.operations`.
  7. `readonly_tier_forbids_mutations`: a well-formed read-only tier catalog contains zero `.mutation` operations (and zero destructive ops).

### 2. `formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean` (`namespace NokoSpec.Protocol.GatewayKitGqlBudget`)
- **Imports**: `NokoSpec.Common.ListLemmas`.
- **Core Model**:
  - Exact constants: `limitDocumentBytes := 262144`, `limitTokens := 20000`, `limitDepth := 32`, `limitSelections := 1000`, `limitRootFields := 64`, `limitContainerEntries := 1000`, `limitInputValueNodes := 10000`, `limitResolverResultNodes := 10000`, `limitConcurrentQueryResolvers := 8`.
  - `ResourceLimitKind` (`documentBytes | tokens | depth | selections | rootFields | containerEntries | inputValueNodes | resolverResultNodes`) with `ResourceLimitKind.maxValue : ResourceLimitKind → Nat` mapping each kind to its exact limit constant (remediating `vemna`'s `gql_coerce.go` misreporting).
  - `GqlValue` (`scalar | variable | list (xs : List GqlValue) | object (fields : List (String × GqlValue))`) with `astNodeCount` (`variable => 0`, `scalar => 1`, containers `1 + sum` of children) and `GqlSelection` / `GqlDocument` (`isMutation`, `bytes`, `tokensWithComments`, `depth`, `selections`, `rootFields`, `maxContainerEntries`, `astInputValues`, `suppliedVarValues`).
  - `JsonVal` (`null | bool | finiteNum | nonFiniteNum | str | arr (xs : List JsonVal) | obj (fields : List (String × JsonVal))`) with `nodeCount`, `depth`, `maxWidth`, `allFinite`.
  - `checkDocumentBudget`, `checkMaterializedDefaultsBudget`, `checkResultBudget`, `checkDiagnostics`, `classifyEnvelope`, `runtimeExitCode`, `activeQueryResolvers`.
- **Required Substantive Theorems (exact names)**:
  1. `doc_bytes_and_tokens_capped`: any document accepted by `checkDocumentBudget` satisfies `doc.bytes ≤ limitDocumentBytes ∧ doc.tokensWithComments ≤ limitTokens`.
  2. `cumulative_input_nodes_bound_and_monotone`: `checkDocumentBudget` returns `n = astNodes + varNodes ≤ limitInputValueNodes` (with `GqlValue.variable` contributing `0`), and `checkMaterializedDefaultsBudget n defaultNodes = .ok n'` satisfies `n' = n + defaultNodes ∧ n' ≤ limitInputValueNodes ∧ n ≤ n'`.
  3. `depth_selections_roots_containers_capped`: accepted documents satisfy `depth ≤ 32`, `selections ≤ 1000`, `rootFields.length ≤ 64`, `maxContainerEntries ≤ 1000`.
  4. `mutation_single_root`: a validated mutation has `rootFields.length = 1`.
  5. `result_budget_counts_unselected_and_rejects_nonfinite`: `checkResultBudget v = .ok ()` implies `v.nodeCount ≤ 10000 ∧ v.depth ≤ 32 ∧ v.maxWidth ≤ 1000 ∧ v.allFinite = true` across ALL keys regardless of selection set.
  6. `exit_code_partition_total`: parse/validation error -> `2`, capability denied -> `1` (`data = none`), runtime field errors -> `1` (`data.isSome`), clean execution -> `0`.
  7. `query_concurrency_capped`: `activeQueryResolvers n = min n limitConcurrentQueryResolvers ≤ 8` (and document-order mapping preserves list length/order).
  8. `diagnostics_bounds_sound`: `checkDiagnostics` keeps `httpStatus` iff `100 ≤ s ∧ s ≤ 599` and `providerErrorCode` iff `c ≤ 99999`.
  9. `envelope_never_drops_failure`: malformed, non-object, mixed Shape A+B, or markerless CLI output always yields non-empty `errors` (`errors.length > 0`) and preserves `exitCode`.

## Critical Pitfalls to Avoid

- Avoid mutually recursive `List` termination headaches in Lean 4 by writing structural helpers (`nodeCountList`, `allFiniteList`) or using `termination_by` cleanly with `sizeOf`.
- Ensure `ResourceLimitKind.maxValue` is proved to return the exact limit constant for every variant (e.g., `resource_limit_exact_max`).
- Watch `-DwarningAsError=true` on unused variables and `simp` warnings.

## Edit Safety & Drift Protocol

- Read `formal/NokoSpec/Common/ListLemmas.lean` fresh before writing.
- Modify ONLY the three declared `writePaths`; update only this plan's Progress Log after verification succeeds.

## Tasks

### TASK-001: Implement and Prove `formal/NokoSpec/Protocol/GatewayKitTier.lean`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `formal/NokoSpec/Protocol/GatewayKitTier.lean`

### TASK-002: Implement and Prove `formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean`

## Completion Criteria

- [x] `formal/NokoSpec/Protocol/GatewayKitTier.lean` proves all 7 required theorems with zero `sorry`/`admit`/`axiom`.
- [x] `formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean` proves all 9 required theorems with zero `sorry`/`admit`/`axiom`.
- [x] Both files pass `LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true` with exit code 0 and zero warnings.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave2`:
```bash
LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true formal/NokoSpec/Protocol/GatewayKitTier.lean
LEAN_PATH=formal/.lake/build/lib/lean lean -DwarningAsError=true formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean
! grep -rnE '\b(sorry|admit)\b|^\s*axiom\b' formal/NokoSpec/Protocol/GatewayKitTier.lean formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean
```
Expected evidence: all three commands exit 0 with zero warnings and zero placeholder matches.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Plan specification created.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 and TASK-002.
**Notes**: Implemented tier isolation, authorization and execution proofs and GraphQL budget, diagnostics and envelope proofs. Direct per-file Lean checks and the placeholder scan passed. Formal review and umbrella wiring remain downstream.
