# noko drone

Follow and control delegated agents. The store-less forms act on drones started by `noko send`.
The forms with `--store` act on tasks delegated over one private board and topic policy.

## Commands

```text
noko drone list [--topic SLUG] [--status STATUS] [--output text|json]
noko drone status ID [--follow] [--output text|json]
noko drone cancel ID [--output text|json]
noko drone list --store DIR --topics DIR --bot B --topic topic:SLUG [--phase PHASE] [--after T] [--json]
noko drone status --store DIR --topics DIR --bot B --topic topic:SLUG --task T --name NAME [--json]
noko drone monitor --store DIR --topics DIR --bot B --topic topic:SLUG --task T --name NAME --attempt A --epoch E [--json]
noko drone answer --store DIR --topics DIR --bot B --topic topic:SLUG --task T --name NAME EDIT [--json]
noko drone cancel --store DIR --topics DIR --bot B --topic topic:SLUG --task T --name NAME EDIT [--json]
noko drone approve PROPOSAL_ID [--reject] [--store DIR] [--json]
```

## Examples

```sh
noko drone list --status running --output json
noko drone status "$ID" --follow
```

## Notes

EDIT of `answer` and `cancel` on a board is `--profile local --target local
--operation noko.drone.ACTION --write --expected VERSION --request HEX --signature HEX`; the request
is signed offline and no private key is read. `noko drone --help` prints every form.
Remote workers are not supported. Exit 0 success, 1 failure, 2 usage.
See `noko help send` and `noko help specialist`.
