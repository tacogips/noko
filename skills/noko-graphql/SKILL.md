---
name: noko-graphql
description: Use the shared GraphQL and session command interface.
---

# noko graphql

`noko graphql` uses the same parser and behavior as `noko gql`.

```text
noko graphql <route> [arguments] [options]
```

- `schema`: print the schema.
- `execute` and `document`: execute a document using exactly one of `--query`, `--document`, `--query-file`, or `--document-file`; optional `--operation-name` and `--variables` JSON object.
- `session`, `inspect-session`, `workflow-session`, `session-health`, and `session-progress`: take a session ID and optional `--output json|jsonl|text`; `session-progress` also accepts `--include-children`.
- `manager-session`: takes a manager session ID and optional `--output json|text`.
- `send-manager-message`: requires `--workflow`, `--execution`, and exactly one of `--message` or `--message-file`. Optional `--actions`, `--attachments`, `--idempotency-key`, `--manager-session-id`, `--manager-node-exec-id`, and `--output json|text`. `--message` accepts literal dash-prefixed text, including `--skill`.
- `replay-communication`, `retry-communication-delivery`, and `retry-communication`: require `--workflow`, `--execution`, and exactly one communication ID, either positional or `--communication-id`; optional `--reason`, `--idempotency-key`, `--manager-session-id`, and `--output json|text`.

Examples: `noko graphql schema`, `noko graphql session SESSION_ID --output json`, `noko graphql send-manager-message --workflow example --execution EXECUTION_ID --message 'hello'`. See `noko gql --skill` for the other command name.

## Configuration and exit status

Operational commands use `~/.config/noko/config.toml` (or `$XDG_CONFIG_HOME/noko/config.toml`) and may access configured storage or services. Invalid configuration fails admission with exit 2. `noko graphql --skill` and recognized nested `--skill` requests print this skill without config admission or runtime side effects. Exit 0 means success, 2 means invalid usage or configuration, and 1 generally means an operational failure; command or child execution can return a more specific status. See `noko --skill` for global conventions.
