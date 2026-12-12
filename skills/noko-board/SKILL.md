---
name: noko-board
description: Manage board tasks, folders, projects, and their relationships.
---

# noko board

```text
noko board list [--parent <id> | --topic <slug>] [--status <status>] [--output text|json]
noko board show <id> [--output text|json]
noko board create --title <title> (--parent <id> | --topic <slug>) [--kind task|folder|project] [--status <status>]
noko board move <id> (--parent <id> | --root)
noko board locate <id> --parent <id>
noko board unlocate <id> --parent <id>
noko board status <id> <status> --expected-revision <number>
noko board comment <id> --body <text> [--reply-to <id>]
noko board promote <id>
noko board link <id> (--drone <id> | --note <id>)
noko board view <id> [--output text|json]
```

Status updates require the expected revision to protect against concurrent changes.

```sh
noko board create --title "Review" --topic sample --kind task
noko board list --topic sample --output json
```

See `noko knowledge --skill` for linked notes.

## Operation and exit codes

Operational commands use the configured runtime and may access the database or services. Invalid configuration or usage exits 2; execution failure exits 1; success exits 0. `noko board --skill` and recognized nested command paths followed by `--skill` print this embedded guide without config admission or runtime side effects. See `noko --skill` for global configuration and exit codes.
