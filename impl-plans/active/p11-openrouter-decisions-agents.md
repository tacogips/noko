# OpenRouter Decisions and Agent Backends Implementation Plan

**Status**: In Progress
**Design Reference**: [D33–D35](../../design-docs/specs/decisions.md#binding-owner-decisions), [agent backends](../../design-docs/specs/design-aiagents-acp.md#2026-12-03-opencode-acp-and-pi-rpc-owner-decisions)
**Created**: 2026-12-03  
**Last Updated**: 2026-12-05

## Scope and constraints

Implement OpenRouter Decisions and Extractions, OpenCode ACP, pi RPC, formal verification, parity and opt-in live evidence. The detailed contract and slice specifications are in `target/IMPL-07/evidence/P11-OPENROUTER-DESIGN/decisions-api-contract.md` and `design.json`; architect ratification is `target/IMPL-07/p7-decisions.md#d-p11-or-ratify-2026-12-03-architect`. Ratification supersedes conflicting design JSON: retire the legacy provider and retarget its CLI; extend AgentDriverPolicy; live slices require P11-OR-KEY-READY. Confirm choice and score minimums and whole-string asset references in the first live run, updating validator and Lean together if needed. No third-party crates; library code does not read `std::env`; files stay below 1,000 lines. Credentials are injected by `kinko exec`, never saved or logged. External calls are opt-in only; default tests use synthetic fixtures.

The explicit instruction to list every P11-OR slice in this plan, together with D-P11-OR-RATIFY, requires 14 slices despite the usual 10-task limit.

## Status

| Slice | Status | Evidence |
| --- | --- | --- |
| P11-OR-DOCS | Completed | `target/IMPL-07/evidence/P11-OR-DOCS/` |
| P11-OR-DEC-CORE | Completed | `target/IMPL-07/evidence/P11-OR-DEC-CORE/` |
| P11-OR-EXTRACT | Completed | `target/IMPL-07/evidence/P11-OR-EXTRACT/` |
| P11-OR-CLI | Completed | `target/IMPL-07/evidence/P11-OR-CLI/` |
| P11-OR-CATALOG-WF | In Progress | `target/IMPL-07/evidence/P11-OR-CATALOG-WF/` |
| P11-OR-OPENCODE | In Progress | `target/IMPL-07/evidence/P11-OR-OPENCODE/` |
| P11-OR-PI | In Progress | `target/IMPL-07/evidence/P11-OR-PI/` |
| P11-OR-LIVE-DEC | In Progress | `target/IMPL-07/evidence/P11-OR-LIVE-DEC/` |
| P11-OR-OPENCODE-LIVE | In Progress | `target/IMPL-07/evidence/P11-OR-OPENCODE-LIVE/` |
| P11-OR-PI-LIVE | In Progress | `target/IMPL-07/evidence/P11-OR-PI-LIVE/` |
| P11-OR-LEAN-MODELS | In Progress | `target/IMPL-07/evidence/P11-OR-LEAN-MODELS/` |
| P11-OR-LEAN-REG | Blocked | `target/IMPL-07/evidence/P11-OR-LEAN-REG/` |
| P11-OR-PARITY | In Progress | `target/IMPL-07/evidence/P11-OR-PARITY/` |
| P11-OR-CLOSE | In Progress | `target/IMPL-07/evidence/P11-OR-CLOSE/` |

## Dependencies

| Slice | Depends on |
| --- | --- |
| P11-OR-DOCS | None |
| P11-OR-DEC-CORE | P11-OR-DOCS |
| P11-OR-EXTRACT | P11-OR-DEC-CORE |
| P11-OR-CLI | P11-OR-EXTRACT |
| P11-OR-CATALOG-WF | P11-OR-DEC-CORE |
| P11-OR-OPENCODE | P11-OR-CLI, P11-OR-CATALOG-WF |
| P11-OR-PI | P11-OR-OPENCODE |
| P11-OR-LIVE-DEC | P11-OR-CLI, P11-OR-CATALOG-WF; P11-OR-KEY-READY for live execution |
| P11-OR-OPENCODE-LIVE | P11-OR-OPENCODE, P11-OR-LIVE-DEC; P11-OR-KEY-READY for live execution |
| P11-OR-PI-LIVE | P11-OR-PI, P11-OR-OPENCODE-LIVE; P11-OR-KEY-READY for live execution |
| P11-OR-LEAN-MODELS | P11-OR-DOCS |
| P11-OR-LEAN-REG | P11-OR-LEAN-MODELS, P11-OR-EXTRACT, P11-OR-PI, P9-PLUGLEAN-CLOSE |
| P11-OR-PARITY | P11-OR-CATALOG-WF, P11-OR-PI |
| P11-OR-CLOSE | P11-OR-LIVE-DEC, P11-OR-PI-LIVE, P11-OR-PARITY, P11-OR-LEAN-REG |


## Slice status and dependencies

### P11-OR-DOCS: Decisions, design and implementation-plan updates for OpenRouter Decisions, OpenCode ACP and pi RPC

**Status**: Completed  
**Dependencies**: None  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Record D33–D35, the agent design update and this plan.

Paths: `design-docs/specs/decisions.md`, `design-docs/specs/design-aiagents-acp.md`, `impl-plans/active/p11-openrouter-decisions-agents.md`, `impl-plans/README.md`.

**Completion criteria**:

- [x] D33–D35 render in the owner decisions table and describe the chosen providers and launch policies.
- [x] The agent design records the scope reversal and this plan is indexed.
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-DOCS/`.

### P11-OR-DEC-CORE: OpenRouter Decisions typed request builder, validator, HTTP client, decoder and error mapping

**Status**: Completed  
**Dependencies**: P11-OR-DOCS  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Expose validate_request taking a DecisionsRequest and returning ModelFamily or RequestViolation; validate_answers taking questions and a DecisionsResult and returning a validation result; retry_class taking a status and returning RetryClass; and async evaluate taking request, ClientConfig, transport, clock and cancellation token and returning DecisionsResult or DecisionsError. Implement typed wire data, bounded validation, refusal and retry handling with loopback fixtures.

Paths: `crates/ai-agents/noko-ai-agents/src/utilities/mod.rs`, `crates/ai-agents/noko-ai-agents/src/utilities/openrouter_decisions/mod.rs`, `crates/ai-agents/noko-ai-agents/src/utilities/openrouter_decisions/types.rs`, `crates/ai-agents/noko-ai-agents/src/utilities/openrouter_decisions/validate.rs`, `crates/ai-agents/noko-ai-agents/src/utilities/openrouter_decisions/response.rs`, `crates/ai-agents/noko-ai-agents/src/utilities/openrouter_decisions/error.rs`, `crates/ai-agents/noko-ai-agents/src/utilities/openrouter_decisions/client.rs`, `crates/ai-agents/noko-ai-agents/tests/openrouter_decisions_validate.rs`, `crates/ai-agents/noko-ai-agents/tests/openrouter_decisions_wire.rs`, `crates/ai-agents/noko-ai-agents/tests/openrouter_decisions_errors.rs`, `testdata/openrouter-decisions/MANIFEST.toml`, `testdata/openrouter-decisions/seed/`.

**Completion criteria**:

- [x] Validation and wire tests cover request and answer boundaries and fail closed on refusals.
- [x] Error tests permit retries only for 429, 500, 502, 503, 524 and 529, with bounded backoff.
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-DEC-CORE/`.

### P11-OR-EXTRACT: OpenRouter Extractions (locate) route for Perplexity v1.3 with span validation

**Status**: Completed  
**Dependencies**: P11-OR-DEC-CORE  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Expose validate_extraction taking ExtractionRequest and returning a validation result, validate_spans taking state and ExtractionResult, and async extract taking request, client config, transport, clock and cancellation token. Validate Unicode code-point spans and exact answer keys.

Paths: `crates/ai-agents/noko-ai-agents/src/utilities/openrouter_decisions/mod.rs`, `crates/ai-agents/noko-ai-agents/src/utilities/openrouter_decisions/extractions.rs`, `crates/ai-agents/noko-ai-agents/tests/openrouter_extractions_wire.rs`, `testdata/openrouter-decisions/seed/extraction.json`, `testdata/openrouter-decisions/seed/extraction_bad_span.json`, `testdata/openrouter-decisions/MANIFEST.toml`.

**Completion criteria**:

- [x] Wire tests cover extraction requests and exact answer keys.
- [x] Span validation accepts valid Unicode code-point offsets and rejects invalid spans.
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-EXTRACT/`.

### P11-OR-CLI: noko CLI exposure of OpenRouter decisions and extractions mirroring TypeSafe

**Status**: Completed  
**Dependencies**: P11-OR-EXTRACT  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Route provider openrouter to Decisions or Extractions; read bounded stdin and the credential from the host EnvMap, with loopback-only test HTTP and stable exit codes. Retarget the legacy decisions CLI and retire its obsolete provider as ratified.

Paths: `crates/ai-agents/noko-ai-agents/src/cli/commands.rs`, `crates/ai-agents/noko-ai-agents/src/cli/mod.rs`, `crates/ai-agents/noko-ai-agents/src/cli/openrouter_decisions.rs`, `crates/ai-agents/noko-ai-agents/tests/openrouter_decisions_cli.rs`, `crates/ai-agents/noko-ai-agents/src/utilities/decisions/`.

**Completion criteria**:

- [x] CLI tests exercise both routes, bounded input and stable failure exit codes.
- [x] The legacy decisions CLI targets the new provider and the obsolete provider is retired.
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-CLI/`.

### P11-OR-CATALOG-WF: Catalog engine, host grant and workflow typed-decision node provider selection

**Status**: In Progress  
**Dependencies**: P11-OR-DEC-CORE  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add DecisionEngine::OpenRouterDecisions, catalog models and OpenRouterDecisionsGrant with an evaluate method accepting authored input and returning typed output; select the provider and model through the existing typed-decision workflow binding and host-owned grants.

Paths: `crates/services/noko-modelcatalog/src/backend.rs`, `crates/services/noko-modelcatalog/src/manifest.rs`, `crates/services/noko-modelcatalog/src/instance.rs`, `crates/services/noko-modelcatalog/tests/instance_validation.rs`, `crates/services/noko-server/src/builtin_execution.rs`, `crates/services/noko-server/src/builtin_execution/typesafe_binding.rs`, `crates/services/noko-server/src/builtin_execution/openrouter_decisions_binding.rs`, `crates/services/noko-server/src/builtin_execution/compose.rs`, `crates/services/noko-server/tests/p11_openrouter_decisions_workflow.rs`, `crates/services/noko-plugin/src/catalog/data.rs`, `crates/services/noko-plugin/tests/catalog_resolution_contract.rs`, `src/composition/grants.rs`, `src/composition/execution/host.rs`, `src/composition/execution/build.rs`, `src/composition/execution_factory.rs`, `tests/cli_serve.rs`.

**Completion criteria**:

- [ ] Catalog and workflow tests select the requested engine and model using host grants.
- [x] Publish typed-decision input schema and catalog validation, and document the service selector and forwarded routing object.
- [x] Assert the decoded workflow answer and synthetic authorization header in the success case.
- [x] Verify the repaired catalog and workflow tests, strict clippy, and package formatting; see `target/IMPL-07/evidence/P11-OR-CLOSE/` for results.
- [ ] Unauthorized models or missing grants fail closed.
- [ ] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-CATALOG-WF/`.

### P11-OR-OPENCODE: OpenCode ACP backend alongside Cursor and Kiro

**Status**: In Progress  
**Dependencies**: P11-OR-CLI, P11-OR-CATALOG-WF  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add Vendor::OpenCodeAcp and AcpBackend::OpenCode; provide verified launcher, model and permission admission, cancellation and synthetic tests across dispatch, catalog, workflow, app, adapter and server. Probe installed configuration offline first.

Paths: `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`, `crates/ai-agents/noko-ai-agents/src/driver/acp_external/mod.rs`, `crates/ai-agents/noko-ai-agents/src/driver/acp_external/opencode.rs`, `crates/ai-agents/noko-ai-agents/src/driver/dispatch/mod.rs`, `crates/ai-agents/noko-ai-agents/src/cli/mod.rs`, `crates/ai-agents/noko-ai-agents/src/cli/client.rs`, `crates/ai-agents/noko-ai-agents/tests/acp_external.rs`, `crates/ai-agents/noko-ai-agents/tests/acp_external/opencode_acp.rs`, `crates/ai-agents/noko-ai-agents/tests/core_contracts.rs`, `crates/services/noko-modelcatalog/src/backend.rs`, `crates/services/noko-modelcatalog/src/manifest.rs`, `crates/services/noko-modelcatalog/src/instance.rs`, `crates/core/noko-workflow/src/instance.rs`, `crates/core/noko-workflow/src/model/backend_policy.rs`, `crates/core/noko-workflow/src/validate/payload_semantics.rs`, `crates/app/noko-app-core/src/vendor_select.rs`, `crates/app/noko-app-core/tests/vendor_profiles.rs`, `crates/services/noko-adapter/src/agent_routes.rs`, `crates/services/noko-adapter/src/agent.rs`, `crates/services/noko-adapter/tests/agent_routes.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker/config.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker/transport.rs`, `crates/services/noko-server/tests/p7_sdk_grants.rs`, `src/composition/grants.rs`.

**Completion criteria**:

- [ ] Synthetic ACP tests cover verified launcher, catalog model admission and permissions.
- [ ] Cancellation is propagated and live credentials are confined to the live child.
- [ ] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-OPENCODE/`.

### P11-OR-PI: First-party pi --mode rpc driver alongside Cursor, Kiro and OpenCode

**Status**: In Progress  
**Dependencies**: P11-OR-OPENCODE  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add Vendor::PiRpc and a first-party RPC driver with bounded LF JSONL framing, correlated commands, session lifecycle, model grant and launch-time tool policy; expose a pure policy admit function and test against a synthetic process.

Paths: `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`, `crates/ai-agents/noko-ai-agents/src/driver/mod.rs`, `crates/ai-agents/noko-ai-agents/src/driver/pi_rpc/mod.rs`, `crates/ai-agents/noko-ai-agents/src/driver/pi_rpc/wire.rs`, `crates/ai-agents/noko-ai-agents/src/driver/pi_rpc/session.rs`, `crates/ai-agents/noko-ai-agents/src/driver/pi_rpc/policy.rs`, `crates/ai-agents/noko-ai-agents/src/driver/dispatch/mod.rs`, `crates/ai-agents/noko-ai-agents/src/cli/mod.rs`, `crates/ai-agents/noko-ai-agents/src/cli/client.rs`, `crates/ai-agents/noko-ai-agents/tests/pi_rpc.rs`, `crates/ai-agents/noko-ai-agents/tests/pi_rpc/synthetic_pi.rs`, `crates/ai-agents/noko-ai-agents/tests/core_contracts.rs`, `crates/services/noko-modelcatalog/src/backend.rs`, `crates/services/noko-modelcatalog/src/manifest.rs`, `crates/services/noko-modelcatalog/src/instance.rs`, `crates/core/noko-workflow/src/instance.rs`, `crates/core/noko-workflow/src/model/backend_policy.rs`, `crates/core/noko-workflow/src/validate/payload_semantics.rs`, `crates/app/noko-app-core/src/vendor_select.rs`, `crates/app/noko-app-core/tests/vendor_profiles.rs`, `crates/services/noko-adapter/src/agent_routes.rs`, `crates/services/noko-adapter/src/agent.rs`, `crates/services/noko-adapter/tests/agent_routes.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker/config.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker/transport.rs`, `crates/services/noko-server/tests/p7_sdk_grants.rs`, `src/composition/grants.rs`.

**Completion criteria**:

- [x] Synthetic RPC tests cover bounded framing, command correlation and session lifecycle.
- [x] Launch defaults to no tools, enforces the grant allowlist and cancels extension dialogs.
- [ ] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-PI/`.

### P11-OR-LIVE-DEC: Opt-in kinko live smoke for Decisions and Extractions with sanitized fixture recording

**Status**: In Progress  
**Dependencies**: P11-OR-CLI, P11-OR-CATALOG-WF; P11-OR-KEY-READY for live execution  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add opt-in live Decisions and Extractions smoke and sanitized recorded fixtures; default execution skips and replays contract seeds.

Paths: `crates/ai-agents/noko-ai-agents/tests/openrouter_decisions_live.rs`, `crates/ai-agents/noko-ai-agents/tests/openrouter-decisions-live-smoke.sh`, `testdata/openrouter-decisions/recorded/`, `testdata/openrouter-decisions/MANIFEST.toml`, `mise.toml`.

**Completion criteria**:

- [ ] Default tests skip live calls and replay synthetic fixtures.
- [ ] Explicit opt-in live Decisions and Extractions runs produce sanitized fixtures.
- [ ] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-LIVE-DEC/`.
- [ ] Owner explicitly opts in after P11-OR-KEY-READY; record sanitized live evidence, or leave this criterion pending.

### P11-OR-OPENCODE-LIVE: Opt-in live verification of an OpenRouter model through opencode acp

**Status**: In Progress  
**Dependencies**: P11-OR-OPENCODE, P11-OR-LIVE-DEC; P11-OR-KEY-READY for live execution  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add opt-in OpenCode ACP live smoke and mise-resolving test launcher; default execution skips, and live evidence records sanitized events and cancellation.

Paths: `crates/ai-agents/noko-ai-agents/tests/opencode_live.rs`, `crates/ai-agents/noko-ai-agents/tests/opencode-live-smoke.sh`, `crates/ai-agents/noko-ai-agents/tests/live-launchers/opencode-acp.sh`, `mise.toml`.

**Completion criteria**:

- [ ] Default tests skip live calls and resolve the launcher through project mise.
- [ ] An explicitly opted-in live run records sanitized events and cancellation.
- [ ] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-OPENCODE-LIVE/`.
- [ ] Owner explicitly opts in after P11-OR-KEY-READY; record sanitized live evidence, or leave this criterion pending.

### P11-OR-PI-LIVE: Opt-in live verification of an OpenRouter model through pi --mode rpc

**Status**: In Progress  
**Dependencies**: P11-OR-PI, P11-OR-OPENCODE-LIVE; P11-OR-KEY-READY for live execution  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add opt-in pi RPC live smoke and mise-resolving test launcher; default execution skips, and live evidence records sanitized events and cancellation.

Paths: `crates/ai-agents/noko-ai-agents/tests/pi_live.rs`, `crates/ai-agents/noko-ai-agents/tests/pi-live-smoke.sh`, `crates/ai-agents/noko-ai-agents/tests/live-launchers/pi-rpc.sh`, `mise.toml`.

**Completion criteria**:

- [ ] Default tests skip live calls and resolve the launcher through project mise.
- [ ] An explicitly opted-in live run records sanitized events and cancellation.
- [ ] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-PI-LIVE/`.
- [ ] Owner explicitly opts in after P11-OR-KEY-READY; record sanitized live evidence, or leave this criterion pending.

### P11-OR-LEAN-MODELS: Lean models and theorems for OpenRouter Decisions and OpenCode/pi admission (family files only)

**Status**: In Progress  
**Dependencies**: P11-OR-DOCS  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Define validRequest, validAnswer, evaluate, retryClass, attemptsBounded and agent admission predicates with substantive proofs and oracle codecs. Ratification requires extending AgentDriverPolicy for Kiro, OpenCode and pi instead of a parallel model; include that additional formal deliverable.

Paths: `formal/NokoSpec/Agents/OpenRouterDecisions.lean`, `formal/NokoSpec/Agents/AgentRpcAdmission.lean`, `formal/NokoSpec/Agents.lean`, `formal/Oracle/Groups/AgentsProtocol/OpenRouterDecisions.lean`, `formal/Oracle/Groups/AgentsProtocol/AgentRpcAdmission.lean`, `formal/Oracle/Groups/AgentsProtocol/Codecs/OpenRouterDecisions.lean`, `formal/Oracle/Groups/AgentsProtocol/Codecs/AgentRpcAdmission.lean`, `formal/NokoSpec/Agents/AgentDriverPolicy.lean`.

**Completion criteria**:

- [ ] Build the formal families and substantive request, answer, retry and admission proofs.
- [ ] Extend AgentDriverPolicy for Kiro, OpenCode and pi and provide oracle codecs.
- [ ] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-LEAN-MODELS/`.

### P11-OR-LEAN-REG: Register OpenRouter Decisions and agent RPC admission families in the Phase 9 oracle and harness

**Status**: Blocked  
**Dependencies**: P11-OR-LEAN-MODELS, P11-OR-EXTRACT, P11-OR-PI, P9-PLUGLEAN-CLOSE  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Register the formal families; implement adapters and generators comparing real request, answer, span, retry and admission predicates against oracle vectors, and map coverage after P9-PLUGLEAN-CLOSE.

Paths: `formal/Oracle/Groups/AgentsProtocol/Registry.lean`, `crates/tooling/noko-formal-harness/src/adapters/agents_protocol/mod.rs`, `crates/tooling/noko-formal-harness/src/adapters/agents_protocol/openrouter_decisions.rs`, `crates/tooling/noko-formal-harness/src/adapters/agents_protocol/agent_rpc_admission.rs`, `crates/tooling/noko-formal-harness/src/gen/agents_protocol/mod.rs`, `crates/tooling/noko-formal-harness/src/gen/agents_protocol/openrouter_decisions.rs`, `crates/tooling/noko-formal-harness/src/gen/agents_protocol/agent_rpc_admission.rs`, `formal/plugin-crate-coverage.toml`.

**Completion criteria**:

- [ ] Register both formal families in the Phase 9 oracle and harness.
- [ ] Compare generated request, answer, span, retry and admission cases against oracle vectors.
- [ ] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-LEAN-REG/`.

### P11-OR-PARITY: noko-contract parity cases: OpenRouter Decisions upstream-absent and OpenCode/pi with synthetic agents

**Status**: In Progress  
**Dependencies**: P11-OR-CATALOG-WF, P11-OR-PI  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add contract fixtures and synthetic OpenCode cases; classify absent upstream support and require inventory mappings, including pi contract coverage.

Paths: `crates/tooling/noko-parity/src/mocks/acp_agent.rs`, `crates/tooling/noko-parity/src/fixture.rs`, `crates/tooling/noko-parity/src/inventory/riela_addons.rs`, `crates/tooling/noko-parity/tests/mocks.rs`, `crates/tooling/noko-parity/tests/coverage_negative.rs`, `testdata/parity/differences.toml`, `testdata/parity/inventory/map/openrouter-decisions.toml`, `testdata/parity/inventory/map/opencode-acp.toml`, `testdata/parity/features/openrouter-decisions/`, `testdata/parity/features/acp/opencode-prompt.toml`, `testdata/parity/features/acp/opencode-permission-denied.toml`, `testdata/parity/features/acp/opencode-cancel.toml`, `testdata/parity/README.md`.

**Completion criteria**:

- [ ] Contract fixtures exercise OpenCode and pi using synthetic agents.
- [ ] Inventory mappings classify the absent upstream Decisions support.
- [ ] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-PARITY/`.

### P11-OR-CLOSE: Close-out: full workspace gate, plan progress and evidence index

**Status**: In Progress  
**Dependencies**: P11-OR-LIVE-DEC, P11-OR-PI-LIVE, P11-OR-PARITY, P11-OR-LEAN-REG  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Index complete evidence, update checkboxes and progress, and archive only after all criteria including owner live runs pass.

Paths: `impl-plans/active/p11-openrouter-decisions-agents.md`, `impl-plans/README.md`, `target/IMPL-07/evidence/P11-OR-CLOSE/`.

**Completion criteria**:

- [ ] All slice criteria and required owner live runs pass before the plan is archived.
- [ ] The evidence index, plan checkboxes and progress log reflect the completed work.
- [ ] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-CLOSE/`.
- [ ] Full workspace, formal and parity gates pass; document all live outcomes before archiving.

## Overall completion criteria

- [ ] All slices and dependency gates completed with evidence.
- [ ] Live checks explicitly opted in and completed by the owner; no secret values recorded.
- [ ] Plan and index updated; plan archived only after all criteria pass.

## Progress Log

### Session: 2026-12-03 — P11-OR-CLI

Implemented OpenRouter CLI routing and legacy retirement, corrected exact asset matching, and added core error-path tests. Offline nextest, strict clippy, formatting, architecture, and line checks passed; evidence is under `target/IMPL-07/evidence/P11-OR-CLI/`.

### Session: 2026-12-03 — P11-OR-PI

Implemented the confined pi RPC driver and production pi/OpenCode catalog routes. Synthetic driver and catalog workflow tests passed; workspace nextest stopped on unrelated specialist runtime-root permissions. Verification evidence is under `target/IMPL-07/evidence/P11-OR-PI/`; workspace test completion remains open.

### Session: 2026-12-03 — P11-OR-PI review repair
**Decision**: The `pi` placeholder omits `--provider` and `--model`, allowing pi's configured default; an admitted catalog model supplies `--provider openrouter --model <vendor>/<id>`. This preserves the placeholder as a default rather than inventing a provider or model identifier.
**Verification**: Full workspace nextest without fail-fast completed 5,811 tests: 5,801 passed and 10 failed (exit 100). Evidence: `target/IMPL-07/evidence/P11-OR-PI/nextest-nff.log`. The stale model-catalog test matrix was corrected; all 19 package tests and strict package Clippy pass in `modelcatalog-check-tests.log` and `modelcatalog-check-clippy.log`. Separate PDF formal-registry, Google formal replay, and parity inventory failures remain; the workspace gate remains open.

### Session: 2026-12-05 — Closeout evidence reconciliation

P11-OR-DOCS, P11-OR-DEC-CORE, P11-OR-EXTRACT and P11-OR-CLI have completed slice evidence at their respective `target/IMPL-07/evidence/<slice>/` paths. The remaining slices are not treated as completed solely because individual checks passed. The closeout index at `target/IMPL-07/evidence/P11-OR-CLOSE/summary.md` includes every slice and its open findings. P11-OR-LEAN-REG is blocked by P9-PLUGLEAN-CLOSE; P11-OR-PARITY still has unresolved outcomes.

The owner ran Decisions and Extractions live: `P11-OR-LIVE-DEC/live-architect-5.log`, EXIT_STATUS=0 (earlier runs failed with 100). Owner OpenCode and pi live logs (`P11-OR-OPENCODE-LIVE/live-architect-3.log` and `P11-OR-PI-LIVE/live-architect-2.log`) show passing tests but omit explicit EXIT_STATUS, so the formal evidence requirement remains open. Owner live tests were not rerun during closeout. OpenCode's live script has outstanding discovery, free-model and request-count corrections.

The catalog schema and workflow assertions were added in the subsequent repair; their current verification is tracked below. Riela compatibility and typesafe test review items remain open. The plan remains active until all criteria and gates pass.

### Session: 2026-12-05 — Slice evidence index

- **P11-OR-DOCS**: Documentation checks passed; inventory corrected in this session. Evidence: `target/IMPL-07/evidence/P11-OR-DOCS/`.
- **P11-OR-DEC-CORE**: Targeted tests, clippy, formatting and architecture checks passed. Evidence: `target/IMPL-07/evidence/P11-OR-DEC-CORE/`.
- **P11-OR-EXTRACT**: Targeted tests, clippy, formatting and architecture checks passed. Evidence: `target/IMPL-07/evidence/P11-OR-EXTRACT/`.
- **P11-OR-CLI**: Completed CLI slice; see prior progress entry. Evidence: `target/IMPL-07/evidence/P11-OR-CLI/`.
- **P11-OR-CATALOG-WF**: Workflow binding, catalog schema and assertions exist; their verification and remaining slice criteria are open. Evidence: `target/IMPL-07/evidence/P11-OR-CATALOG-WF/`.
- **P11-OR-OPENCODE**: Backend evidence exists; workspace and integration review findings remain open. Evidence: `target/IMPL-07/evidence/P11-OR-OPENCODE/`.
- **P11-OR-PI**: Synthetic driver evidence exists; workspace gate remains open. Evidence: `target/IMPL-07/evidence/P11-OR-PI/`.
- **P11-OR-LIVE-DEC**: Owner live Decisions/Extractions passed with EXIT_STATUS=0. Evidence: `target/IMPL-07/evidence/P11-OR-LIVE-DEC/`.
- **P11-OR-OPENCODE-LIVE**: Owner live test passed; explicit exit status and script corrections remain open. Evidence: `target/IMPL-07/evidence/P11-OR-OPENCODE-LIVE/`.
- **P11-OR-PI-LIVE**: Owner live test passed; explicit exit status remains unrecorded. Evidence: `target/IMPL-07/evidence/P11-OR-PI-LIVE/`.
- **P11-OR-LEAN-MODELS**: Formal build evidence exists; check full criteria and registration dependency. Evidence: `target/IMPL-07/evidence/P11-OR-LEAN-MODELS/`.
- **P11-OR-LEAN-REG**: Blocked by P9-PLUGLEAN-CLOSE; review findings document remaining work. Evidence: `target/IMPL-07/evidence/P11-OR-LEAN-REG/`.
- **P11-OR-PARITY**: Parity review records inconclusive and mismatched cases. Evidence: `target/IMPL-07/evidence/P11-OR-PARITY/`.
- **P11-OR-CLOSE**: Workspace gates and closeout checks recorded in the evidence index. Evidence: `target/IMPL-07/evidence/P11-OR-CLOSE/`.
- Repair and related evidence: `target/IMPL-07/evidence/P11-OR-CONTRACT/`, `P11-OR-WF-FIX/`, `P11-OR-LIVE-FIX/`, `P11-OR-LIVE-FIX2/`, `P11-OR-LIVE-FIX3/`, `P11-OR-PI-FIX/`, `P11-OR-PARITY-WIRE/`, `P11-TYPESAFE-ROUTES/`, and `P11-IMPL11-MANAGER/` under `target/IMPL-07/evidence/`.

### Session: 2026-12-05 — Workspace verification outcomes

Before the catalog edits, strict clippy and formatting passed; these results do not verify the edited code. Default live skips and the installed Lake `--wfail` build passed. The requested Lake `-D` command failed as unsupported. Workspace nextest failed to compile a concurrent Gmail mailbox test; both architecture runs failed on ambient `var_os` in `src/composition/serve/standalone.rs`. Typesafe parity ran after the manager ledger fix but returned inconclusive and mismatched cases, including the rejected mock-format and session-ID differences. The literal secret-prefix scan matched earlier scan command headers; the supplemental token-shaped scan passed. The wording scan matched internal `BadGateway` identifiers. Cargo and mise provenance cannot be certified against a distinct pre-P11 base. Exact commands, exit statuses and log paths are indexed in `target/IMPL-07/evidence/P11-OR-CLOSE/summary.md`.

### Session: 2026-12-05 — Catalog and workflow review repair

Published the typed-decision input schema and catalog structural validator, documented `decisionProvider` and the separate forwarded `provider`, and strengthened the workflow success assertions. The catalog API validates inputs independently; server execution continues to use its existing binding validation. Focused verification and current workspace gate outcomes are indexed in `target/IMPL-07/evidence/P11-OR-CLOSE/summary.md`. The slice and plan remain in progress until their remaining criteria and owner live evidence pass.

The package formatting checks passed. Plugin nextest passed the schema unit but failed five unrelated event-stream tests and was interrupted; the final focused reruns, server suite, and strict clippy were interrupted while waiting or compiling. Both architecture reruns failed on the existing environment-isolation violation. The current evidence index records all exit statuses, including incomplete checks.

### Session: 2026-12-05 — Catalog schema review follow-up

The catalog schema now covers decisions and extractions; validation rejects noul questions without instructions or criteria and choice questions with fewer than two criteria. The host remains responsible for provider-specific validation and enforcement; catalog validation is not yet wired into resolution or execution. Focused schema and workflow tests, strict Clippy for both touched packages, and package formatting passed with EXIT_STATUS=0 in `target/IMPL-07/evidence/P11-OR-CLOSE/review2-schema-nextest.log`, `review2-workflow-nextest.log`, `review2-clippy.log`, and `review2-fmt.log`. Earlier interrupted checks are incomplete. Workspace gates and other slice criteria remain open; the plan stays active.

A subsequent full workspace nextest attempt was interrupted during prolonged test discovery; `target/IMPL-07/evidence/P11-OR-CLOSE/review2-workspace-nextest.log` records EXIT_STATUS=130. The workspace test gate remains open.
