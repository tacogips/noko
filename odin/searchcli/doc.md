# searchcli

`noko search` searches committed stores that the caller names. It reads only.
It does not write, use the network, read ambient credentials or keep a cache.

## Contract

- Scopes: `tasks`, `comments`, `notes` (alias `knowledge`), `all` (union).
- Filters: `--topic NAME`, `--topicless`, and for notes `--library`, `--notebook`
  and repeatable `--class`. An unknown topic returns no rows.
- Modes: `literal` (case-sensitive containment) and `word`.
- `--limit` is 1..50 (default 20). Snippets are at most 200 scalars.
- Output: `--output json|text`. Rows are ordered deterministically and ranked
  from one. Control, C1 and bidi characters are escaped in both formats.
- Exit codes: 0 success, 1 operational failure, 2 usage.

## Single index

Every invocation builds exactly one in-memory Hako index from all selected
sources. Scores from different indexes are never merged.

## Authority

Authority (which topics and libraries the caller may read) is separate from
request filters. A filter can narrow what is returned; it never widens
authority. Authority is injectable through `Host` so tests can revoke it
between phases.

## Fail closed

The command holds shared non-blocking locks on the store directories and
pins each image file (dev, inode, size, version and, for the board, the
state digest). It rechecks before publishing. A busy, missing, corrupt,
aliased, swapped, stale, partial or cancelled source yields a failure and
no rows.

## Limits

- Same-inode in-place content edits that keep size and version are not detected.
- Paths must be canonical because symlink components are refused.
- Historical relevance scoring (Jev) and research are out of scope.
