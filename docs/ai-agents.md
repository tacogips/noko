# AI agents

The agent runtime implements Codex (`codex`), Claude Code (`claude-code`), Cursor (`cursor` and `cursor-api`), Cursor ACP (`cursor-acp`), Kiro ACP (`kiro-acp`, D30), OpenCode ACP (`opencode-acp`), pi RPC (`pi-rpc`), Antigravity (`antigravity`), OpenAI (`openai`), Anthropic (`anthropic`), Gemini (`gemini`) and OpenRouter (`openrouter`). Backend availability depends on the installed executable, credentials and host configuration; inclusion here does not grant access.

The workflow host grants Cursor and Kiro ACP only when its operator configuration supplies a safe absolute launcher and existing absolute working directory. The grant contains models from the corresponding built-in model catalog and its catalog default; an ungranted model is not authorized. A trusted launcher must provide the necessary filesystem and network confinement. ACP launches use a restricted child environment and reject unsupported session options. OpenCode and pi also require their respective trusted host grants.

Codex provisions an isolated private `CODEX_HOME` when private-home options or a supported tool preset request it, with guarded authentication write-back. Protect agent credentials and private homes from other users; do not put secrets in workflow input or source control. Tool access is governed by the host's permissions and tool policy. Read-only policy requires an appropriately confined launcher; a configuration setting by itself is not a sandbox. Grant only the tools and workspace access required by the task.

## Workflow execution backends

An agent node selects its backend with `executionBackend`: `codex-agent`, `claude-code-agent`, `cursor-cli-agent`, `antigravity-agent`, `kiro-acp-agent`, `opencode-acp-agent`, `pi-rpc-agent`, `official/openai-sdk`, `official/anthropic-sdk` or `official/gemini-sdk`. `official/cursor-sdk` is accepted by validation but cannot run.

### Antigravity (`antigravity-agent`)

Noko runs the `agy` CLI. The executable is chosen in this order: the node's `variables.antigravityExecutable`, `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE`, `RIELA_ANTIGRAVITY_AGENT_EXECUTABLE`, then `agy` on `PATH`. Setting both environment variables to different values is an error. A step fails before launch when the executable cannot be found.

Arguments from `agentToolPolicy.additionalArguments`, `agentToolPolicy.antigravityArguments` and `variables.antigravityAdditionalArgs` are appended in that order; they are not templated. Tool policy presets cannot be enforced by this backend and are refused. Reasoning effort is passed as `--effort`.

Every antigravity step passes `--dangerously-skip-permissions`, because `agy` runs without a prompt for approval. `agentSandbox: "read-only"` adds `--sandbox` and relies on `agy` to enforce it; `workspace-write` adds `--mode accept-edits`; `danger-full-access` and an omitted `agentSandbox` add no restriction. `variables.antigravityExecutable` and the argument fields come from the workflow definition, so run only workflow definitions you trust. A run that requires Noko's own sandbox cannot use this backend.

Only the exit status of `agy` fails a step, as in Riela. A result with status `ERROR` and exit status 0 succeeds: its own response text is withheld, and the step output is the text already streamed, which may be empty.

Bots and drones cannot select `antigravity`. A persona `default_vendor` of `antigravity` is not accepted for structured turns or archetype launches, and it is not a read-only drone harness. The structured turns and every archetype except `code-task` require a tool policy preset, which this backend refuses, and Noko cannot enforce a read-only sandbox for it: read-only relies on `agy --sandbox` while every step passes `--dangerously-skip-permissions`.

## Session resume

`noko call-step` and `noko workflow-call` continue an earlier agent conversation with `--continue-session <sessionId>` or `--resume-step-exec <executionId>`. The conversation id is recorded only after a turn ends successfully, before the step's output contract is checked. A source step without a recorded id is rejected.

| Backend | Resume behavior |
|---|---|
| `codex-agent` | `thread/resume`, with the authored model, working directory, sandbox and approval policy |
| `claude-code-agent`, `antigravity-agent` | `--resume <id>` |
| `cursor-cli-agent`, `kiro-acp-agent` | ACP `session/load`; the agent must advertise `loadSession`, otherwise the step fails and no new session is started |
| `official/openai-sdk` | the id is sent as `previous_response_id` |
| `official/anthropic-sdk`, `official/gemini-sdk`, `official/cursor-sdk` | no vendor resume; nothing is sent (`official/cursor-sdk` cannot run) |
| `opencode-acp-agent`, `pi-rpc-agent` | resume is rejected |

A `codex-agent` thread started with `--ephemeral` is never recorded as resumable: Codex does not keep it, so its id is not offered to a later step. A `codex-agent` node with a tool policy preset that must be resumed, or that resumes its own earlier conversation, runs a stored thread instead.

An ACP agent that does not advertise `loadSession`, or an ephemeral Codex thread, is refused with its specific reason appended to the error (`non-retryable ACP -32602 invalid parameters: <reason>`). Only these fixed texts are surfaced; other `-32602` messages stay redacted.

### In-run session reuse

A node's `sessionPolicy` is read per step:

- `{"mode": "reuse"}` continues the conversation this step last ran in the same run (loops and revisits).
- `{"mode": "reuse", "inheritFromStepId": "<step>"}` continues the conversation of that earlier step in the same session, even across vendors (the id is handed over as-is).
- `{"mode": "new"}` or no policy starts a fresh conversation.

The conversation id is recorded after each successful turn and kept in memory for the run, keyed by session id and step id. Fanout branches and callee workflows have their own session ids, so they neither see nor change the parent's conversations. The store is cleared when the run ends, so a resumed or restarted run starts fresh, as Riela does. A step that continues a conversation omits `sessionStartPromptTemplate`. A failed turn records nothing, and an `inheritFromStepId` source with no recorded id starts a new conversation.

Limits: `pi-rpc-agent` never reports a conversation id, so reuse starts new; `opencode-acp-agent` refuses once an id exists; sandboxed agent nodes with a `sessionPolicy` are refused by the worker; `defaults.sessionPolicy` is ignored at run time, as in Riela.

### Antigravity thinking text

An Antigravity step reports its reasoning from the first non-empty of `thinking_delta` and `thought_delta`.

## Live checks

Normal API tests use mocks. Live tests contact external services and require explicit opt-in, dedicated test credentials, and the matching `NOKO_TEST_LIVE_*` flag. For example, with a key stored in kinko, the OpenRouter decisions smoke can be run as:

```sh
kinko exec --env OPENROUTER_API_KEY -- env NOKO_TEST_LIVE_OPENROUTER=1 mise run --quiet live:openrouter-decisions
```

Provider model tests use `NOKO_TEST_LIVE_OPENAI`, `NOKO_TEST_LIVE_ANTHROPIC`, `NOKO_TEST_LIVE_GEMINI`, `NOKO_TEST_LIVE_CURSOR`, or `NOKO_TEST_LIVE_OPENROUTER` as appropriate, together with the dedicated provider credential; they are ignored unless explicitly selected. Consult the individual test for its exact credential and invocation. Never run a live check without authorization.
