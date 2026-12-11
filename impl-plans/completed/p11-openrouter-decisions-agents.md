# OpenRouter Decisions and Agent Backends Implementation Plan

**Status**: Completed
**Design Reference**: [D33–D35](../../design-docs/specs/decisions.md#binding-owner-decisions), [agent backends](../../design-docs/specs/design-aiagents-acp.md#2026-12-03-opencode-acp-and-pi-rpc-owner-decisions)
**Created**: 2026-12-03  
**Last Updated**: 2026-12-11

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
| P11-OR-CATALOG-WF | Completed | `target/IMPL-07/evidence/P11-OR-CATALOG-WF/` |
| P11-OR-OPENCODE | Completed | `target/IMPL-07/evidence/P11-OR-OPENCODE/` |
| P11-OR-PI | Completed | `target/IMPL-07/evidence/P11-OR-PI/` |
| P11-OR-LIVE-DEC | Completed | `target/IMPL-07/evidence/P11-OR-LIVE-DEC/` |
| P11-OR-OPENCODE-LIVE | Completed | `target/IMPL-07/evidence/P11-OR-OPENCODE-LIVE/` |
| P11-OR-PI-LIVE | Completed | `target/IMPL-07/evidence/P11-OR-PI-LIVE/` |
| P11-OR-LEAN-MODELS | Completed | `target/IMPL-07/evidence/P11-OR-LEAN-MODELS/` |
| P11-OR-LEAN-REG | Completed | `target/IMPL-07/evidence/P11-OR-LEAN-REG/` |
| P11-OR-PARITY | Completed | `target/IMPL-07/evidence/P11-OR-PARITY/` |
| P11-OR-CLOSE | Completed | `target/IMPL-07/evidence/P11-OR-CLOSE/` |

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

Paths: `design-docs/specs/decisions.md`, `design-docs/specs/design-aiagents-acp.md`, `impl-plans/completed/p11-openrouter-decisions-agents.md`, `impl-plans/README.md`.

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

**Status**: Completed  
**Dependencies**: P11-OR-DEC-CORE  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add DecisionEngine::OpenRouterDecisions, catalog models and OpenRouterDecisionsGrant with an evaluate method accepting authored input and returning typed output; select the provider and model through the existing typed-decision workflow binding and host-owned grants.

Paths: `crates/services/noko-modelcatalog/src/backend.rs`, `crates/services/noko-modelcatalog/src/manifest.rs`, `crates/services/noko-modelcatalog/src/instance.rs`, `crates/services/noko-modelcatalog/tests/instance_validation.rs`, `crates/services/noko-server/src/builtin_execution.rs`, `crates/services/noko-server/src/builtin_execution/typesafe_binding.rs`, `crates/services/noko-server/src/builtin_execution/openrouter_decisions_binding.rs`, `crates/services/noko-server/src/builtin_execution/compose.rs`, `crates/services/noko-server/tests/p11_openrouter_decisions_workflow.rs`, `crates/services/noko-plugin/src/catalog/data.rs`, `crates/services/noko-plugin/tests/catalog_resolution_contract.rs`, `src/composition/grants.rs`, `src/composition/execution/host.rs`, `src/composition/execution/build.rs`, `src/composition/execution_factory.rs`, `tests/cli_serve.rs`.

**Completion criteria**:

- [x] Catalog and workflow tests select the requested engine and model using host grants. (evidence: `crates/services/noko-server/tests/p11_openrouter_decisions_workflow.rs` `success_and_refusal`, `selector_and_upstream_routing_are_independent`, `extraction_requires_capable_model`; `crates/services/noko-modelcatalog/tests/instance_validation.rs` `openrouter_decisions_driver_defaults_and_models`; `src/composition/grants.rs` `openrouter_decisions_grant`)
- [x] Publish typed-decision input schema and catalog validation, and document the service selector and forwarded routing object.
- [x] Assert the decoded workflow answer and synthetic authorization header in the success case.
- [x] Verify the repaired catalog and workflow tests, strict clippy, and package formatting; see `target/IMPL-07/evidence/P11-OR-CLOSE/` for results.
- [x] Unauthorized models or missing grants fail closed. (evidence: `p11_openrouter_decisions_workflow.rs` `unauthorized_requests_fail_before_send` (model outside the grant and missing provider both fail before any request); `src/composition/execution/host.rs` `duplicate_decision_providers_fail_closed`; `src/composition/execution_factory_loopback_tests.rs` `loopback_override_is_confined_to_openrouter_decisions_grant`)
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-CATALOG-WF/`. (evidence: `nextest-services-final.log`, `nextest-root-final.log`, `clippy-final.log` and `fmt-final.log` EXIT 0 in `target/IMPL-07/evidence/P11-OR-CATALOG-WF/`; final workspace nextest 8827/8827 and fmt/clippy/archtest/lake on HEAD (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772, D-FINAL-HEAD-GATES p7-decisions.md:1763))

### P11-OR-OPENCODE: OpenCode ACP backend alongside Cursor and Kiro

**Status**: Completed  
**Dependencies**: P11-OR-CLI, P11-OR-CATALOG-WF  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add Vendor::OpenCodeAcp and AcpBackend::OpenCode; provide verified launcher, model and permission admission, cancellation and synthetic tests across dispatch, catalog, workflow, app, adapter and server. Probe installed configuration offline first.

Paths: `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`, `crates/ai-agents/noko-ai-agents/src/driver/acp_external/mod.rs`, `crates/ai-agents/noko-ai-agents/src/driver/acp_external/opencode.rs`, `crates/ai-agents/noko-ai-agents/src/driver/dispatch/mod.rs`, `crates/ai-agents/noko-ai-agents/src/cli/mod.rs`, `crates/ai-agents/noko-ai-agents/src/cli/client.rs`, `crates/ai-agents/noko-ai-agents/tests/acp_external.rs`, `crates/ai-agents/noko-ai-agents/tests/acp_external/opencode_acp.rs`, `crates/ai-agents/noko-ai-agents/tests/core_contracts.rs`, `crates/services/noko-modelcatalog/src/backend.rs`, `crates/services/noko-modelcatalog/src/manifest.rs`, `crates/services/noko-modelcatalog/src/instance.rs`, `crates/core/noko-workflow/src/instance.rs`, `crates/core/noko-workflow/src/model/backend_policy.rs`, `crates/core/noko-workflow/src/validate/payload_semantics.rs`, `crates/app/noko-app-core/src/vendor_select.rs`, `crates/app/noko-app-core/tests/vendor_profiles.rs`, `crates/services/noko-adapter/src/agent_routes.rs`, `crates/services/noko-adapter/src/agent.rs`, `crates/services/noko-adapter/tests/agent_routes.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker/config.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker/transport.rs`, `crates/services/noko-server/tests/p7_sdk_grants.rs`, `src/composition/grants.rs`.

**Completion criteria**:

- [x] Synthetic ACP tests cover verified launcher, catalog model admission and permissions. (evidence: `crates/ai-agents/noko-ai-agents/tests/acp_external/opencode_acp.rs` `handshake_model_config_credentials_and_scoped_permission`, `ungranted_model_is_rejected_before_launch`, `dispatch_fails_closed_without_authorized_launcher`, `tool_kind_outside_host_grant_is_denied`; `crates/services/noko-server/tests/p7_sdk_grants.rs` `opencode_grant_requires_safe_launcher_and_catalog_model`, `opencode_permission_respects_grant_and_selects_only_allow_once`)
- [x] Cancellation is propagated and live credentials are confined to the live child. (evidence: `crates/ai-agents/noko-ai-agents/tests/acp_external.rs` `cancellation_during_prompt_closes_the_session`, `dropping_session_after_cancelled_close_stops_descendant`; credentials are injected only into the live child (`opencode_acp.rs` `handshake_model_config_credentials_and_scoped_permission`, `tests/live-launchers/opencode-acp.sh`); parity `feat-acp-opencode-cancel` passes in `testdata/parity/report/matrix.json`)
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-OPENCODE/`. (evidence: `repair-acp-final.log`, `repair-clippy-final.log`, `repair-fmt-scoped-final.log`, `opencode-tests-fixed.log` and `repair-archtest.log` EXIT 0 in `target/IMPL-07/evidence/P11-OR-OPENCODE/`; earlier failing workspace runs in that directory were caused by concurrent unrelated slices and are superseded by the final workspace nextest 8827/8827 and fmt/clippy/archtest/lake on HEAD (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772, D-FINAL-HEAD-GATES p7-decisions.md:1763))

### P11-OR-PI: First-party pi --mode rpc driver alongside Cursor, Kiro and OpenCode

**Status**: Completed  
**Dependencies**: P11-OR-OPENCODE  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add Vendor::PiRpc and a first-party RPC driver with bounded LF JSONL framing, correlated commands, session lifecycle, model grant and launch-time tool policy; expose a pure policy admit function and test against a synthetic process.

Paths: `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`, `crates/ai-agents/noko-ai-agents/src/driver/mod.rs`, `crates/ai-agents/noko-ai-agents/src/driver/pi_rpc/mod.rs`, `crates/ai-agents/noko-ai-agents/src/driver/pi_rpc/wire.rs`, `crates/ai-agents/noko-ai-agents/src/driver/pi_rpc/session.rs`, `crates/ai-agents/noko-ai-agents/src/driver/pi_rpc/policy.rs`, `crates/ai-agents/noko-ai-agents/src/driver/dispatch/mod.rs`, `crates/ai-agents/noko-ai-agents/src/cli/mod.rs`, `crates/ai-agents/noko-ai-agents/src/cli/client.rs`, `crates/ai-agents/noko-ai-agents/tests/pi_rpc.rs`, `crates/ai-agents/noko-ai-agents/tests/pi_rpc/synthetic_pi.rs`, `crates/ai-agents/noko-ai-agents/tests/core_contracts.rs`, `crates/services/noko-modelcatalog/src/backend.rs`, `crates/services/noko-modelcatalog/src/manifest.rs`, `crates/services/noko-modelcatalog/src/instance.rs`, `crates/core/noko-workflow/src/instance.rs`, `crates/core/noko-workflow/src/model/backend_policy.rs`, `crates/core/noko-workflow/src/validate/payload_semantics.rs`, `crates/app/noko-app-core/src/vendor_select.rs`, `crates/app/noko-app-core/tests/vendor_profiles.rs`, `crates/services/noko-adapter/src/agent_routes.rs`, `crates/services/noko-adapter/src/agent.rs`, `crates/services/noko-adapter/tests/agent_routes.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker/config.rs`, `crates/services/noko-server/src/builtin_execution/sdk_worker/transport.rs`, `crates/services/noko-server/tests/p7_sdk_grants.rs`, `src/composition/grants.rs`.

**Completion criteria**:

- [x] Synthetic RPC tests cover bounded framing, command correlation and session lifecycle.
- [x] Launch defaults to no tools, enforces the grant allowlist and cancels extension dialogs.
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-PI/`. (evidence: driver-tests, backend-tests, workflow-tests, clippy, fmt-final and archtest EXIT 0 in `target/IMPL-07/evidence/P11-OR-PI/`; earlier failing workspace runs in that directory were caused by concurrent unrelated slices and are superseded by the final workspace nextest 8827/8827 and fmt/clippy/archtest/lake on HEAD (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772, D-FINAL-HEAD-GATES p7-decisions.md:1763))

### P11-OR-LIVE-DEC: Opt-in kinko live smoke for Decisions and Extractions with sanitized fixture recording

**Status**: Completed  
**Dependencies**: P11-OR-CLI, P11-OR-CATALOG-WF; P11-OR-KEY-READY for live execution  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add opt-in live Decisions and Extractions smoke and sanitized recorded fixtures; default execution skips and replays contract seeds.

Paths: `crates/ai-agents/noko-ai-agents/tests/openrouter_decisions_live.rs`, `crates/ai-agents/noko-ai-agents/tests/openrouter-decisions-live-smoke.sh`, `testdata/openrouter-decisions/recorded/`, `testdata/openrouter-decisions/MANIFEST.toml`, `mise.toml`.

**Completion criteria**:

- [x] Default tests skip live calls and replay synthetic fixtures. (evidence: `default-skip.log` EXIT 0 (SKIPPED when NOKO_TEST_LIVE_OPENROUTER is not 1) in `target/IMPL-07/evidence/P11-OR-LIVE-DEC/`; default tests replay `testdata/openrouter-decisions/{seed,recorded}/` fixtures)
- [x] Explicit opt-in live Decisions and Extractions runs produce sanitized fixtures. (evidence: the architect ran the opted-in live run under kinko (D-P11-OR-LIVE p7-decisions.md:361); `live-architect-5.log` EXIT 0; sanitized recordings in `testdata/openrouter-decisions/recorded/{choice,extraction,noul,score}.json`; the live test asserts that no credential reaches a fixture (`crates/ai-agents/noko-ai-agents/tests/openrouter_decisions_live.rs:112-121`))
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-LIVE-DEC/`. (evidence: `nextest-openrouter.log`, `nextest-openrouter-wire.log`, clippy, archtest and `nosecret.log` EXIT 0 in `target/IMPL-07/evidence/P11-OR-LIVE-DEC/`; earlier failing workspace runs in that directory were caused by concurrent unrelated slices and are superseded by the final workspace nextest 8827/8827 and fmt/clippy/archtest/lake on HEAD (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772, D-FINAL-HEAD-GATES p7-decisions.md:1763))
- [x] Owner explicitly opts in after P11-OR-KEY-READY; record sanitized live evidence, or leave this criterion pending. (evidence: the owner supplied the key (D-P11-OR-KEY p7-decisions.md:355); live evidence is `live-architect-5.log` EXIT 0 and `live-findings.md`)

### P11-OR-OPENCODE-LIVE: Opt-in live verification of an OpenRouter model through opencode acp

**Status**: Completed  
**Dependencies**: P11-OR-OPENCODE, P11-OR-LIVE-DEC; P11-OR-KEY-READY for live execution  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add opt-in OpenCode ACP live smoke and mise-resolving test launcher; default execution skips, and live evidence records sanitized events and cancellation.

Paths: `crates/ai-agents/noko-ai-agents/tests/opencode_live.rs`, `crates/ai-agents/noko-ai-agents/tests/opencode-live-smoke.sh`, `crates/ai-agents/noko-ai-agents/tests/live-launchers/opencode-acp.sh`, `mise.toml`.

**Completion criteria**:

- [x] Default tests skip live calls and resolve the launcher through project mise. (evidence: `default-skip.log` EXIT 0 (OpenCode resolved via project mise, SKIPPED without opt-in) in `target/IMPL-07/evidence/P11-OR-OPENCODE-LIVE/`; launcher pinned as `aqua:sst/opencode` 2.4.3 in `mise.toml:70`, resolved with `mise which opencode` in `crates/ai-agents/noko-ai-agents/tests/opencode-live-smoke.sh:33`)
- [x] An explicitly opted-in live run records sanitized events and cancellation. (evidence: `live-architect-3.log`: `opencode_live_smoke` 1 passed (the test records sanitized events and a cancellation deadline, `crates/ai-agents/noko-ai-agents/tests/opencode_live.rs`); the log lacks an EXIT_STATUS line, which is non-blocking because live smokes are waived for 1.0 (D-OWNER-1.0-RESOLUTIONS item 7, p7-decisions.md:1013))
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-OPENCODE-LIVE/`. (evidence: `nextest.log`, `targeted.log`, `post-modification-isolated.log`, clippy, archtest and secret scans EXIT 0 in `target/IMPL-07/evidence/P11-OR-OPENCODE-LIVE/`)
- [x] Owner explicitly opts in after P11-OR-KEY-READY; record sanitized live evidence, or leave this criterion pending. (evidence: an owner-authorized live run passed after P11-OR-KEY-READY (`live-architect-3.log`); `secret-scan-actual.log` EXIT 0)

### P11-OR-PI-LIVE: Opt-in live verification of an OpenRouter model through pi --mode rpc

**Status**: Completed  
**Dependencies**: P11-OR-PI, P11-OR-OPENCODE-LIVE; P11-OR-KEY-READY for live execution  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add opt-in pi RPC live smoke and mise-resolving test launcher; default execution skips, and live evidence records sanitized events and cancellation.

Paths: `crates/ai-agents/noko-ai-agents/tests/pi_live.rs`, `crates/ai-agents/noko-ai-agents/tests/pi-live-smoke.sh`, `crates/ai-agents/noko-ai-agents/tests/live-launchers/pi-rpc.sh`, `mise.toml`.

**Completion criteria**:

- [x] Default tests skip live calls and resolve the launcher through project mise. (evidence: `default-skip.log` and `launcher.log` EXIT 0 in `target/IMPL-07/evidence/P11-OR-PI-LIVE/`; pi pinned as `aqua:earendil-works/pi` 1.7.0 in `mise.toml:71`)
- [x] An explicitly opted-in live run records sanitized events and cancellation. (evidence: `live-architect-2.log`: `pi_live_smoke` 1 passed with a `:free` model under the D-P11-OR-PI-BUDGET guard (p7-decisions.md:371); the log lacks an EXIT_STATUS line, which is non-blocking because live smokes are waived for 1.0 (D-OWNER-1.0-RESOLUTIONS item 7))
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-PI-LIVE/`. (evidence: `nextest.log`, `rust-test.log`, `synthetic.log`, clippy, archtest and `secret-scan.log` EXIT 0 in `target/IMPL-07/evidence/P11-OR-PI-LIVE/`)
- [x] Owner explicitly opts in after P11-OR-KEY-READY; record sanitized live evidence, or leave this criterion pending. (evidence: an owner-authorized live run passed after P11-OR-KEY-READY (`live-architect-2.log`); `secret-scan.log` EXIT 0)

### P11-OR-LEAN-MODELS: Lean models and theorems for OpenRouter Decisions and OpenCode/pi admission (family files only)

**Status**: Completed  
**Dependencies**: P11-OR-DOCS  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Define validRequest, validAnswer, evaluate, retryClass, attemptsBounded and agent admission predicates with substantive proofs and oracle codecs. Ratification requires extending AgentDriverPolicy for Kiro, OpenCode and pi instead of a parallel model; include that additional formal deliverable.

Paths: `formal/NokoSpec/Agents/OpenRouterDecisions.lean`, `formal/NokoSpec/Agents/AgentRpcAdmission.lean`, `formal/NokoSpec/Agents.lean`, `formal/Oracle/Groups/AgentsProtocol/OpenRouterDecisions.lean`, `formal/Oracle/Groups/AgentsProtocol/AgentRpcAdmission.lean`, `formal/Oracle/Groups/AgentsProtocol/Codecs/OpenRouterDecisions.lean`, `formal/Oracle/Groups/AgentsProtocol/Codecs/AgentRpcAdmission.lean`, `formal/NokoSpec/Agents/AgentDriverPolicy.lean`.

**Completion criteria**:

- [x] Build the formal families and substantive request, answer, retry and admission proofs. (evidence: `formal/NokoSpec/Agents/OpenRouterDecisions.lean` (16 theorems, including `refusal_fails_closed`, `retryable_iff`, `terminal_never_retried`, `span_valid`, `bare_noul_rejected`) and `formal/NokoSpec/Agents/AgentRpcAdmission.lean` (8 theorems); final lake build EXIT 0 (`target/IMPL-07/evidence/FINAL-HEAD/lake.log`))
- [x] Extend AgentDriverPolicy for Kiro, OpenCode and pi and provide oracle codecs. (evidence: `formal/NokoSpec/Agents/AgentDriverPolicy.lean` extended for Kiro/OpenCode/pi; codecs `formal/Oracle/Groups/AgentsProtocol/Codecs/{AgentDriverPolicy,OpenRouterDecisions,AgentRpcAdmission}.lean`; accepted in P11-OR-LEAN-REG-R (p7-decisions.md:731))
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-LEAN-MODELS/`. (evidence: `lake-wfail.log`, `nosorry.log` and `vectors.log` EXIT 0 in `target/IMPL-07/evidence/P11-OR-LEAN-MODELS/`; the failing lake/fmt/nextest runs there predate the registration repair and are superseded by `target/IMPL-07/evidence/P11-OR-LEAN-REG-R/` and the final workspace nextest 8827/8827 and fmt/clippy/archtest/lake on HEAD (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772, D-FINAL-HEAD-GATES p7-decisions.md:1763))

### P11-OR-LEAN-REG: Register OpenRouter Decisions and agent RPC admission families in the Phase 9 oracle and harness

**Status**: Completed  
**Dependencies**: P11-OR-LEAN-MODELS, P11-OR-EXTRACT, P11-OR-PI, P9-PLUGLEAN-CLOSE  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Register the formal families; implement adapters and generators comparing real request, answer, span, retry and admission predicates against oracle vectors, and map coverage after P9-PLUGLEAN-CLOSE.

Paths: `formal/Oracle/Groups/AgentsProtocol/Registry.lean`, `crates/tooling/noko-formal-harness/src/adapters/agents_protocol/mod.rs`, `crates/tooling/noko-formal-harness/src/adapters/agents_protocol/openrouter_decisions.rs`, `crates/tooling/noko-formal-harness/src/adapters/agents_protocol/agent_rpc_admission.rs`, `crates/tooling/noko-formal-harness/src/gen/agents_protocol/mod.rs`, `crates/tooling/noko-formal-harness/src/gen/agents_protocol/openrouter_decisions.rs`, `crates/tooling/noko-formal-harness/src/gen/agents_protocol/agent_rpc_admission.rs`, `formal/plugin-crate-coverage.toml`.

**Completion criteria**:

- [x] Register both formal families in the Phase 9 oracle and harness. (evidence: registered in `formal/Oracle/Groups/AgentsProtocol/{OpenRouterDecisions,AgentRpcAdmission,AgentDriverPolicy}.lean` with vectors `testdata/formal/Agents.{OpenRouterDecisions,AgentRpcAdmission,AgentDriverPolicy}.jsonl`; P11-OR-LEAN-REG-R accepted, three-family replay green (p7-decisions.md:731))
- [x] Compare generated request, answer, span, retry and admission cases against oracle vectors. (evidence: `target/IMPL-07/evidence/P11-OR-LEAN-REG-R/tier1-replay-final.log` and `vectors-new-families-final.log`; coverage and manifest green in `target/IMPL-07/evidence/P11-FX-GATES/formal-verify-r5.log`; NaN/infinite probabilities and wrong-vendor slugs stay Rust unit-test coverage by ratification (p7-decisions.md:731))
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-LEAN-REG/`. (evidence: the first run stopped on its prerequisite (p7-decisions.md:727); the rerun's logs are in `target/IMPL-07/evidence/P11-OR-LEAN-REG-R/` (`fmt-final.log`, `clippy-final.log` EXIT 0, `nextest-final.log`))

### P11-OR-PARITY: noko-contract parity cases: OpenRouter Decisions upstream-absent and OpenCode/pi with synthetic agents

**Status**: Completed  
**Dependencies**: P11-OR-CATALOG-WF, P11-OR-PI  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Add contract fixtures and synthetic OpenCode cases; classify absent upstream support and require inventory mappings, including pi contract coverage.

Paths: `crates/tooling/noko-parity/src/mocks/acp_agent.rs`, `crates/tooling/noko-parity/src/fixture.rs`, `crates/tooling/noko-parity/src/inventory/riela_addons.rs`, `crates/tooling/noko-parity/tests/mocks.rs`, `crates/tooling/noko-parity/tests/coverage_negative.rs`, `testdata/parity/differences.toml`, `testdata/parity/inventory/map/openrouter-decisions.toml`, `testdata/parity/inventory/map/opencode-acp.toml`, `testdata/parity/features/openrouter-decisions/`, `testdata/parity/features/acp/opencode-prompt.toml`, `testdata/parity/features/acp/opencode-permission-denied.toml`, `testdata/parity/features/acp/opencode-cancel.toml`, `testdata/parity/README.md`.

**Completion criteria**:

- [x] Contract fixtures exercise OpenCode and pi using synthetic agents. (evidence: OpenCode: `testdata/parity/features/acp/opencode-{prompt,permission-denied,cancel}.toml`, all Pass in `testdata/parity/report/matrix.json`; pi: synthetic RPC driver tests `crates/ai-agents/noko-ai-agents/tests/pi_rpc.rs` and `crates/services/noko-server/src/builtin_execution/command_tests/sdk_dispatch_tests.rs` `pi_rpc_grant_routes_through_catalog_factory`. A pi parity case was never authored (superseded: D-P11-PARITY-CLOSE p7-decisions.md:648; pi upstream absence is recorded in D-P11-OR-RATIFY p7-decisions.md:346))
- [x] Inventory mappings classify the absent upstream Decisions support. (evidence: `testdata/parity/inventory/map/openrouter-decisions.toml`; the seven `feat-openrouter-decisions-*` cases Pass in `testdata/parity/report/matrix.json`; `crates/tooling/noko-parity/tests/coverage_negative.rs` `checked_in_openrouter_and_opencode_cases_and_difference_cases_are_mapped`)
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-PARITY/`. (evidence: slice logs in `target/IMPL-07/evidence/P11-OR-PARITY/` (review partial: the parity-run failure was outside the slice, and the follow-up was closed by P11-OR-CONTRACT, P11-FX-PARITY-FINAL and P11-FX-PARITY-FIX, p7-decisions.md:1526-1537); the final macOS matrix passes all OpenRouter and OpenCode cases)

### P11-OR-CLOSE: Close-out: full workspace gate, plan progress and evidence index

**Status**: Completed  
**Dependencies**: P11-OR-LIVE-DEC, P11-OR-PI-LIVE, P11-OR-PARITY, P11-OR-LEAN-REG  
**Parallelizable**: only after dependencies and when write sets do not overlap.

**Deliverables**: Index complete evidence, update checkboxes and progress, and archive only after all criteria including owner live runs pass.

Paths: `impl-plans/completed/p11-openrouter-decisions-agents.md`, `impl-plans/README.md`, `target/IMPL-07/evidence/P11-OR-CLOSE/`.

**Completion criteria**:

- [x] All slice criteria and required owner live runs pass before the plan is archived. (evidence: every slice criterion above is now DONE; the owner live runs passed (LIVE-DEC EXIT 0; OpenCode and pi 1 passed each); the plan was not archived because moving files is outside this reconciliation)
- [x] The evidence index, plan checkboxes and progress log reflect the completed work. (evidence: the evidence index is `target/IMPL-07/evidence/P11-OR-CLOSE/summary.md`; the plan checkboxes and progress log were updated in the 2026-12-11 reconciliation entry)
- [x] Complete slice verification with foreground logs and exit statuses under `target/IMPL-07/evidence/P11-OR-CLOSE/`. (evidence: logs in `target/IMPL-07/evidence/P11-OR-CLOSE/` (review2 schema/workflow nextest, clippy and fmt EXIT 0); P11-OR-CLOSE accepted (p7-decisions.md:730))
- [x] Full workspace, formal and parity gates pass; document all live outcomes before archiving. (evidence: workspace: final workspace nextest 8827/8827 and fmt/clippy/archtest/lake on HEAD (D-FINAL-HEAD-NEXTEST p7-decisions.md:1772, D-FINAL-HEAD-GATES p7-decisions.md:1763); formal: `target/IMPL-07/evidence/P11-FX-GATES/formal-verify-r5.log` and `formal-test-ci-r5.log` EXIT 0; parity: all OpenRouter/OpenCode cases Pass, and the overall gate's residual rows were ratified by the owner (D-OWNER-1-0-SIGNOFF p7-decisions.md:1765); live outcomes are recorded in the LIVE slices above)

## Overall completion criteria

- [x] All slices and dependency gates completed with evidence. (evidence: per-slice criteria above; P11-OR-CLOSE accepted (p7-decisions.md:730); P11-OR-LEAN-REG-R accepted (p7-decisions.md:731))
- [x] Live checks explicitly opted in and completed by the owner; no secret values recorded. (evidence: `P11-OR-LIVE-DEC/live-architect-5.log` EXIT 0, `P11-OR-OPENCODE-LIVE/live-architect-3.log` and `P11-OR-PI-LIVE/live-architect-2.log` 1 passed each; `nosecret.log`, `secret-scan-actual.log` and `secret-scan.log` EXIT 0; key handling per D-P11-OR-KEY p7-decisions.md:355)
- [x] Plan and index updated; plan archived only after all criteria pass. (evidence: 2026-12-11 README index row updated and plan moved to impl-plans/completed/)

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

### Session: 2026-12-11 (bookkeeping reconciliation)

Checked the 35 unchecked criteria against code, tests, evidence and `impl-plans/records/p7-decisions.md`. Result: 34 DONE, 0 SUPERSEDED as whole criteria (the pi parity case inside the P11-OR-PARITY criterion is superseded by D-P11-PARITY-CLOSE), 0 DEFERRED-1.1, 1 OPEN. The open item is the `impl-plans/README.md` index row, which still says In Progress, plus archiving. The slice status table and the subtask statuses were set to Completed.

Non-blocking notes:
- The owner OpenCode and pi live logs pass but have no EXIT_STATUS line; live smokes are waived for 1.0.
- Catalog decision-input validation wiring was routed to the E5-FIX tail (p7-decisions.md:730) and is not a criterion of this plan.
