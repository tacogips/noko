# noko search-index

Build and query a persistent search index of the committed stores you name. Plain `noko search`
never reads or writes it.

## Commands

```text
noko search-index rebuild --index DIR [STORES] [--output text|json]
noko search-index sync --index DIR [STORES] [--output text|json]
noko search-index status --index DIR [STORES] [--output text|json]
noko search-index query --index DIR [STORES] [OPTIONS] [--] QUERY...
```

## Examples

```sh
noko search-index rebuild --index "$INDEX" --board "$BOARD" --board-topic "$TOPIC"
noko search-index query --index "$INDEX" --board "$BOARD" --board-topic "$TOPIC" "$QUERY"
```

## Notes

STORES and OPTIONS are those of `noko search` (`noko search --help`). DIR is private (0700) and not one of the stores.
Only `rebuild` and `sync` write. `query` needs a fresh index and never syncs by itself.
See `noko search-index --help`. Exit 0 success, 1 failure, 2 usage.
