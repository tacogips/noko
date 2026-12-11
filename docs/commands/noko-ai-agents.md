# noko-ai-agents

Multi-vendor AI agent CLI and ACP host.

**Tier:** standalone.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

NOKO-prefixed variables referenced by this binary or its integration family include: `NOKO_AGENT_BACKEND`, `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE`, `NOKO_CLAUDE_CODE_AGENT_EXECUTABLE`, `NOKO_CODEX_AGENT_EXECUTABLE`, `NOKO_CURSOR_ACP_CONFINED_LAUNCHER`, `NOKO_CURSOR_ACP_WORKING_DIR`, `NOKO_CURSOR_CLI_AGENT_EXECUTABLE`, `NOKO_EXECUTION_INDEX`, `NOKO_KIRO_ACP_CONFINED_LAUNCHER`, `NOKO_KIRO_ACP_WORKING_DIR`, `NOKO_NODE_ID`, `NOKO_OPENCODE_ACP_CONFINED_LAUNCHER`, `NOKO_OPENCODE_ACP_CREDENTIAL_ENV`, `NOKO_OPENCODE_ACP_WORKING_DIR`, `NOKO_PI_RPC_CONFINED_LAUNCHER`, `NOKO_PI_RPC_WORKING_DIR`, `NOKO_SESSION_ID`, `NOKO_STEP_ID`, `NOKO_WORKFLOW_ID`. Availability depends on the operation.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-ai-agents
```

```text
Usage: noko-ai-agents <server|client|readiness|models|subscription-usage|transcribe|decide> [options]
```

## Plugin command

The catalog does not associate this executable with a plugin manifest declaring a `[[commands]]` entry for it.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
