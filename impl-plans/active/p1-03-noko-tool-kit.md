# IMPL-01 Wave 2: crates/sdk/noko-tool-kit Implementation Plan

**Plan ID**: `p1-03-noko-tool-kit`
**Status**: In Progress (Wave 2 — Parallelizable with `p1-02-noko-acp`)
**Parent Umbrella**: `impl-plans/active/p1-gatewaykit-graphql.md`
**Depends On**: `p1-01-workspace-sdk-scaffold`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1–1.2, 3, 6, 7.2, 8.1); `design-docs/specs/dependencies.md` (§2.3); `design-docs/specs/decisions.md` (`D12`, `D14`, `D15`, `D19`, `D20`, `D21`); `formal/NokoSpec/Protocol/{GatewayKitTier,GatewayKitGqlBudget}.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/sdk/noko-tool-kit`, the Layer 1 shared SDK kit for loosely-coupled D20 official plugins and standalone `noko-*` CLIs: boxed-future `Runner` contract, `EnvMap`, `ProgressWriter`, D12-clean `KitError`, `Catalog` & `TypeRef` & `check_variable`, deterministic SDL export, bounded linear-time schema search (`validate_search_pattern` + `regex`), selection planner and document/argv builders, `Diagnostics`/`Envelope`/`ExecutionInput`/`ToolSdk`/`invoke`, and the custom bounded catalog-driven GraphQL subset lexer/parser/validator/runtime (no `async-graphql`).

`Cargo.toml` and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p1-01-workspace-sdk-scaffold`). This worker touches ONLY `crates/sdk/noko-tool-kit/{src,tests}` and its own progress log.

### Write Ownership

- **writePaths**: `crates/sdk/noko-tool-kit/src`, `crates/sdk/noko-tool-kit/tests`, `impl-plans/active/p1-03-noko-tool-kit.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/sdk/noko-tool-kit/Cargo.toml`, sibling crates, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT use `unsafe` (`unsafe_code = "forbid"`), `std::env::var*`/`vars*`/`set_var`, `#[async_trait]`, or `async-graphql`.
- Do NOT exceed 999 lines in any `.rs` file; keep `graphql/` cleanly split into focused submodules (`mod`, `lexer`, `parser`, `ast`, `validator`, `coerce`, `runtime`, `projection`).
- Do NOT use `"gateway"` anywhere in error prose, SDL headers, comments describing user output, or diagnostics (`D12`); use `"plugin"` terminology (`D20`).

---

## 2. Repository Patterns to Follow

- Dyn-compatible boxed-future async trait style: `crates/foundation/noko-clock/src/lib.rs:13-17` and `crates/foundation/noko-httpx/src/client.rs:31-37`.
- Typed `thiserror` error hierarchy: `crates/foundation/noko-httpx/src/error.rs:1-32`.
- Formal tier isolation & GraphQL budget contracts: `formal/NokoSpec/Protocol/GatewayKitTier.lean:5-139` and `formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean:5-300`.

---

## 3. Deliverables and Contracts

### Module Layout (Every `.rs` File Strictly `< 1000` Lines)

