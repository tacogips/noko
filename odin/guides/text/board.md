# noko board

Edit and read the default local work board under HOME. It is the short spelling of the same board
as `noko work`. TOPIC is SLUG or topic:SLUG and LANE is a status name. Nothing is fetched,
contacted or opened.

## Commands

```text
noko board create --title T (--topic TOPIC | --parent ID) [--kind task|folder|project] [--status LANE]
noko board move ID (--parent ID | --root)
noko board locate ID --parent ID
noko board unlocate ID --parent ID
noko board status ID LANE --expected-revision R
noko board comment ID --body TEXT [--reply-to COMMENT]
noko board promote COMMENT
noko board list [--topic TOPIC | --parent ID] [--status LANE] [--output text|json]
noko board show ID [--output text|json]
noko board view (ID | topic:SLUG) [--output text|json]
noko board link --store DIR --topic topic:SLUG ID (--drone TARGET | --note TARGET) --profile local --target local --operation noko.work.link --write --expected VERSION --request HEX --signature HEX
```

## Examples

```sh
noko board create --title "Review the parser" --topic "$TOPIC"
noko board list --topic "$TOPIC" --output json
```

## Notes

Writes change only the board store. `link` needs the explicit edit grants of `noko work`, and `list`
and `show` also accept `--store DIR --topic topic:SLUG`. All forms are printed by
`noko board --help`. Exit 0 success, 1 failure, 2 usage. See `noko help work`.
