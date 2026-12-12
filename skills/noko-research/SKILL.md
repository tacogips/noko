---
name: noko-research
description: Ask research questions and manage research threads.
---

# noko research

```text
noko research [ask] <question> [--topic <slug>] [--thread <ref>] [--output text|json|jsonl]
noko research show <thread> [--output text|json|jsonl]
noko research close <thread>
noko research promote <thread> --title <title>
```

A question is one argument; quote questions containing spaces. Use `--thread` to continue a thread and `promote` to create a titled result.

```sh
noko research "What changed?" --topic sample --output json
```

See `noko knowledge --skill` for the knowledge store.

## Operation and exit codes

Operational commands use the configured runtime and may access the database or services. Invalid configuration or usage exits 2; execution failure exits 1; success exits 0. `noko research --skill` and recognized nested command paths followed by `--skill` print this embedded guide without config admission or runtime side effects. See `noko --skill` for global configuration and exit codes.
