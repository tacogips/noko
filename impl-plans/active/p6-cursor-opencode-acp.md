# Cursor ACP Integration

**Status**: In Progress
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` §5; `impl-plans/active/p6-plugin-host-catalog.md` P6-4. The owner selected ACP for Cursor and deferred OpenCode.
**Created**: 2026-12-01
**Last Updated**: 2026-12-01

## Scope and deliverables

Use the official `agent acp` stdio entry point through existing ACP and process custody. Support trusted backend selection and visible worker text with explicit host confinement and bounded initialization, session creation, prompt, updates and cancellation. Preserve existing callers; reject arbitrary authored tools and configuration. No live providers, credentials, or network in tests.

## Tasks and completion criteria

- [x] Implement scoped integration with safe permission handling and subprocess custody. Evidence: `target/cursor-acp-protocol-review/agent-tests.log` and `target/cursor-acp-drop-custody-verification/acp-external-tests-final.log`.
- [x] Exercise fake ACP subprocesses and compatibility with existing callers offline. Evidence: `target/phase6-cursor-verification/agent-tests-final.log` and `target/p6-current-standalone-acp-offline.log`.
- [x] Record verification and remaining catalog, CLI and Lean wiring. Evidence: `target/cursor-acp-provisioning/factory-test.log`, `target/p6-cursor-vendor-alignment-lean.log`; production composition is deferred below.

## Progress log

### 2026-12-01

Owner selected ACP-first integration, superseding the previous local SDK-only direction. Implementation and verification in progress.

### 2026-12-01 — implementation continuation

Added opt-in trusted ACP selectors and host-provisioned launcher integration, preserving the existing Cursor CLI selector. Fake subprocess coverage exercises both backends, text, permission denial, cancellation and late updates. The ACP executor accepts one prompt per session and requires an externally supplied confinement launcher. Agent package final-source tests and strict Clippy passed; independent verification is in progress. Production launcher provisioning and catalog, CLI and Lean wiring remain open; drop-time descendant cleanup remains unverified. The ingress barrier tracks actual outbound request IDs and rejects unsolicited or duplicate responses; final independent verification is pending.

Independent final-source locked offline fake ACP tests passed 3/3 (exit 0, `target/acp-external-check/test-final3.log`); combined agents and adapter all-target strict Clippy passed (exit 0, `target/acp-external-check/clippy-final3.log`). The external host confinement and production wiring remain incomplete, so the overall task remains in progress.

### 2026-12-01 — Cursor host continuation

Removed active OpenCode selectors and registration; OpenCode remains deferred. A trusted embedding host can supply the Cursor ACP launcher and working directory through the workflow-bound SDK worker grant. The worker returns bounded text and denies a missing launcher. Existing Cursor CLI selection remains unchanged. The default server denies execution without a grant from a trusted embedding host. The standalone CLI accepts a trusted confined launcher and exact working directory from operator configuration. The ACP grant requires no HTTP credential or model.

Offline locked verification passed: agent fake ACP and compatibility tests (15 tests, exit 0, `target/phase6-cursor-verification/agent-tests-final.log`), server fake subprocess (1 test, exit 0, `target/phase6-cursor-verification/server-cursor.log`), catalog grant denial (1 test, exit 0, `target/phase6-cursor-verification/server-grant.log`), adapter selection (1 test, exit 0, `target/phase6-cursor-verification/adapter.log`), and Lean policy build (exit 0, `target/phase6-cursor-lean/build.log`). No provider was contacted. Production provisioning and standalone CLI launcher integration remain open.

### 2026-12-01 — standalone provisioning continuation

The standalone CLI accepts a trusted, independently confined Cursor launcher and exact working directory through process-level configuration; absent configuration continues to deny Cursor ACP. The Phase 6 factory accepts a workflow-bound ACP grant without an HTTP credential or model. The launcher retains responsibility for filesystem and network confinement, while the existing executor clears the child environment and owns the process group. OpenCode remains deferred.

Locked offline fake-subprocess checks passed for the actual CLI (`target/cursor-acp-provisioning/cli-test.log`), Phase 6 factory (`target/cursor-acp-provisioning/factory-test.log`), grant (`target/cursor-acp-provisioning/grant-test.log`), and host (`target/cursor-acp-provisioning/host-test.log`), each exit 0. Scoped strict Clippy passed, exit 0 (`target/cursor-acp-provisioning/clippy.log`). No real agent or provider was used. Broader integration and drop-time descendant cleanup remain outside this continuation; the plan remains in progress.

### 2026-12-01 — process custody continuation

Retained process-group ownership across cancellation of asynchronous close, so a later close or session drop can still terminate the group. Removed the unused OpenCode ACP backend variant; OpenCode remains deferred. Added local synthetic fixture coverage for dropping an open session and for dropping it after interruption of close during group termination. Locked offline ACP integration tests passed 5/5 (exit 0, `target/cursor-acp-drop-custody-verification/acp-external-tests-final.log`); scoped strict Clippy passed (exit 0, `target/cursor-acp-drop-custody-verification/clippy.log`). The trusted launcher remains responsible for filesystem and network confinement, including detached descendants outside the owned process group.

Final-source locked offline standalone CLI, catalog factory, and ACP grant regression checks each passed (exit 0; logs `target/cursor-acp-drop-custody-verification/cli.log`, `target/cursor-acp-drop-custody-verification/factory.log`, and `target/cursor-acp-drop-custody-verification/grant.log`).

### 2026-12-01 — ACP protocol review continuation

Required recognized ACP stop reasons and rejected unsupported session options before launching. Non-success stop reasons now settle pending tools as failed. The SDK worker no longer asserts a no-tools preset for Cursor: ACP permission requests are denied, while the trusted launcher remains responsible for confinement. The bounded update queue fails closed on overflow without blocking the response reader; process-group custody is unchanged. OpenCode remains deferred.

Final-source locked offline verification passed: fake ACP and in-process settlement tests (34 tests, exit 0, `target/cursor-acp-protocol-review/agent-tests.log`), SDK worker fake launcher (1 test, exit 0, `target/cursor-acp-protocol-review/server-test.log`), and scoped strict Clippy (exit 0, `target/cursor-acp-protocol-review/clippy.log`). No real provider was used. The overall plan remains in progress.

### 2026-12-01 — closeout decisions (P6C-10)

Cursor communicates through ACP; OpenCode is deferred. Rig is a reference only. External tests use mocks and synthetic data by default, with live tests opt-in. Operator-config provisioning of the server launcher grant and TypeSafe workflow host registration are deferred to IMPL-07 (P6C-D4), alongside the composition root. The standalone CLI process configuration and trusted embedding grant described above are already available; the launcher owns confinement.
