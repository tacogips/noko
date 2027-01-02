# Operating the native event source owner

Enable remote acquisition only for adapters included in the installed Noko
build. Each source needs an active workflow in the selected local catalog, a
matching rule, a private version 2 source grant, and an initial credential
frame. Version 1 and `--source-grants` alone continue to serve recorded and
file-watch sources.

## Configure a Telegram source

Use a dedicated bot for this feed. Telegram's offset acknowledges updates
for the entire bot. The owner locks the bot and endpoint under the private
base directory. Coordinate exclusive use of the bot across installations.

Register a workflow from your selected private catalog. For a minimal local
workflow, save this as `inbox-flow.json` in the catalog's input directory.

```json
{"format":"noko-local-v1","id":"inbox-flow","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"Received"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}
```

```sh
noko workflow register inbox-flow.json
```

Save this as `BASE/events/events.json`, where `BASE` is the private owner
root selected through the usual events configuration.

```json
{
  "sources": [{
    "id":"inbox",
    "kind":"telegram",
    "base_url":"https://api.telegram.org",
    "token_env":"INBOX_BOT_TOKEN",
    "cursor_path":"inbox.cursor"
  }],
  "rules":[{
    "id":"inbox-flow",
    "source":"inbox",
    "workflow":"inbox-flow",
    "input_template":{}
  }]
}
```

Save `BASE/events/source-grants.json` beside it. Replace the digest placeholder
with the lowercase SHA-256 of the exact saved `events.json` bytes. Keep the
files private and the directory owned by the serving account.

```json
{
  "version":2,
  "grants":[{
    "source_id":"inbox",
    "adapter":"telegram",
    "config_sha256":"REPLACE_WITH_64_LOWERCASE_HEX_DIGITS",
    "account":"inbox-bot",
    "endpoint":"https://api.telegram.org",
    "operation":"getUpdates",
    "channels":["123456789"]
  }]
}
```

Deliver one complete, newline-terminated frame on stdin within 30 seconds.
The value below is a placeholder for the bot credential. Keep the frame
in a credential manager or a direct private pipe.

```json
{"generation":1,"values":{"INBOX_BOT_TOKEN":"BOT_NUMBER:REDACTED_VALUE"}}
```

```sh
noko events serve --source-grants --remote-sources --runtime-environment-channel stdin
```

EOF after the complete frame retains the snapshot. On an open control channel,
a later generation naming an admitted slot revokes the corresponding reader.
Use `null` to revoke explicitly. Restart with a fresh grant and frame to
resume after revocation. A changed principal or credential fingerprint
requires a fresh binding. Use a distinct source ID when changing the
physical binding. `--dry-run` validates configuration and authority without
reading credentials or contacting providers.

### Other readers

- Discord uses `channel.messages` and its configured singleton channel.
  Slack uses `conversations.history` and its configured singleton channel.
  Matrix uses `sync` and an explicit list of exact room IDs.
- Webhooky relay uses a grant with `channels: []` and an explicit operation.
  The source sets `network: true`, a single `fetch_uuid`, and the official
  `webhooky/relay` hook. Supply `WEBHOOKY_BASE_URL`, `WEBHOOKY_API_KEY` and
  `WEBHOOKY_API_SECRET` in the same initial frame. The base URL must equal
  the grant endpoint. Use `relay.stream` for the authenticated stock
  stream. Use `relay.verify` with a compatible signed feed and a private
  pinned registration whose hash, scope and original sender's numeric Host
  are in the grant. A relay reconnect can leave a gap when the server
  does not redeliver missed frames.
- Add `--chat-replies` only when the independent reply grant, worker and
  session support are installed. A source grant alone authorizes observation
  and local rule dispatch.

## Inspect and recover

The first polling baseline is silent. Later positions settle only after the
admitted page and its rule receipts are durable. An interrupted Telegram
bootstrap can leave an unresolved baseline attempt. Investigate that attempt
before provisioning a distinct source binding. A later interrupted page
resumes its pending head before fetching again.

Inspect receipts with `noko events list --help` or `noko events list`. A
dispatch receipt describes rule execution. Reply delivery has its own read
surface through `noko events replies --local-root BASE` in builds that
include the reply owner.

The source reservation persists with its state so a manual or listener offer
cannot mistake an armed pending receipt for a replay. Stop the owner before
archiving the receipt log. Keep the private `sources.v1` state and its seen
index. Keep the exact receipt generation referenced by any armed pending
head available for recovery. A completed archive can rotate the log while
the surviving index suppresses trusted overlap. Saturation holds the
position and requires operator attention.
