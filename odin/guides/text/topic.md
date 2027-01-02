# noko topic

Manage the topics of one bot and their policy in a private store.

## Commands

```text
noko topic list --output text|json
noko topic show SLUG
noko topic create SLUG [--repo PATH | --project [PATH]] [--sync-mode bundle|presynced] [POLICY]
noko topic set-policy SLUG [--sync-mode bundle|presynced] [POLICY]
noko topic list --store DIR --bot B [--output text|json]
noko topic show --store DIR --bot B --topic topic:SLUG [--output text|json]
noko topic activity --store DIR --bot B --topic topic:SLUG --cursor B/topic:SLUG/AFTER --limit N [--output text|json]
noko topic create --store DIR --bot B --topic topic:SLUG --title TEXT --order V [POLICY] WRITE
noko topic set-policy --store DIR --bot B --topic topic:SLUG [POLICY] WRITE
noko topic rename --store DIR --bot B --topic topic:SLUG --title TEXT WRITE
noko topic reorder --store DIR --bot B --topic topic:SLUG --order V --index I WRITE
noko topic pin --store DIR --bot B --topic topic:SLUG --order V WRITE
noko topic unpin --store DIR --bot B --topic topic:SLUG --order V WRITE
noko topic pause|resume|settle|archive --store DIR --bot B --topic topic:SLUG WRITE
noko topic snooze --store DIR --bot B --topic topic:SLUG --until T WRITE
```

## Examples

```sh
noko topic list --store "$DIR" --bot "$BOT" --output json
noko topic show --store "$DIR" --bot "$BOT" --topic topic:general
```

## Notes

The forms without `--store` use the default store. WRITE is
`--profile local --target local --operation noko.topic.ACTION --write --expected R`, where R is the
revision that `show` printed, zero for `create`. V is the order version returned by the last create,
reorder, pin or unpin. POLICY is
`[--allow-delegate-tag TAG]... [--allow-node ENV]... [--local-only] [--preferred-workflow ID]...`.
SLUG may replace `--topic` in a complete create, show or set-policy. Settings grant no launch.
`noko topic --help` lists the actions and `noko topic create --help` prints one.
Exit 0 success, 1 denied or failed, 2 usage or missing consent.
