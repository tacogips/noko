# noko connector

Install and call versioned local connectors. The local host is read-only and offline. It serves
the document detect and convert operations and PDF info. Results are untrusted data.

## Commands

```text
noko connector list
noko connector google-service --help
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
noko connector google-service projects.list --account cloud-read --grant projects.list
noko connector google-service projects.get --account cloud-read --grant projects.get --project demo-project
noko connector google-service services.list --account cloud-read --grant services.list --project 123456789
```

## Notes

Only `activate` takes `--authorize-read`: it grants one file read until TIME, written as
YYYY-MM-DDTHH:MM:SSZ. Each call prints one JSON object. See `noko connector --help`.
Exit 0 ok, 1 failure, 2 usage or refusal, 3 stale generation or existing store, 4 unknown write,
130 cancelled. See also `noko help document`.

Google Service uses the network and requires an explicit account and exact operation grant.
Set up the reader with
`noko google auth login --account cloud-read --service google-service:reader --no-browser --timeout 300`.
For writer setup, use `--account cloud-write --service google-service:writer` with the same
browser and timeout flags. Finish in the running command. If it expires, rerun login and
use the fresh sign-in link. Never paste a callback URL.

`services.list` lists enabled services only, using a project number. Use independently
granted `projects.get` to find the number in `projects/N`. Use `services.get` to check a
named service, including disabled state. A missing list entry does not prove it is disabled.

Planned mutation syntax requires a separate confirmation. The operation help identifies
which commands are available in this build:

```sh
noko connector google-service services.enable --account cloud-write --grant services.enable --project 123456789 --service api.example --plan
noko connector google-service services.enable --account cloud-write --grant services.enable --project 123456789 --service api.example --apply "$ID" --confirm "$DIGEST"
noko connector google-service services.enable --account cloud-write --grant services.enable --status "$ID"
noko connector google-service keys.create --account cloud-write --grant keys.create --project 123456789 --service api.example --plan
```

Use the ID and digest from the reviewed preview and keep the same account and target.
Status takes the ID and uses the saved target. Workflow planning uses `--plan --snapshot SNAPSHOT --step STEP`.
