# noko connector

Install and call versioned local connectors. The host is read-only, local and offline: it serves
the document detect and convert operations and PDF info. Results are untrusted data.

## Commands

```text
noko connector list
noko connector create --store ABS
noko connector install --store ABS --store-id HEX --operation ID --release N --generation G --pin HEX
noko connector inspect --store ABS --store-id HEX --operation ID
noko connector activate --store ABS --store-id HEX --operation ID --generation G --pin HEX --authorize-read --directory ABS --file LEAF --content-digest HEX --expires TIME
noko connector resolve --store ABS --store-id HEX --operation ID --generation G --pin HEX --directory ABS --file LEAF
noko connector invoke --store ABS --store-id HEX --operation ID --generation G --pin HEX --directory ABS --file LEAF
noko connector revoke --store ABS --store-id HEX --operation ID --generation G --pin HEX
noko connector remove --store ABS --store-id HEX --operation ID --generation G --pin HEX
noko connector upgrade --store ABS --store-id HEX --operation ID --generation G --pin HEX --release N --new-pin HEX
```

## Examples

```sh
noko connector list
noko connector create --store "$STORE"
```

## Notes

Only `activate` takes `--authorize-read`: it grants one file read until TIME, written as
YYYY-MM-DDTHH:MM:SSZ. Each call prints one JSON object. See `noko connector --help`.
Exit 0 ok, 1 failure, 2 usage or refusal, 3 stale generation or existing store, 4 unknown write,
130 cancelled. See also `noko help document`.
