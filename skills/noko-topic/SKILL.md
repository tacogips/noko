---
name: noko-topic
description: Create and inspect topics and their delegation policies.
---

# noko topic

```text
noko topic list [--output text|json]
noko topic show <slug>
noko topic create <slug> [--repo <path> | --project [<path>]] [policy options]
noko topic set-policy <slug> [policy options]
```

Policy options are repeatable `--allow-delegate-tag <tag>`, `--allow-node <env>`, and `--preferred-workflow <id>`, plus `--local-only` and `--sync-mode bundle|presynced`. Local-only excludes allowed nodes. Creating with a sync mode requires a repository. `set-policy` replaces tags, nodes, and preferred workflows; an omitted sync mode is retained.

```sh
noko topic create sample --repo . --preferred-workflow review
noko topic show sample
```

See `noko send --skill` to send work to a topic.

## Operation and exit codes

Operational commands use the configured runtime and may access the database or services. Invalid configuration or usage exits 2; execution failure exits 1; success exits 0. `noko topic --skill` and recognized nested command paths followed by `--skill` print this embedded guide without config admission or runtime side effects. See `noko --skill` for global configuration and exit codes.
