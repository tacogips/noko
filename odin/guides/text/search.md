# noko search

Search committed local stores that you name: a work board topic and one note scope. Nothing else
is read, written or contacted.

## Commands

```text
noko search [--board DIR --board-topic SLUG] [--knowledge DIR (--note-scope LIB BOOK TOPIC | --note-scope-none LIB BOOK)] [--scope all|tasks|comments|notes] [--mode literal|word] [--limit N] [--output text|json] [--] QUERY...
```

## Examples

```sh
noko search --board "$BOARD" --board-topic "$TOPIC" --scope tasks "$QUERY"
```

## Notes

A source is required when the scope needs it. `--topic NAME`, `--topicless`, `--library`,
`--notebook` and `--class` narrow the result and grant nothing. N is 1 to 50, default 20.
See `noko search --help`. Exit 0 results, possibly none, 1 failure, 2 usage.
For a persistent index see `noko help search-index`.
