---
name: noko-search
description: Search knowledge and tasks across scopes.
---

# noko search

```text
noko search <query> [--scope all|knowledge|tasks] [--topic <slug>] [--class <tag-class>]... [--limit 1..=50] [--jev-filter] [--jev-threshold 0..=1] [--jev-mode noul|score] [--output text|json]
```

Query words are joined with spaces. Use `--` to end option scanning when query words begin with a dash. Defaults are scope `all`, limit 20, threshold 0.65, mode `noul`, and text output. `--jev-filter` requires a configured provider; `--class` can be repeated.

```sh
noko search "release notes" --scope knowledge --limit 10 --output json
noko search -- --literal-query
```

See `noko knowledge --skill` and `noko board --skill` for the underlying stores.

## Operation and exit codes

Operational commands use the configured runtime and may access the database or services. Invalid configuration or usage exits 2; execution failure exits 1; success exits 0. `noko search --skill` and recognized nested command paths followed by `--skill` print this embedded guide without config admission or runtime side effects. See `noko --skill` for global configuration and exit codes.
