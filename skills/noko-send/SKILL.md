---
name: noko-send
description: Send an instruction to the local host and manage delegated work.
---

# noko send

Send an instruction to the single MainBot host; work can be delegated to a drone.

```text
noko send <instruction> [--topic <slug>] [--detach] [--local | --node <env>] [--workflow <id>] [--after <drone-id>]... [--working-dir <dir>] [--output text|json|jsonl]
```

`--after` accepts at most eight dependencies. `--local` and `--node` are mutually exclusive. Output defaults to text. Detached work requires a persistent host.

```sh
noko send "Summarize the project" --topic sample --output json
```

See `noko drone --skill` for work status and answers.

## Operation and exit codes

Operational commands use the configured runtime and may access the database or services. Invalid configuration or usage exits 2; execution failure exits 1; success exits 0. `noko send --skill` and recognized nested command paths followed by `--skill` print this embedded guide without config admission or runtime side effects. See `noko --skill` for global configuration and exit codes.
