# Wave 2 Child Plan: Phase 1 ACP Protocol & Tool SDK Kit Rust Implementation Plans

**Plan ID**: `wave2-plans-p1-acp-tool-kit`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§1, §2, §3, §6, §7.2, §8.1), `design-docs/specs/decisions.md` (D1-D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `impl-plans/active/p1-acp-protocol.md`
- `impl-plans/active/p1-gatewaykit-graphql.md`
- `impl-plans/active/wave2-plans-p1-acp-tool-kit.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Author two complete, execution-ready Phase 1 Rust implementation plans under `impl-plans/active/` for `noko` (Rust + GPUI port of `riela` & `vemna` under decisions D1-D21):

1. `impl-plans/active/p1-acp-protocol.md` — specifies `crates/noko-acp` (JSON-RPC 2.0 NDJSON wire layer, bounded `LineBuffer`, `Dialect`, transports, bidirectional `Conn`, v1 & v2 wire types, three-state `Patch<T>`, dual-stack `Server`, `Client`, `UpdateHub`, `V2TurnTracker`, `InProcess`).
2. `impl-plans/active/p1-gatewaykit-graphql.md` — specifies `crates/noko-tool-kit` (D20 shared kit crate for loosely-coupled official plugin crates and standalone `noko-*` CLIs: `Runner`, `EnvMap`, `Catalog`, dual-layer compile-time + runtime tier isolation, `TypeRef`, `check_variable`, SDL export, 10-rule linear-time schema search, `Selection` planner, document/argv builders, `ToolSdk`/`invoke`, bounded `Diagnostics`, two-shape `Envelope`, and catalog-driven GraphQL subset runtime with exact resource budgets).

These deliverables are **Rust implementation plans** (specs without function bodies) that remain in `impl-plans/active/` for future Rust coding phases.

## Explicit Non-Goals & Forbidden Paths

- **PLANNING PHASE ONLY**: Do NOT create or edit any Rust files under `src/` or `crates/`, and do NOT edit `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `impl-plans/README.md`, `formal/`, or `design-docs/specs/{architecture,command,decisions,design-aiagents-acp}.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT create or reference external Q&A files (`design-docs/user-qa/*`, `design-docs/qa/*`, `qa-index`).
- Do NOT write full Rust function bodies; pin only crate/module layouts, trait/type/error signatures, behavioral invariants, task dependencies, and test/verification matrices.
- **D12**: Zero occurrences of `"gateway"` in any user-facing CLI name, help text, SDL header, or error prose (allow only references to upstream `vemna` paths, the plan filename `p1-gatewaykit-graphql.md`, Lean module names `GatewayKitTier.lean`/`GatewayKitGqlBudget.lean`, and compatibility wire/env constants).
- **D20**: Use `"plugin"` terminology throughout (never `"addon"`).
- Write strictly in English without emojis or private email addresses.

## Reference Patterns to Imitate

- Plan structure and size target (<400 lines ideal, MAX 1,000 lines, MAX 8 modules, MAX 10 tasks per plan): `impl-plans/templates/plan-template.md`, `impl-plans/README.md`.
- Accepted authoritative design: `design-docs/specs/design-aiagents-acp.md` §1, §2, §3, §6, §7.2.
- Read-only upstream reference coverage (for 100% traceability and D21 defect remediation):
  - ACP: `/Users/taco/gits/tacogips/vemna/impl-plans/completed/p1-acp-{wire,types-v1,types-v2,server-client}.md` and `/Users/taco/gits/tacogips/vemna/internal/acp/{jsonrpc.go,linebuffer.go,conn_dispatch.go,router.go,patch.go,client.go,client_v2.go,turn.go,updatehub.go}`.
  - Tool SDK Kit & GraphQL: `/Users/taco/gits/tacogips/vemna/impl-plans/completed/p1-gatewaykit-{catalog,builders,graphql}.md` and `/Users/taco/gits/tacogips/vemna/internal/gatewaykit/{runner.go,catalog.go,gql_limits.go,gql_runtime.go,gql_coerce.go,searchpattern.go,envelope.go,sdk.go}`.

## Exact Deliverables & Required Plan Content

### 1. `impl-plans/active/p1-acp-protocol.md` (Target: 300-450 lines, <= 8 modules, <= 10 tasks)

Must specify `crates/noko-acp` with zero dependencies on `noko` core runtime internals:
- **Crate & Module Layout** (<= 8 modules): `wire` (`LineBuffer`, `Dialect`, `RequestId`, `AcpError`, `ErrorCode`, `WireMessage`, `parse_message`, canonical sorted-key encoding), `transport` (`Transport` trait, `StreamTransport`, `MemoryPipe`, `TransportDecorator`), `conn` (`Conn`, `Disposition`, `HandlerError`, `LineObserver`, inline request admission, `$/cancel_request` token signaling, idempotent shutdown), `patch` (`Patch<T>`, lenient v2 decoding, `apply_metadata`), `types::shared` (`Implementation`, `EnvVariable`, `SystemPrompt`, `ContentBlock`, `PermissionOption`, `PermissionOutcome`, `SessionConfigOption`, `SupportMarker`, open enums with `Other(String)`), `types::v1` & `types::v2` (strictly separate schema 1.35.0 and 2.0.0-beta.4 modules; all 6 v1 + 20 v2 `SessionUpdate` variants + `Other(Value)`; `V2StateUpdate.extra_fields`; `V2Terminal*` & `tool_call/cancel`), `server` (`NegotiationPhase`, `V1Agent`, `V2Agent`, `AgentConn`, `Server`, full versioned method dispatch & capability gate matrix from design §2.5), `client` (`Client`, `ClientHandler` with fail-closed `-32601` default, `negotiate()`, `UpdateHub`, `V2TurnTracker`, `V2MessageTextAccumulator`, `InProcess`).
- **Required Invariants & D21 Remediations**:
  - `LineBuffer` default `max_frame_bytes = 64 MiB` failing closed on overflow (remediating unbounded `vemna/internal/acp/linebuffer.go`).
  - `parse_message` exact 6-step precedence: `Int(1) != Str("1")`, `7.0` rejected, batch -> `-32600`, `method` + `id: null` -> `-32600` (never notification), unaddressed error -> `DropUnaddressedError` by default (preventing ping-pong storm), invalid params on valid ID preserves ID, malformed peer error synthesizes `-32603`.
  - `Conn` settled-outcome emission rule (`Ok` / typed `AcpError` verbatim / `Cancelled` -> `-32800` / `Internal` -> `-32603`) emitted at most once; `$/cancel_request` never overrides a settled outcome (preserving committed v2 `messageId`).
  - Complete §2.5 method matrix distinguishing v1 `session/close` (immediate `{}` without waiting) vs v2 `session/close` (drops held prompts `-32800`, waits for final updates + `idle(cancelled)`), v1 `session/set_model` pass-through vs `session/set_config_option` (`id`/`group` vs `configId`/`groupId`, v2 emits `config_option_update` only on change), `session/list` 50/page strict base64 `"offset:<n>"` cursor, v2 atomic `SubmitPrompt` vs cancellation race, tool-call status monotonicity (`pending < in_progress|paused < completed|failed|cancelled`) and end-of-turn settlement, and permission round-trip validation.
- **Lean 4 Traceability**: Map tasks/invariants to `formal/NokoSpec/Protocol/AcpWire.lean` and `formal/NokoSpec/Protocol/AcpStateMachine.lean`.
- **Verification & Test Matrix**: Explicit `input -> expected outcome` cases covering all v1 (14) + v2 (23) protocol test equivalents, wire framing overflow, unaddressed error drop, cancel-before-vs-after-insertion race, `Patch<T>` metadata delete frame, and `CARGO_TERM_QUIET=true` nextest commands.

### 2. `impl-plans/active/p1-gatewaykit-graphql.md` (Target: 300-450 lines, <= 8 modules, <= 10 tasks)

Must specify `crates/noko-tool-kit` as a minimal D20 shared kit crate (zero dependency on `noko` core runtime internals):
- **Crate & Module Layout** (<= 8 modules): `runner` (`RunResult`, `Runner` trait with `cancel: CancellationToken`, `env: &EnvMap`, pull-based `stdin: Option<&mut (dyn AsyncRead + Unpin + Send)>`, `EnvMap` composition-root isolation with zero `std::env` calls, `ProgressWriter`), `error` (`KitError` via `thiserror`, D12-clean prose with zero `"gateway"`), `catalog` (`Catalog`, `OperationKind`, `DefinitionKind` sort order `0..=6`, `NamedTypeKind`, `TypeRef`, built-in scalars, `Catalog::validate()` deterministic order, `check_variable`), `sdl` (`Catalog::sdl`, `sdl_fragment`, identifier sanitization & `"""` escaping), `search` (`validate_search_pattern` 256-byte + 10-rule O(n) admission gate + linear-time Rust `regex` crate, ranking `is_exact DESC -> kind.order() ASC -> name ASC`, `include_referenced_types` + `referenced-by:<op>`), `builders` (`Selection::{Default, Fields, Raw}`, `MAX_DEFAULT_SELECTION_DEPTH = 3`, `bind_variables`, `build_document`, `build_argv`), `envelope` (`Diagnostics` bounded `100..=599` & `0..=99999`, two-shape `Envelope` classifier Shape A/Shape B/degraded, `ToolSdk` trait with algebraic `ExecutionInput::{GraphQl | Command}`, `invoke` returning exit-2 failure envelope with 0 `execute` calls on builder error), `graphql` (lexer, parser, AST, validator, coercion, projection, `Runtime::new(full_catalog, authorized_catalog, resolvers)`).
- **Required Invariants & D21 Remediations**:
  - Dual-layer tier isolation: compile-time Cargo crate/feature separation (verified via `cargo metadata` dependency-edge tests) + runtime `(OperationKind, OperationName)` authorization where `Runtime::new` requires resolvers ONLY for `authorized_catalog` while validating against `full_catalog` (`CAPABILITY_DENIED` vs `UNKNOWN_FIELD`, all-or-nothing pre-execution gate: 0 resolvers invoked, `data: null`, exit `1`).
  - All 9 exact GraphQL resource limits (`262_144`, `20_000`, `32`, `1_000`, `64`, `1_000`, `10_000`, `10_000`, `8`), typed `ResourceLimitKind` reporting each limit's own exact maximum (fixing `vemna/internal/gatewaykit/gql_coerce.go:20-27`), inline object literals accepted for `JSON`/custom scalars, first-wins arg deduplication, cumulative `LIMIT_INPUT_VALUE_NODES` across AST args (vars = 0) + var defaults + supplied JSON vars + materialized catalog defaults, pre-projection `LIMIT_RESOLVER_RESULT_NODES` over unselected keys + finite-float check, `Semaphore(8)` query concurrency preserving document order, non-published error masking (`RESOLVER_ERROR` / `"resolver failed"`), and total exit-code partition (`0` clean / `1` denied or runtime error / `2` syntax/validation/budget).
  - D20 official plugin dual-execution contract (`noko-plugin.toml` subprocess actions receiving `NOKO_PLUGIN_*` via `EnvMap` AND standalone `noko-<tool>[-tier]` CLI).
- **Lean 4 Traceability**: Map tasks/invariants to `formal/NokoSpec/Protocol/GatewayKitTier.lean` and `formal/NokoSpec/Protocol/GatewayKitGqlBudget.lean`.
- **Verification & Test Matrix**: Explicit `input -> expected outcome` cases covering tier denial, kind-scoped `(Query, foo)` vs `(Mutation, foo)`, all 9 resource limits, `ResourceLimitKind` exact-maximum messages, search pattern rejections, Shape A/B/mixed envelope degradation, `ToolSdk::invoke` exit-2 short-circuit, and D12 prose scan.

## Pitfalls to Avoid

- Do NOT copy Go `interface{}` maps, `context.Context` plumbing, `swiftjson` quirks, or 750-line Swift regex emulation into the Rust plans (D15/D19).
- Do NOT require stub resolvers for unauthorized higher tiers in `Runtime::new` (D19).
- Do NOT use `"gateway"` in any proposed Rust error string, CLI help text, or SDL comment (D12).
- Keep both plans <= 1,000 lines (target 300-450 lines each) with <= 8 modules and <= 10 tasks per `impl-plans/README.md`, and keep every file single-responsibility with no extra unplanned files created outside `writePaths`.

## Edit Safety & Drift Protocol

- Read `design-docs/specs/design-aiagents-acp.md` (§1-§3, §6, §7.2) fresh before authoring.
- Modify ONLY the three declared `writePaths`; update only this plan's Progress Log after completing both deliverable plans.

## Tasks

### TASK-001: Author `impl-plans/active/p1-acp-protocol.md`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p1-acp-protocol.md`

### TASK-002: Author `impl-plans/active/p1-gatewaykit-graphql.md`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p1-gatewaykit-graphql.md`

## Completion Criteria

- [x] `impl-plans/active/p1-acp-protocol.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 modules, <= 10 tasks), covers 100% of design §2 + §6 + §7.2 (ACP), and contains no Rust function bodies.
- [x] `impl-plans/active/p1-gatewaykit-graphql.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 modules, <= 10 tasks), covers 100% of design §3 + §6 + §7.2 (Tool SDK Kit & GraphQL), and contains no Rust function bodies.
- [x] Both plans pass D12 (no user-facing `"gateway"`), D20 (`plugin` not `addon`), zero external Q&A file references, zero emojis, and zero private email addresses.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave2`:
```bash
wc -l impl-plans/active/p1-acp-protocol.md impl-plans/active/p1-gatewaykit-graphql.md
rg -n -i 'user-qa|qa-index|design-docs/qa|@tacogips\.me' impl-plans/active/p1-acp-protocol.md impl-plans/active/p1-gatewaykit-graphql.md; test $? -eq 1
rg -n 'AcpWire|AcpStateMachine|max_frame_bytes|DropUnaddressedError|session/set_model' impl-plans/active/p1-acp-protocol.md
rg -n 'GatewayKitTier|GatewayKitGqlBudget|ResourceLimitKind|262_144|ExecutionInput|noko-plugin\.toml' impl-plans/active/p1-gatewaykit-graphql.md
```
Expected evidence: both line counts <= 1000 (target 300-450); Q&A/private-email grep exits 1 (zero matches); anchor symbol greps exit 0 with matches for every listed invariant.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Plan specification created.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 and TASK-002 authored the ACP and Tool SDK Kit implementation plans with design contracts, formal traceability, task dependencies and verification matrices.
**Tasks In Progress**: Independent review and subsequent workflow finalization.
**Blockers**: None for plan authoring.
**Notes**: Production Rust implementation and downstream integration remain future work; the plans retain their own unchecked implementation criteria.

### Session: 2026-11-28 (Step 6 Author Self-Check)
**Tasks Completed**: Both plan deliverables refined with body-free public signatures and per-module status tracking.
**Notes**: Formal review and workflow finalization remain downstream.
