# Cursor ACP and Typed Provider Implementation Plan

**Status**: Completed for Phase 6 (deferred items listed in p6-closeout-ledger.md)  
**Design reference**: [ACP and provider design](../../design-docs/specs/design-aiagents-acp.md#acp-subprocesses-and-native-api-key-providers)  
**Created / Last Updated**: 2026-12-01

| Task | Deliverable | Depends on | Status |
|---|---|---|---|
| AP1 | Cursor ACP process driver and backend registration in noko-ai-agents | Existing ACP, host grants, and process custody | IN_PROGRESS |
| AP2 | Cursor worker entry points through the existing workflow and CLI dispatch surfaces | AP1 | IN_PROGRESS |
| AP3 | Native TypeSafe/Jev decision client using the existing HTTP stack and CLI/workflow access as appropriate | Existing provider authentication and transport | IN_PROGRESS |
| AP4 | Focused Lean amendments, parity evidence, and end-to-end verification | AP1–AP3 | IN_PROGRESS |

AP1 and AP3 can run in parallel. ACP uses fixed host-selected local executables and existing session, permission, cancellation, and teardown handling. A provider API key is resolved by the owner credential boundary and passed only to the admitted provider. Reuse existing provider models and transports where their contracts fit. Use Rig as a reference and leave its unrelated agent framework, memory, tools, and storage outside this work.

TypeSafe and Jev use one typed decision integration. The provider needs named question and answer handling for Choice, Score, Noul, and Box, bounded requests and responses, exact answer ID and kind matching, and provider metadata when present. Expose decisions as typed results. Keep automation policy and confidence thresholds with the caller.

## Completion criteria

- [x] The Cursor ACP agent passes synthetic child-process tests for negotiation, one successful text turn, denial, cancellation and confirmed exit. Verify the shipped route selection. Evidence: `target/cursor-acp-protocol-review/agent-tests.log`, `target/p6-current-standalone-acp-offline.log`.
- [x] TypeSafe requests and typed responses pass real loopback tests for all four question primitives, mixed answers, credential redaction, status errors, protocol mismatch and cancellation. Live tests require explicit opt-in and synthetic data. Evidence: `target/typesafe-review-closure/tests.log`, `target/typesafe-duplicate-map-keys/`.
- [x] Update the formally modeled vendor and capability policy where the set changes. Pass Lean and matching Rust verification. Evidence: `target/p6-cursor-vendor-alignment-lean.log`, `target/p6-typesafe-exact-request-model.log`.
- [x] Record the ACP and TypeSafe coverage in Phase 11. Identify any upstream baseline differences. See `p11-riela-e2e-parity.md`; pinned upstream differences remain to be established in Phase 11.

## Progress log

### 2026-12-01

Recorded the owner decision for local ACP, OpenCode, native API-key transport and TypeSafe/Jev. Started AP1 through Riela.

Started AP3 through Riela. The offline API runner clears TypeSafe credentials and `NOKO_TEST_LIVE_TYPESAFE` before starting the synthetic suite.

### 2026-12-01: AP3 native adapter

Added a typed TypeSafe utility with host-provided environment credentials, bounded one-shot HTTP, cancellation, and synthetic loopback coverage. The typed utility is callable by host code; workflow/tool routing awaits the separately owned provider grant and policy. The final focused loopback suite and strict crate Clippy passed; see `target/ap3-verification/` for verification logs.
- The native TypeSafe client handles all four question primitives and ran five synthetic loopback tests successfully, including exact answer binding, redacted failures, bounds, and cancellation. Strict all-target agent Clippy passed at that checkpoint. The independent run used the default offline API wrapper and also passed all five. See `target/ap3-verification/` and `target/p6-typesafe-current-wire.log`.
- Started routing the typed client through the existing decision CLI. Workflow integration remains pending.

### 2026-12-01: AP3 decision CLI routing

The existing decision CLI now selects the native TypeSafe adapter explicitly with `--provider typesafe --request-stdin true`. Its bounded named JSON request carries model, state, questions, and optional base64 image assets; credentials remain in the host environment. Typed answers, model, and usage are returned as JSON. HTTP loopback requires an explicit test flag. Existing decision callers retain their route. The normal workflow host does not currently register a decision utility, so its provider grant and policy surface remain pending.

Verification: offline locked crate check (`target/typesafe-cli-evidence/check.log`, exit 0); focused typed wire, CLI, and existing utility tests (`target/typesafe-cli-evidence/tests-rerun.log`, exit 0); offline locked executable build (`target/typesafe-cli-evidence/binary-build.log`, exit 0); executable dispatch against an owned synthetic loopback server, including typed success, redacted HTTP failure, and legacy choice (`target/typesafe-cli-evidence/binary-wire-rerun.log`, exit 0). No live provider was contacted.

The independent offline suite passed eight TypeSafe wire and CLI tests, including a real synthetic loopback run. The new live test requires `NOKO_TEST_LIVE_TYPESAFE=1` and `TYPESAFE_API_KEY`; the default suite skips it. See `target/p6-active-integration/typesafe-cli-wire-live-gated.log`.

The Cursor and OpenCode drivers passed three synthetic ACP subprocess tests and strict agent and adapter Clippy. Trusted host and normal route provisioning are in progress. See `target/acp-external-check/`.

Owner scope update. OpenCode is deferred from this milestone. Keep Cursor ACP and native TypeSafe/Jev active. Preparatory OpenCode code should be kept out of the shipped selectors and current release scope.

The Lean TypeSafe decision model checks that accepted responses have unique answer IDs, the required answer count, and a matching answer kind for each requested ID. The Rust correspondence is covered by the mixed-primitives, mismatched-answer and duplicate-ID wire tests. The strict formal build passed 164 jobs. See `formal/NokoSpec/Agents/TypeSafeDecision.lean` and `target/p6-typesafe-policy-lean.log`.

### 2026-12-01 — Cursor-only integration checkpoint

The Cursor-only work restored OpenCode selector rejection. Cursor passed the fake ACP subprocess and server worker checks, plus catalog missing-grant denial. The independent offline agent suite passed all 263 selected tests with six skipped, and the strict Lean build passed 164 jobs. Standalone launcher provisioning and the ACP-specific host grant are in progress. See `target/phase6-cursor-verification/`, `target/p6-agents-offline-integration.log` and `target/p6-cursor-typesafe-formal-current.log`.

The independent standalone binary suite passed all four tests under the default offline runner, including explicit Cursor ACP launch, the exact working directory, and isolated environment. See `target/p6-current-standalone-acp-offline.log`. Workspace formatting passed at this checkpoint. Drop-time custody and review remain in progress.

The Opus checkpoint confirmed the explicit Cursor routes and OpenCode rejection. The Lean vendor dispatch now includes Cursor ACP as a distinct CLI driver, and the strict build passed 164 jobs. Synthetic drop-time custody tests passed for the managed process group. Follow-up work covers ACP response and option handling, plus TypeSafe CLI cancellation and duplicate request IDs. See `target/p6-cursor-vendor-alignment-lean.log` and `target/cursor-acp-drop-custody-verification/`.

### 2026-12-01 — TypeSafe CLI review closure

The bounded typed CLI parser now rejects duplicate named questions before dispatch. Synthetic loopback coverage starts a decision request, cancels it, and checks prompt exit with exactly one request. The trusted operator credential and endpoint boundary remains unchanged; workflow host registration, provider grant, and policy remain separate pending work.

Locked offline verification passed: TypeSafe CLI and wire tests (10 passed, one live test ignored; `target/typesafe-review-closure/tests.log`, exit 0), strict all-target crate Clippy (`target/typesafe-review-closure/clippy.log`, exit 0), and touched Rust file line counts below 1000 (`target/typesafe-review-closure/loc.log`, exit 0). No live provider was contacted.

### 2026-12-01 — Cursor protocol review closure

OpenCode remains deferred. The catalog contract test rejects the `opencode` selector, and the Rust production selectors and Lean vendor table contain no OpenCode entry. Cursor ACP now rejects unsupported prompt options and invalid terminal responses and bounds the update queue without blocking the response reader. The locked offline ACP and in-process suites passed 34 tests, the server fake-launcher test passed, and scoped strict Clippy passed. See `target/cursor-acp-protocol-review/`. The host-provisioned launcher remains responsible for sandboxing subprocess tools.

### 2026-12-01 — offline Cursor custody verification

The macOS offline API runner blocks the fixture's external process inspection command. The fixture now verifies release of separate process-lifetime locks held by the synthetic parent and descendant. The combined offline run passed all 29 selected tests with one live smoke skipped. Both custody tests passed five more runs each under the same network restrictions. See `target/cursor-acp-offline-custody/`. The Opus review confirmed the CLI and embedding-host boundaries and identified additional wire regressions now in progress.

The independent closeout rerun recorded exact locked offline commands and exit statuses. The 27 in-process agent tests, adapter backend selector test, server fake-launcher test, and strict Clippy for all agent and server targets passed. See `target/p6-cursor-acceptance-current/`.

### 2026-12-01 — TypeSafe duplicate map keys

The typed parser rejects duplicate asset and choice-criteria keys before dispatch and duplicate choice and score response map keys before answer validation. Public Rust map types remain the same. The offline loopback suite passed all 12 selected tests with one live smoke skipped, and strict scoped Clippy passed. See `target/typesafe-duplicate-map-keys/`.

The combined offline checkpoint passed all 36 selected tests and skipped one live smoke. It includes Cursor wire regressions for unknown initialization replies, duplicate prompt responses, mismatched session updates, queue overflow, and post-reply updates. See `target/p6-agents-offline-merged-checkpoint.log`.

The Lean TypeSafe model now requires unique request IDs as well as unique answer IDs. It proves that every accepted answer was requested with that type. A regression example rejects repeated questions paired with an extra answer. The full strict Lean build passed all 164 jobs. See `target/p6-typesafe-exact-request-model.log`.

- The aggregate offline API run exposed a standalone Cursor ACP working-directory regression. The CLI now sends the host-provisioned directory for local Cursor ACP sessions, including when the caller's `PWD` disagrees. The standalone binary suite passed all four tests with the offline runner. The aggregate API retry is under `target/p6-test-api-full-cwd-retry.log`. Focused evidence is in `target/p6-cursor-cli-cwd-offline.log`.

- The aggregate offline API retry passed, and scoped strict Clippy passed for all AI-agent library and CLI targets. See `target/p6-cursor-cli-cwd-clippy.log`.

### 2026-12-01 — closeout decisions (P6C-10)

Cursor communicates through ACP; OpenCode is deferred. Rig is a reference only. External tests use mocks and synthetic data by default; live tests require explicit opt-in. Operator-config provisioning of the server Cursor ACP launcher grant and TypeSafe workflow host registration are deferred to IMPL-07 (P6C-D4): the trusted embedding grant and standalone process configuration exist, but the production composition root remains to be wired.
