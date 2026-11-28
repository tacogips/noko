# Tool SDK Kit and GraphQL Implementation Plan

**Status**: Ready (Owner-Authorized for `IMPL-01`; executable child plans: `p1-01-workspace-sdk-scaffold`, `p1-03-noko-tool-kit`)
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§1.1, §3, §6, §7.2, §8.1), `design-docs/specs/decisions.md` (D1-D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

## Design Document Reference

**Source**: `design-docs/specs/design-aiagents-acp.md`

**Summary and scope**: Implement `crates/sdk/noko-tool-kit` for loosely coupled official plugins and standalone tools. Execution is delegated to Wave 1 `impl-plans/active/p1-01-workspace-sdk-scaffold.md` and Wave 2 `impl-plans/active/p1-03-noko-tool-kit.md`. All library environment values are supplied via `EnvMap`; only composition roots read process environment. Apply D12, D14, D15, D19, D20 and D21; no user-facing CLI, help, SDL, error or log prose uses the prohibited legacy term. Use plugin terminology, inherit workspace `unsafe_code = "forbid"`, and use dyn-compatible boxed-future async traits (`Pin<Box<dyn Future<...> + Send + '_>>`, no `async-trait`, no `async-graphql`).

## Modules

The crate `crates/sdk/noko-tool-kit` has eight top-level module groups and never depends on core runtime internals.

1. `runner.rs`: `RunResult`, `Runner`, `EnvMap`, `ProgressWriter`.
2. `error.rs`: typed `KitError` with D12-clean prose.
3. `catalog.rs`: `Catalog`, `OperationKind`, `DefinitionKind`, `NamedTypeKind`, `TypeRef`, `check_variable`.
4. `sdl.rs`: deterministic SDL and fragment generation.
5. `search.rs`: bounded `validate_search_pattern`, ranking and referenced types.
6. `builders.rs`: `Selection`, binding, document and argv builders.
7. `envelope.rs`: `Diagnostics`, `Envelope`, `ExecutionInput`, `ToolSdk`, `invoke`.
8. `graphql/`: lexer, parser, AST, validator, coercion, projection and `Runtime`.

```rust
pub type EnvMap = std::collections::BTreeMap<String, String>;
pub enum OperationKind { Query, Mutation, Command }
pub enum TypeRef { Named(String), List(Box<TypeRef>), NonNull(Box<TypeRef>) }
pub enum Selection { Default, Fields(Vec<String>), Raw(String) }
pub enum ExecutionInput {
    GraphQl { document: String, variables: std::collections::BTreeMap<String, serde_json::Value> },
    Command { argv: Vec<String> },
}
pub trait ToolSdk: Send + Sync {
    fn provider(&self) -> &str;
    fn tier(&self) -> &str;
    fn authorized_catalog(&self) -> &Catalog;
    fn execute<'a>(&'a self, cancel: CancellationToken, input: ExecutionInput, env: &'a EnvMap) -> Pin<Box<dyn Future<Output = Envelope> + Send + 'a>>;
}
```

### Public contract signatures

These body-free declarations fix the principal module boundaries; implementation supplies fields and lifetime bounds consistent with the behavioral contracts below.

```rust
pub enum DefinitionKind { Query, Mutation, Command, Object, InputObject, Enumeration, Scalar }
pub enum NamedTypeKind { Object, InputObject, Enumeration, Scalar }
pub struct NamedType { pub name: String, pub description: Option<String>, pub kind: NamedTypeKind }
pub struct Catalog { pub provider: String, pub tier: String, pub operations: Vec<Operation>, pub types: Vec<NamedType> }
pub struct Operation { /* operation schema */ }
pub enum KitError { /* typed errors described below */ }
pub struct Diagnostics { pub http_status: Option<u16>, pub provider_error_code: Option<u32> }
pub struct Envelope { /* data, errors, diagnostics, exit and raw output */ }
pub enum ResourceLimitKind { DocumentBytes, Tokens, Depth, Selections, RootFields, ContainerEntries, InputValueNodes, ResolverResultNodes, ConcurrentQueryResolvers }
pub struct Runtime { /* full and authorized catalogs and resolvers */ }
pub trait ProgressWriter: Send + Sync { fn write_progress(&self, message: &str); }
impl Catalog {
    pub fn validate(&self) -> Vec<KitError>;
    pub fn sdl(&self) -> String;
    pub fn sdl_fragment(&self) -> String;
}
impl Runtime {
    pub fn new(full_catalog: Catalog, authorized_catalog: Catalog, resolvers: ResolverMap) -> Result<Self, KitError>;
}
pub fn check_variable(value: &serde_json::Value, ty: &TypeRef, catalog: &Catalog) -> Result<(), KitError>;
pub fn validate_search_pattern(pattern: &str) -> Result<(), KitError>;
pub fn bind_variables(catalog: &Catalog, request: &OperationRequest) -> Result<BoundVariables, KitError>;
pub fn build_document(catalog: &Catalog, request: &OperationRequest) -> Result<String, KitError>;
pub fn build_argv(catalog: &Catalog, request: &OperationRequest) -> Result<Vec<String>, KitError>;
pub async fn invoke(sdk: &dyn ToolSdk, cancel: CancellationToken, request: OperationRequest, env: &EnvMap) -> Envelope;
```

`ResolverMap`, `OperationRequest`, and `BoundVariables` are typed module-owned interfaces; their fields must encode the catalog and execution contracts below. Each module requires its own unit tests and exports.

## Binding Behavioral Contracts

## 3. Subsystem 2: Tool SDK Kit & GraphQL Subset Runtime (`noko-tool-kit`)

### 3.1 `Runner` Execution Contract, `EnvMap`, and D20 Plugin Alignment

Under **D20**, official plugins are NOT linked into `noko` core runtime internals; `noko` invokes plugins as subprocesses through their declarative `noko-plugin.toml` actions (`herdr`-style). Inside each official plugin crate (`plugins/<name>` or `crates/plugins/<name>`), implementing `Runner` from `noko-tool-kit` provides one uniform, testable execution contract shared by the standalone CLI binary (`noko-<tool>[-tier]`), middleware wrappers (such as `noko-google-auth`'s `BootstrapMiddleware`), and hermetic test harnesses:

```rust
pub struct RunResult {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub exit_code: i32,
}

pub trait Runner: Send + Sync {
    fn run<'a>(
        &'a self,
        cancel: CancellationToken,
        args: &'a [String],
        env: &'a EnvMap,
        stdin: Option<&'a mut (dyn AsyncRead + Unpin + Send)>,
    ) -> Pin<Box<dyn Future<Output = RunResult> + Send + 'a>>;
}
```

- **Cancellation & Pull-Based Input**:
  - `cancel` provides cooperative shutdown across standalone CLI signal handlers, plugin subprocess invocations, middleware wrappers (including `noko-google-auth`'s `BootstrapMiddleware`, which propagates `cancel` into `gcloud` subprocesses, callback listeners, and the wrapped `next.run(...)`), and hermetic test harnesses.
  - `stdin: None` represents an absent/closed input stream (no upfront buffering required); `stdin: Some(reader)` permits incremental pull-based reading by commands that consume stdin while leaving commands that ignore stdin untouched.
- **Environment & Live Progress**: Runners MUST observe ONLY the supplied `&EnvMap` (which includes any `NOKO_PLUGIN_*` variables passed to the plugin subprocess when invoked via `noko-plugin.toml`, snapshotted once in `main.rs`). Interactive tools that display live output before completion (such as OAuth authorization URLs or interactive `gcloud`) accept an optional `ProgressWriter` at construction; text written live is never duplicated in buffered `stderr`.

### 3.2 Dual-Layer Tier Isolation (Compile-Time + Runtime)

Companion tools span both linear hierarchies (`reader < writer < admin`) and role-partitioned capability DAGs (e.g., `google-service`: `reader`, `writer`, `deleter`, `admin`, `auth`; `gmail`: `reader`, `sender`, `draft`, `threads`, `message-box`; `x`: disjoint `reader` and `writer`).

1. **Compile-Time Isolation (D19)**:
   - Each tool separates capability resolvers into tier-scoped crates or Cargo feature modules (`read`, `write`, `delete`, `admin`, `auth`, etc.).
   - Lower-tier binary crates depend ONLY on permitted capability crates/features in `Cargo.toml`. Write/admin/delete resolver code is absent from reader binaries at compile time. Workspace manifest tests verify forbidden crate edges never appear in `cargo metadata`.
2. **Runtime Capability Gate (`Runtime::new(full_catalog, authorized_catalog, resolvers)`)**:
   - `full_catalog` is used to parse and validate incoming GraphQL documents so unauthorized operations yield `CAPABILITY_DENIED` rather than `UNKNOWN_FIELD`.
   - `authorized_catalog` defines both `printed_schema()` (SDL discovery never leaks higher-tier operations) and the authorization set keyed strictly by **`(OperationKind, OperationName)`** (preventing a `query` named `foo` from authorizing a `mutation` named `foo`).
   - **D19 Improvement**: `Runtime::new` requires resolvers ONLY for operations present in `authorized_catalog` (never requiring stub resolvers for unauthorized higher tiers in reader binaries).
   - **All-or-Nothing Pre-Execution Gate**: After validation succeeds, every `ValidatedRootField` is checked against `authorized_catalog`. If ANY root field is unauthorized, **zero resolvers run**; execution returns `data: null`, exit code `1`, and one `CAPABILITY_DENIED` error per denied root field (`path: [responseKey]`, message `"root field '<name>' is not available to tier '<tier>'"`).

### 3.3 Catalog Schema, `TypeRef`, Validation, Typecheck, SDL, and Builders

- **Catalog Model**: `Catalog { provider, tier, operations: Vec<Operation>, types: Vec<NamedType> }`.
  - `OperationKind`: `Query | Mutation | Command`.
  - `DefinitionKind` (stable sort order `0..=6`): `Query`, `Mutation`, `Command`, `Object`, `InputObject`, `Enumeration`, `Scalar`.
  - `NamedType`: algebraic `NamedTypeKind::{Object { fields }, InputObject { input_fields }, Enumeration { values }, Scalar}` + `name` + `description: Option<String>`.
  - Built-in scalars (`ID`, `String`, `Int`, `Float`, `Boolean`, `JSON`) never require a catalog entry.
  - Duplicate lookups use first-wins semantics; `Catalog::validate()` reports all problems in deterministic order (operations, then types): duplicate names, unknown types, required argument with default, query/mutation without result type, empty object/enum, and result type yielding empty default selection.
- **`TypeRef`**: `Named(String) | List(Box<TypeRef>) | NonNull(Box<TypeRef>)`. Parses/formats GraphQL type notation (`[Foo!]!`), rejecting double non-null (`Foo!!`) and newlines.
- **Variable Type Check (`check_variable`)**: rejects non-finite floats recursively; `NonNull` rejects `null`; nullable accepts `null`; `List` checks array elements or coerces a single non-array value to a 1-element list; `Int` requires integer; `Float` accepts integer or finite float; `Enumeration` requires declared string value; `InputObject` rejects unknown keys, validates present keys, and requires all required fields without defaults.
- **SDL Export (`Catalog::sdl`, `sdl_fragment`)**: emits `Scalar`, `Enumeration`, `InputObject`, `Object` (each sorted by name), then `type Query`, `type Mutation`, `type Command` (catalog order). Sanitizes non-`[A-Za-z0-9_]` identifier chars to `_` and escapes `"""` before line splitting to prevent SDL injection.
- **Selection Planner (`Selection::{Default, Fields(Vec<String>), Raw(String)}`)**:
  - `Default`: walks object fields in catalog order up to `MAX_DEFAULT_SELECTION_DEPTH = 3`, skipping fields with required args and breaking type cycles; drops empty object subtrees.
  - `Fields`: merges dot paths in first-seen order; rejects empty segments, unknown fields, required-arg fields, or descent below a leaf; expands trailing object leaves with depth reset to `0` while keeping ancestor cycle set.
- **Document & Argv Builders**:
  - Shared `bind_variables`: checks unknown variable (sorted), missing required variable without catalog default (`null` counts as missing), then `check_variable` (catalog order).
  - `build_document`: rejects `Command` ops; declares only supplied variables (catalog order, first-wins deduplicated); emits `<kind> <UpperCamel(name)>(...) { ... }`.
  - `build_argv`: rejects `Query`/`Mutation` ops; splits command name on spaces; renders flags in catalog order (`true` -> `--flag`, `false`/`null` omitted, list repeats `--flag <elem>`, nested containers as compact sorted-key JSON).
- **Tool SDK Facade & Operation Invocation (`ToolSdk`, `invoke`)**:
  - Every companion tool exposes a `ToolSdk` facade: `provider() -> &str`, `tier() -> &str`, `authorized_catalog() -> &Catalog` (driving `printed_schema` / `schema_sdl` and `search_schema` so discovery never leaks unauthorized tiers), and `execute(cancel: CancellationToken, input: ExecutionInput, env: &EnvMap) -> Envelope`, where `ExecutionInput` is an algebraic enum `GraphQl { document: String, variables: BTreeMap<String, Value> } | Command { argv: Vec<String> }` (replacing Go's JSON-encoded argv string while preserving typed dispatch).
  - `invoke(sdk, cancel, req: OperationRequest, env) -> Envelope`: looks up `req.operation` in `sdk.authorized_catalog()`:
    - `OperationKind::Command` -> builds argv via `build_argv(req)` and calls `sdk.execute(cancel, ExecutionInput::Command { argv }, env)`.
    - `OperationKind::Query | Mutation` (or unknown op) -> builds document via `build_document(req)` and calls `sdk.execute(cancel, ExecutionInput::GraphQl { document, variables }, env)`.
    - **Builder Failure Envelope**: Any builder or variable-binding error (`UnknownOperation`, `UnknownVariable`, `MissingRequiredVariable`, `VariableTypeMismatch`, `InvalidSelectionPath`, `EmptySelection`, etc.) returns `Envelope::failure(err, 2)` immediately with **zero** calls to `sdk.execute(...)`.

### 3.4 Bounded Linear-Time Schema Search

- **Pre-Compilation Admission Gate (`validate_search_pattern`)**: O(n) single-pass check enforcing:
  1. Max length `256` UTF-8 bytes.
  2. Rejects backreferences (`\0..\9`, `\k`, `\g`), extension groups `(?...)`, unmatched `]` or `)`, grouped alternation `|` inside `(...)`, counted quantifiers `{`/`}`, unbounded quantifiers `*`/`+`, quantified groups `(...)?`, more than one `?` quantifier total, and incomplete trailing escape / unclosed group or class.
  - Guarantee: every admitted pattern is a set of top-level `|` alternatives with at most one optional `?` atom, guaranteeing linear-time matching with zero backtracking risk.
  - Admitted patterns compile via Rust's linear-time `regex` crate (dropping 750 lines of Swift `Regex` emulation under D15/D19).
- **Ranking & Referenced Types**: direct matches rank `is_exact` DESC -> `kind.order()` ASC -> `name` ASC. When `include_referenced_types` is enabled, appends non-builtin types referenced transitively through matched operation input objects plus result type and 1 level of result object fields (`referenced-by:<op>`), bypassing `options.kinds`, deduplicated against direct matches, then truncated by `limit`.

### 3.5 Bounded Diagnostics, Two-Shape Envelope, and D12-Clean Error Taxonomy

- **`Diagnostics`**: `http_status: Option<u16>` (strictly `100..=599`, else dropped) and `provider_error_code: Option<u32>` (strictly `0..=99999`, else dropped). Serialized under `"extensions"` only when non-empty; never holds raw provider prose or secrets.
- **Two-Shape `Envelope` Classifier (`parse_cli_output(stdout, exit_code)`)**:
  - Always preserves `exit_code` and `raw_output = stdout`, and extracts `data` (treating `null` as `None`) and `extensions.requestId` first even on degraded output.
  - **Shape B** (command tools): boolean `ok` present, `errors` absent/null -> parses `error` object (`message`, optional `code`, bounded `extensions`); `ok: false` without `error` -> `"unknown error"`; non-object `error` -> degrades to raw stdout.
  - **Shape A** (GraphQL tools): no `ok`, no `error`, and (`data` key present or non-null `errors`) -> parses `errors` array (`message`, `code` or `extensions.code`, stringified `path`, bounded `extensions`).
  - Invalid JSON, non-object JSON, null/non-bool `ok`, mixed Shape A + Shape B markers, non-array `errors`, or no markers -> degrades to single error `{ message: stdout }` (never silently reports an empty success).
- **Error Prose (D12)**: All `KitError` (`thiserror`) variants use D12-clean phrasing with no prohibited legacy term (e.g., `"operation '<name>' is a command operation and requires argv encoding"`).

### 3.6 GraphQL Subset Runtime & Exact Resource Limits

| Limit Constant | Value | Enforcement Stages |
|---|---|---|
| `LIMIT_DOCUMENT_BYTES` | `262_144` (256 KiB) | Parser entry (`SYNTAX` at 1:1) |
| `LIMIT_TOKENS` | `20_000` | Lexer (comments included; `SYNTAX`) |
| `LIMIT_DEPTH` | `32` | Parser (`SYNTAX`), Validator budget & default cycle check (`RESOURCE_LIMIT`), Result budget (`RESOLVER_SHAPE`) |
| `LIMIT_SELECTIONS` | `1_000` | Parser (`SYNTAX`), Validator budget (`RESOURCE_LIMIT`) |
| `LIMIT_ROOT_FIELDS` | `64` | Parser (`SYNTAX`), Validator budget (`RESOURCE_LIMIT`) |
| `LIMIT_CONTAINER_ENTRIES` | `1_000` | Parser (`SYNTAX`), Validator AST + JSON variables (`RESOURCE_LIMIT`), Result budget (`RESOLVER_SHAPE`) |
| `LIMIT_INPUT_VALUE_NODES` | `10_000` | Cumulative across AST args (variables excluded to avoid double-counting) + variable defaults + supplied JSON variables + materialized catalog defaults (`RESOURCE_LIMIT`) |
| `LIMIT_RESOLVER_RESULT_NODES` | `10_000` | Pre-projection walk over ENTIRE resolver JSON result including unselected keys (`RESOLVER_SHAPE`) |
| `LIMIT_CONCURRENT_QUERY_RESOLVERS` | `8` | `tokio::sync::Semaphore` during query execution |

- **Supported Subset**: Single `query` (including shorthand `{ ... }`) or `mutation`. Explicitly rejects `subscription`, `fragment`/`...`, multiple operations, trailing tokens, `@` directives, and `__schema`/`__type`/`__typename` introspection with fixed syntax errors.
- **Deterministic Validation Order** (first failure wins):
  1. Cumulative budget pass (`RESOURCE_LIMIT`, reporting each limit's own exact maximum via typed `ResourceLimitKind`, fixing `vemna`'s `gql_coerce.go` misreporting bug).
  2. Direct AST checks: `DUPLICATE_VARIABLE`, root `DUPLICATE_ALIAS`, `DUPLICATE_ARGUMENT`.
  3. Root lookup (`UNKNOWN_FIELD`).
  4. `MULTIPLE_MUTATIONS` if mutation selects `> 1` root field.
  5. Nested field arguments (`INVALID_SELECTION`).
  6. Variable checks (sorted deterministic order): `UNKNOWN_VARIABLE`, `UNUSED_VARIABLE`, `UNDECLARED_VARIABLE`, `MISSING_VARIABLE`, `VARIABLE_TYPE`.
  7. Per root field: `UNKNOWN_ARGUMENT`, variable/argument type compatibility, literal coercion (GraphQL-standard enum literal rule preserved; JSON/custom scalar object literals accepted), catalog default materialization with recursive cycle guard (`depth`) and cumulative `input_nodes` budget check, `MISSING_ARGUMENT`, missing result (`UNKNOWN_FIELD`), recursive selection check (`INVALID_SELECTION`, `DUPLICATE_ALIAS`).
- **Execution & Exit Code Partition**:
  - Parse/validation/budget error -> exit `2`, `data: null`, 1 error.
  - Capability denied -> exit `1`, `data: null`, `>= 1` `CAPABILITY_DENIED` errors, 0 resolvers invoked.
  - Mutation executes its single root field sequentially; query executes root fields with concurrency `<= 8` and reassembles results in exact document order.
  - Pre-projection budget walks ALL nodes (selected and unselected) and rejects non-finite floats or over-limit payloads with `RESOLVER_SHAPE`.
  - Non-published resolver errors are masked as `RESOLVER_ERROR` / `"resolver failed"` (no internal detail leak).
  - Exit `0` iff 0 errors; exit `1` if `>= 1` field/projection errors (partial data preserved with `null` at failed keys).

---

## Section 6 Remediation Traceability

Use explicit `EnvMap` and fail closed on canonical/legacy conflicts at the composition boundary; use Rust-native strict JSON and standard GraphQL scalar lexing. Replace upstream tier stub resolvers with Cargo isolation and authorized-only resolver completeness; replace the custom regex emulator with bounded admission and linear matching. Typed exact limit errors, JSON object literals, catalog argument deduplication and algebraic `ExecutionInput` fix the documented upstream defects. ACP, OAuth and agent-specific remediation rows belong to their respective plans.

Plugin subprocesses receive `NOKO_BIN_PATH`, `NOKO_SOCKET_PATH` or `NOKO_API_URL`, `NOKO_PLUGIN_ID`, `NOKO_PLUGIN_ROOT`, `NOKO_PLUGIN_CONFIG_DIR`, `NOKO_PLUGIN_STATE_DIR`, and `NOKO_PLUGIN_EVENT_JSON` through the supplied environment; the standalone CLI uses the same runner contract without a custom plugin RPC.

## Tasks

| Task | Deliverable and completion evidence | Depends on | Parallelizable |
|---|---|---|---|
| KIT-1 | Runner, environment, progress and errors; cancellation and isolation tests | None | Yes |
| KIT-2 | Catalog, type checking and SDL; deterministic validation and escaping tests | None | Yes |
| KIT-3 | Search and selection/document/argv builders; admission and binding tests | KIT-2 | No |
| KIT-4 | Diagnostics, envelopes and facade; malformed output and zero-execute tests | KIT-1, KIT-3 | No |
| KIT-5 | GraphQL lexer, parser, budgets and validation; boundary and ordering tests | KIT-2 | No |
| KIT-6 | Runtime authorization, result projection, concurrency and tier-edge tests | KIT-4, KIT-5 | No |


## Module Status

| Module | File path | Status | Tests |
|---|---|---|---|
| `runner.rs` | `crates/sdk/noko-tool-kit/src/runner.rs` | NOT_STARTED | Planned below |
| `error.rs` | `crates/sdk/noko-tool-kit/src/error.rs` | NOT_STARTED | Planned below |
| `catalog.rs` | `crates/sdk/noko-tool-kit/src/catalog.rs` | NOT_STARTED | Planned below + `proptest` |
| `sdl.rs` | `crates/sdk/noko-tool-kit/src/sdl.rs` | NOT_STARTED | Planned below |
| `search.rs` | `crates/sdk/noko-tool-kit/src/search.rs` | NOT_STARTED | Planned below + `proptest` |
| `builders.rs` | `crates/sdk/noko-tool-kit/src/builders.rs` | NOT_STARTED | Planned below |
| `envelope.rs` | `crates/sdk/noko-tool-kit/src/envelope.rs` | NOT_STARTED | Planned below + `proptest` |
| `graphql/` | `crates/sdk/noko-tool-kit/src/graphql/` | NOT_STARTED | Planned below + `proptest` |

## Dependencies

| Feature | Depends On | Status |
|---|---|---|
| noko-tool-kit | Rust workspace and consumer-side foundation interfaces | Future implementation |
| Integration | This crate and downstream composition root | Future implementation |

## Formal Traceability

#### 3. `formal/NokoSpec/Protocol/GatewayKitTier.lean`
- **Model**: `OpKind` (`query | mutation | command`), `OpKey := OpKind × String`, `CrateSpec` (dependency closure + `forbiddenCrates`), `Catalog`, `RuntimeConfig` (`fullCatalog`, `authorizedCatalog`, `resolvers`), `ExecOutcome`.
- **Required Theorems**:
  - `compile_time_isolation`: if a crate's transitive dependencies exclude all `forbiddenCrates`, no forbidden crate is reachable; linear-tier corollary (`reader` excludes `write`/`admin`, `writer` excludes `admin`).
  - `kind_scoped_authorization`: authorizing `(.query, name)` does not authorize `(.mutation, name)`.
  - `all_or_nothing_pre_exec_denial`: if any validated root field is unauthorized, `execute` returns `capabilityDenied` with `invoked = []`, `data = none`, `exitCode = 1`.
  - `no_unauthorized_execution`: every invoked root field is authorized in `authorizedCatalog`.
  - `authorized_resolver_completeness`: when `authorizedCatalog` has complete resolvers, no authorized execution hits `missingResolver` and unauthorized resolvers are never needed.
  - `schema_no_capability_leak`: `printedSchema` exposes only operations in `authorizedCatalog`.
  - `readonly_tier_forbids_mutations`: a read-only tier catalog contains zero mutations and zero destructive operations.

#### 4. `formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean`
- **Model**: Exact limit constants (`262144`, `20000`, `32`, `1000`, `64`, `1000`, `10000`, `10000`, `8`), `GqlValue`, `GqlSelection`, `JsonVal`, `checkDocumentBudget`, `checkMaterializedDefaultsBudget`, `checkResultBudget`, `checkDiagnostics`, `classifyEnvelope`, `runtimeExitCode`.
- **Required Theorems**:
  - `doc_bytes_and_tokens_capped`: accepted documents satisfy `bytes ≤ 262144` and `tokensWithComments ≤ 20000`.
  - `cumulative_input_nodes_bound_and_monotone`: `checkDocumentBudget` returns `n = astNodes + varNodes ≤ 10000` (with `GqlValue.variable` contributing `0`), and `checkMaterializedDefaultsBudget` returns `n' = n + defaultNodes ≤ 10000` with `n ≤ n'`.
  - `depth_selections_roots_containers_capped`: accepted documents satisfy `depth ≤ 32`, `selections ≤ 1000`, `rootFields ≤ 64`, `containerEntries ≤ 1000`.
  - `mutation_single_root`: a validated mutation has `rootFields.length = 1`.
  - `result_budget_counts_unselected_and_rejects_nonfinite`: `checkResultBudget` bounds total nodes (`≤ 10000`), depth (`≤ 32`), container width (`≤ 1000`), and finiteness across ALL members regardless of selection set.
  - `exit_code_partition_total`: parse/validation -> `2`, capability denied -> `1` (`data = none`), runtime field errors -> `1` (`data.isSome`), clean execution -> `0`.
  - `query_concurrency_capped`: active query resolvers `≤ min rootFields.length 8 ≤ 8` with document-order output preservation.
  - `diagnostics_bounds_sound`: accepted `httpStatus ∈ [100, 599]` and `providerErrorCode ∈ [0, 99999]`.
  - `envelope_never_drops_failure`: malformed/mixed/non-object CLI output always yields non-empty `errors` and preserves `exitCode`.

## Verification and Test Matrix

- `(Query, foo)` authorized and `(Mutation, foo)` denied -> `CAPABILITY_DENIED`, null data, zero resolver calls; unknown full-catalog field -> `UNKNOWN_FIELD`.
- Authorized catalog complete with no higher-tier resolvers -> runtime initializes; printed schema exposes only authorized operations; cargo metadata excludes forbidden resolver edges.
- For each of document bytes 262_144, tokens 20_000, depth 32, selections 1_000, roots 64, container entries 1_000, input nodes 10_000, result nodes 10_000 and concurrent resolvers 8: exact maximum accepted, maximum plus one rejected or queued as applicable; `ResourceLimitKind` reports its own exact maximum.
- AST arguments with variables -> variable reference costs zero; add supplied values, variable defaults and materialized catalog defaults cumulatively -> over-budget rejection before execution.
- Hidden unselected oversized member or non-finite float -> `RESOLVER_SHAPE`; query results retain document order with at most eight concurrent resolvers.
- JSON/custom scalar object literal -> accepted; duplicate catalog arguments -> first-wins deduplication; duplicate document arguments -> validation error; mutation with two roots -> exit 2.
- Search over 256 bytes, backreference, extension group, unmatched delimiter, grouped alternation, counted/unbounded quantifier, quantified group, second optional quantifier or incomplete escape -> reject; admitted exact match ranks first and transitive types deduplicate.
- Shape A, Shape B -> decoded; mixed markers, malformed JSON or non-object -> nonempty degraded error with original exit and output; diagnostic bounds drop out-of-range values.
- Invalid builder input -> exit 2 failure envelope and zero `execute` calls; command -> argv; query -> typed GraphQL input.
- CLI/help/SDL/error/log prose scan -> no prohibited legacy term; official `noko-plugin.toml` action receives `NOKO_PLUGIN_*` through `EnvMap`, standalone `noko-<tool>[-tier]` works with empty explicit environment.
- Property tests (`proptest` `=1.9.0`, mandatory per `design-aiagents-acp.md` §8.1): `TypeRef` format/parse round-trips, `validate_search_pattern` linear-time admission gate, GraphQL document/defaults/result budgets & exact `ResourceLimitKind` max reporting, kind-scoped all-or-nothing tier denial, `Diagnostics` bounds (`100..=599`, `0..=99999`), and `parse_cli_output` degraded-envelope non-empty-error invariant.

Run implementation checks from the workspace root (`--locked`): `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check -p noko-tool-kit --lib --locked`; `CARGO_TERM_QUIET=true cargo fmt -p noko-tool-kit -- --check`; `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-tool-kit --all-targets --locked -- -D warnings`; `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-tool-kit --locked`. Verify D12 user-facing strings, D20 plugin terminology, `noko-archtest`, and `< 1000` lines per `.rs` file.

## Completion Criteria

- [ ] Every module and task implemented under `crates/sdk/noko-tool-kit` via child plans `p1-01-workspace-sdk-scaffold` and `p1-03-noko-tool-kit`, with no dependency on core runtime internals.
- [ ] All design contracts, listed input-to-output cases, and `proptest` property suites pass under locked `nextest`.
- [ ] Formal models above traced to implementation tests; build, fmt, nextest, and clippy `-D warnings` pass.
- [ ] Naming, environment isolation, plugin boundary, `unsafe_code = "forbid"`, and `< 1000` line checks pass.

## Progress Log

### Session: 2026-11-28
**Tasks Completed**: Plan authored; implementation remains future work.
**Tasks In Progress**: None.
**Blockers**: None for planning.

## Related Plans

- **Depends On**: Wave 1 workspace capabilities through consumer-side interfaces.
- **Next**: Phase 2 AI Agents implementation plans; runtime integration is downstream.
