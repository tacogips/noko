---
name: noko-search
description: Search knowledge and tasks across scopes.
---

# noko search

```text
noko search <query> [--scope all|knowledge|tasks] [--topic <slug>] [--class <tag-class>]... [--limit 1..=50] [--jev-filter] [--jev-threshold 0..=1] [--jev-mode noul|score] [--output text|json]
noko search index [--output text|json]
noko search reindex [--allow-omitted-sources] [--output text|json]
noko search status [--output text|json]
```

Query words are joined with spaces. Use `--` to search literally for a query starting with `index`, `reindex`, `status`, or a dash. Put query options before `--`. Defaults are scope `all`, limit 20, threshold 0.65, mode `noul`, and text output. `--jev-filter` requires a configured provider; `--class` can be repeated.

Use `index` to synchronize local stores, `reindex` to rebuild the index, and `status` to inspect it. Reindexing requires `--allow-omitted-sources` when previously enrolled sources are omitted.

```sh
noko search "release notes" --scope knowledge --limit 10 --output json
noko search --output json -- index
noko search -- --literal-query
noko search index --output json
noko search reindex --allow-omitted-sources
noko search status
```

See `noko knowledge --skill` and `noko board --skill` for the underlying stores.

## Operation and exit codes

Operational commands use the configured runtime and may access the database or services. Invalid configuration or usage exits 2; execution failure exits 1; success exits 0. `noko search --skill` and recognized nested command paths followed by `--skill` print this embedded guide without config admission or runtime side effects. See `noko --skill` for global configuration and exit codes.
