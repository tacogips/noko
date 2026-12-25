# noko gc

Report which expired local storage a sweep would take: results, messages and logs. This build
removes nothing in any mode.

## Commands

```text
noko gc [--scope user|project|all] [--working-dir PATH] [--dry-run] [--output text|json]
noko gc [--results-max-age-days N] [--results-max-total-bytes N] [--messages-max-age-days N] [--messages-max-total-bytes N] [--logs-max-age-days N] [--logs-max-total-bytes N]
```

## Examples

```sh
noko gc --dry-run --output json
noko gc --scope user --logs-max-age-days 30
```

## Notes

The default scope is all and the default output is JSON. See `noko gc --help`.
Exit 0 when every target completed, 1 for a failed target or output, 2 for usage or invalid policy.
To compact stores see `noko help storage`.
