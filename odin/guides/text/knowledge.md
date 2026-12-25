# noko knowledge

Keep notes and attachments in notebooks in one private store. There is no daemon and no network.
The ordinary forms use the store under HOME/.noko/nokoapp/knowledge. The explicit forms name a
store and scope.

## Commands

```text
noko knowledge add --library L --notebook N (--file PATH | --stdin) [--topic T] [--tag CLASS:VALUE]...
noko knowledge update ID --expected-revision R (--file PATH | --stdin)
noko knowledge show ID [--output text|json]
noko knowledge list [--library L] [--notebook N] [--topic T] [--category knowledge|chat-log] [--output text|json]
noko knowledge search QUERY [--topic T] [--class C] [--limit N] [--output text|json]
noko knowledge attach ID --file PATH [--media-type TYPE/SUBTYPE]
noko knowledge link SRC DST
noko knowledge find SCOPE --title TEXT
noko knowledge related SCOPE ID
noko knowledge export SCOPE ID --revision R --raw-stdout
noko knowledge read-attachment SCOPE ID --revision R --digest HEX --raw-stdout
noko knowledge create SCOPE ID CONSENT (--file ABS | --stdin) [--tag CLASS:VALUE]...
noko knowledge edit SCOPE ID CONSENT (--file ABS | --stdin) [--tag CLASS:VALUE]... [--clear-tags]
noko knowledge delete SCOPE ID CONSENT
```

## Examples

```sh
noko knowledge add --library "$LIB" --notebook "$BOOK" --file "$FILE"
noko knowledge search "$QUERY" --limit 10 --output json
```

## Notes

SCOPE is `--store ABS --library L --notebook B` and one of `--topic T` or `--topicless`.
CONSENT is `--actor user --version V --revision R --confirm VERB user ID L B (topic T|topicless) V R`;
V is the store version and R the note revision that a read printed. A stale pair changes nothing.
Markdown is at most 16 MiB and an attachment 32 MiB. See `noko knowledge --help`.
Exit 0 success, 1 failure, 2 usage.