- `src/lib.rs`: public module exports and re-exports (`EnvMap`, `ProgressWriter`, `RunResult`, `Runner`, `KitError`, `Catalog`, `Operation`, `OperationKind`, `DefinitionKind`, `NamedType`, `NamedTypeKind`, `TypeRef`, `Selection`, `OperationRequest`, `BoundVariables`, `Diagnostics`, `Envelope`, `EnvelopeError`, `ExecutionInput`, `ToolSdk`, `invoke`, `parse_cli_output`, `graphql::*`).
- `src/runner.rs`:
  - `pub type EnvMap = std::collections::BTreeMap<String, String>;`
  - `pub struct RunResult { pub stdout: Vec<u8>, pub stderr: Vec<u8>, pub exit_code: i32 }`
  - `pub trait ProgressWriter: Send + Sync { fn write_progress(&self, message: &str); }`
  - Dyn-compatible boxed-future `Runner` trait:
    ```rust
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
  - Note: `noko-oauth` and `noko-google-auth` import `EnvMap`, `ProgressWriter`, `RunResult`, and `Runner` directly from `noko_tool_kit`; keep these exact names and signatures stable.
- `src/error.rs`: `KitError` (`thiserror`), `ResourceLimitKind` (`DocumentBytes`, `Tokens`, `Depth`, `Selections`, `RootFields`, `ContainerEntries`, `InputValueNodes`, `ResolverResultNodes`, `ConcurrentQueryResolvers`) with `max_value() -> usize`, D12-clean messages.
- `src/catalog.rs`: `OperationKind::{Query, Mutation, Command}`, `DefinitionKind` (sort order `0..=6`: `Query`, `Mutation`, `Command`, `Object`, `InputObject`, `Enumeration`, `Scalar`), `NamedType`, `NamedTypeKind::{Object { fields }, InputObject { input_fields }, Enumeration { values }, Scalar}`, `FieldDef`, `ArgDef`, `Operation`, `Catalog { provider, tier, operations, types }` (first-wins lookup, `validate() -> Vec<KitError>` in deterministic order: operations then types), `TypeRef::{Named(String), List(Box<TypeRef>), NonNull(Box<TypeRef>)}` (`parse`/`Display` rejecting `Foo!!` and newlines), `check_variable(value, ty, catalog)` (recursive finite-float check, `NonNull`, single-element `List` coercion, `Int`/`Float`/`Boolean`/`String`/`ID`/`JSON`/`Enumeration`/`InputObject`).
- `src/sdl.rs`: `Catalog::sdl()`, `Catalog::sdl_fragment()` — emits `Scalar`, `Enumeration`, `InputObject`, `Object` (each sorted by name), then `type Query`, `type Mutation`, `type Command` (catalog order); sanitizes non-`[A-Za-z0-9_]` chars to `_` and escapes `"""` before line splitting.
- `src/search.rs`: `validate_search_pattern(pattern: &str)` (O(n) single-pass admission gate: `<= 256` UTF-8 bytes, rejects backreferences `\0..\9`/`\k`/`\g`, extension groups `(?...)`, unmatched `]` or `)`, grouped alternation `|` inside `(...)`, counted `{`/`}`, unbounded `*`/`+`, quantified groups `(...)?`, `> 1` total `?`, incomplete trailing escape / unclosed group or class), compiles via `regex::Regex`, ranks `is_exact` DESC -> `kind.order()` ASC -> `name` ASC, optional transitive `include_referenced_types` (`referenced-by:<op>`, deduplicated, truncated by `limit`).
- `src/builders.rs`: `Selection::{Default, Fields(Vec<String>), Raw(String)}`, `MAX_DEFAULT_SELECTION_DEPTH = 3`, `OperationRequest`, `BoundVariables`, `bind_variables`, `build_document` (rejects `Command`, declares only supplied variables in catalog order with first-wins deduplication), `build_argv` (rejects `Query`/`Mutation`, splits command name on spaces, catalog-order flags, `true` -> `--flag`, `false`/`null` omitted, list repeats `--flag <elem>`, nested containers as compact sorted-key JSON).
- `src/envelope.rs`: `Diagnostics { http_status: Option<u16>, provider_error_code: Option<u32> }` (`100..=599` and `0..=99999`, else dropped; serialized under `"extensions"` only when non-empty), `EnvelopeError`, `Envelope`, `parse_cli_output(stdout: &str, exit_code: i32) -> Envelope` (two-shape A/B classifier preserving `exit_code`, `raw_output`, `data`, `request_id`; malformed/mixed/non-object always degrades to non-empty error `{ message: stdout }`), `ExecutionInput::{GraphQl { document, variables }, Command { argv }}`, dyn-compatible boxed-future `ToolSdk` trait, `invoke(sdk, cancel, req, env) -> Envelope` (builder failure returns exit-2 failure envelope with ZERO calls to `sdk.execute`).
- `src/graphql/{mod,ast,lexer,parser,validator,coerce,runtime,projection}.rs`:
  - Exact limit constants: `LIMIT_DOCUMENT_BYTES = 262_144`, `LIMIT_TOKENS = 20_000`, `LIMIT_DEPTH = 32`, `LIMIT_SELECTIONS = 1_000`, `LIMIT_ROOT_FIELDS = 64`, `LIMIT_CONTAINER_ENTRIES = 1_000`, `LIMIT_INPUT_VALUE_NODES = 10_000`, `LIMIT_RESOLVER_RESULT_NODES = 10_000`, `LIMIT_CONCURRENT_QUERY_RESOLVERS = 8`.
  - Lexer/parser: single `query` (including shorthand `{ ... }`) or `mutation`; rejects `subscription`, `fragment`/`...`, multiple operations, trailing tokens, `@` directives, `__schema`/`__type`/`__typename` introspection with `SYNTAX` errors; counts comments in `LIMIT_TOKENS`.
  - Validator (strict deterministic first-failure order from `design-aiagents-acp.md` §3.6): cumulative budget pass (`RESOURCE_LIMIT` with exact `ResourceLimitKind::max_value()`, AST `Variable` costs `0` to avoid double-counting, cumulative across AST args + var defaults + supplied JSON vars + materialized catalog defaults with depth cycle guard), duplicate variable/root alias/argument, root lookup (`UNKNOWN_FIELD`), `MULTIPLE_MUTATIONS`, nested field arguments (`INVALID_SELECTION`), sorted variable checks, per-root argument coercion (GraphQL enum literals; accept inline object literals for `JSON`/custom scalars), missing args, recursive selection checks.
  - `Runtime::new(full_catalog, authorized_catalog, resolvers)`: requires resolvers ONLY for operations in `authorized_catalog`; `printed_schema()` exposes ONLY `authorized_catalog`; authorization keyed strictly by `(OperationKind, OperationName)`; all-or-nothing pre-execution denial (`CAPABILITY_DENIED`, `data: null`, exit `1`, 0 resolvers invoked); mutation runs sequentially; query runs up to 8 concurrent resolvers via `tokio::sync::Semaphore` reassembled in exact document order; pre-projection result budget walks ALL nodes (including unselected keys) rejecting non-finite floats or over-limit payloads with `RESOLVER_SHAPE`; non-published resolver errors masked as `RESOLVER_ERROR` / `"resolver failed"`; exit code partition: invalid -> `2`, denied -> `1` (`data: null`), field/projection errors -> `1` (partial `data` with `null` at failed keys), clean -> `0`.
- `tests/`: unit, tier-isolation, resource-limit boundary, and `proptest` suites (`catalog_search_builders.rs`, `graphql_runtime.rs`, `tool_kit_proptest.rs`).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - **Kind-scoped authorization (`GatewayKitTier.lean`)**: authorizing `(Query, "foo")` MUST NEVER authorize `(Mutation, "foo")`; validating against `full_catalog` yields `CAPABILITY_DENIED` (exit `1`, 0 resolvers) for known unauthorized ops and `UNKNOWN_FIELD` (exit `2`) for unknown ops.
  - **Exact `ResourceLimitKind` max reporting**: never hardcode `10000` for non-input limits; every `RESOURCE_LIMIT` error must report its own `ResourceLimitKind::max_value()`.
  - **Cumulative input-node budget**: `GqlValue::Variable` counts as `0` in AST count so supplied JSON values are not double-counted, and materialized catalog defaults add monotonically to the same `10_000` budget.
  - **Unselected resolver payload budget**: check total node count (`<= 10_000`), depth (`<= 32`), container width (`<= 1_000`), and finite numbers over the ENTIRE resolver JSON result BEFORE projecting selected fields.
  - **Degraded envelope safety (`GatewayKitGqlBudget.lean`)**: mixed Shape A + Shape B markers (`ok` + `errors`), non-object JSON, non-bool `ok`, or empty object with no markers MUST produce non-empty `errors` while retaining `exit_code`, `raw_output`, `data`, and `request_id`.
- **Unit & integration test cases (input -> expected)**:
  - All verification matrix cases in `impl-plans/active/p1-gatewaykit-graphql.md`: kind-scoped denial with 0 resolver calls; `Runtime::new` succeeds with resolvers only for `authorized_catalog`; every one of the 9 limits tested at exact max (accepted) and max+1 (rejected or semaphore-queued for 8); cumulative AST + vars + materialized defaults over 10,000 rejected; hidden unselected oversized key / non-finite float -> `RESOLVER_SHAPE`; JSON scalar inline object literal accepted; duplicate catalog args deduplicated first-wins; mutation with 2 roots -> exit `2`; all 10 `validate_search_pattern` rejection rules + ranking + transitive referenced types; Shape A, Shape B, and malformed/mixed envelopes; `invoke` builder failure -> exit `2` + 0 `execute` calls; empty `EnvMap` execution.
- **Required `proptest` suites (generated-input invariants)**:
  - `TypeRef` format -> parse round-trip across arbitrary nested `Named`/`List`/`NonNull` trees (excluding double `NonNull`).
  - `validate_search_pattern`: strings `> 256` bytes or containing forbidden constructs (`*`, `+`, `{`, `}`, `(?`, `\1`, unclosed `[`/`(`) are always rejected; admitted patterns always compile under `regex::Regex`.
  - GraphQL document/defaults/result budgets: any generated input violating any of the 8 numeric caps fails with the exact matching `ResourceLimitKind` and `max_value()`.
  - Tier authorization: for generated `(full_catalog, authorized_catalog, root_fields)`, if any root is outside `authorized_catalog`, zero resolvers run and `exit_code == 1`, `data == None`.
  - `Diagnostics`: values inside `100..=599` / `0..=99999` are preserved and all out-of-range values are dropped.
  - `parse_cli_output`: for arbitrary malformed/non-object/mixed strings and arbitrary `exit_code`, `errors` is non-empty and `exit_code`/`raw_output` are preserved verbatim.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check -p noko-tool-kit --lib --locked` -> library compiles cleanly without dev-dep unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-tool-kit -- --check` -> formatting clean.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-tool-kit --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-tool-kit --locked` -> all unit, boundary, tier-isolation, and `proptest` suites execute and pass.

### Completion Criteria

- [ ] All 8 module groups (`runner`, `error`, `catalog`, `sdl`, `search`, `builders`, `envelope`, `graphql/*`) implemented under `crates/sdk/noko-tool-kit/src/`.
- [ ] Every `.rs` file is strictly `< 1000` lines; zero `unsafe`; zero `std::env::*`; zero `"gateway"` in user-facing prose (`D12`).
- [ ] All unit, boundary, tier-isolation, and `proptest` suites pass under locked `nextest`.
- [ ] All 4 verification commands above exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-28
- **Status**: Planned (Wave 2 child plan authored for `IMPL-01`).
- **Notes**: Ready for execution after `p1-01-workspace-sdk-scaffold`.

### Session: 2026-11-28 — implementation in progress
- **Status**: In progress. Initial module and test files were added; integration and complete behavioral coverage remain pending.
- **Verification**: All four scoped commands passed; locked nextest ran 43 tests. Complete logs are in `tmp/impl-01-p1-sdk-acp-kit-oauth/p1-03-noko-tool-kit/verify-{check,fmt,clippy,nextest}-07.log`.
- **Known gaps**: Generated budget properties do not yet cover every required cap. Result object serialization uses sorted JSON map keys rather than document order. Additional semantic review of nested JSON/custom-scalar variables and duplicate input-object fields remains necessary.
- **Notes**: Formal review and workflow finalization follow the implementation phase.
- **Ownership gap**: Preserving observable JSON object order with the existing `Envelope.data: Option<serde_json::Value>` API requires `serde_json/preserve_order`, which is not enabled in the frozen dependency configuration. The manifest and lockfile are outside this plan's write paths. A checkpoint amendment for those paths or an accepted ordered-response API decision is needed.
