---
name: noko-knowledge
description: Manage notes and attachments in libraries and notebooks.
---

# noko knowledge

```text
noko knowledge add --library <name> --notebook <name> (--file <path> | --stdin) [--topic <slug>] [--tag <class:value>]...
noko knowledge show <id> [--output text|json]
noko knowledge list [--library <name>] [--notebook <name>] [--topic <slug>] [--category knowledge|chat-log] [--output text|json]
noko knowledge search <query> [--topic <slug>] [--class <class>] [--limit <number>] [--output text|json]
noko knowledge link <source-id> <target-id>
noko knowledge attach <id> --file <path> [--media-type <type>]
noko knowledge update <id> (--file <path> | --stdin) --expected-revision <number>
```

Tags use nonempty `class:value` pairs; the `chat-log` class is reserved. Updates require the expected revision.

```sh
noko knowledge add --library work --notebook notes --file note.md --tag topic:sample
noko knowledge list --library work --output json
```

See `noko search --skill` for cross-store search.

## Operation and exit codes

Operational commands use the configured runtime and may access the database or services. Invalid configuration or usage exits 2; execution failure exits 1; success exits 0. `noko knowledge --skill` and recognized nested command paths followed by `--skill` print this embedded guide without config admission or runtime side effects. See `noko --skill` for global configuration and exit codes.
