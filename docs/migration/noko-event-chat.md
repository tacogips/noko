# Chat inputs and replies for events serve

Live chat inputs use the provider account selected by the event source. Their
first successful poll records a starting position silently. Rules receive
eligible messages from subsequent polls. A restart uses the last settled
position, and a batch waits for its matching work to settle before the position
can advance.

| Source | Read grant operation | Channels | Reply grant operation |
| --- | --- | --- | --- |
| Telegram | `getUpdates` | Exact signed decimal chat IDs | `sendMessage` |
| Discord | `channel.messages` | The exact configured channel | `channel.messages.create` |
| Slack | `conversations.history` | The exact configured channel | `chat.postMessage` |
| Matrix | `sync` | Exact joined room IDs | No reply operation |

Use a fixed HTTPS base URL on a public DNS host with normal certificate
validation. A fixed unescaped path prefix is allowed, such as
`https://discord.com/api/v10`. The base can end with one slash. API requests
use that base and the provider's fixed paths. Choose a dedicated Telegram bot
with a single updates consumer across all Noko installations and any scripts
or services that call `getUpdates`. Telegram offsets acknowledge the entire
bot feed even though Noko publishes only the chats listed in the grant.

## Configure and start the reader

Add a source and matching rules in the selected private `BASE/events/events.json`
and activate their workflows in the selected catalog. The source supplies
`base_url`, `token_env` and `cursor_path`. Discord and Slack also supply
`channel`. Discord can use `ignore_bots`, `ignore_self` and `require_mention`.
Set `bot_application_id` for the self or mention filters. Slack keeps the
original decimal timestamp for replies and bounds history pagination before
advancing. A Matrix sync with a limited timeline after the baseline holds the
settled position so a gap cannot silently discard events.

Use an owner-private, ACL-free BASE and events directory. Keep the
configuration, grants, checkpoints and locks ACL-free as well. On macOS, BASE
can sit below the local account's canonical `/Users/<name>` home when the
home's ACL consists of the standard `everyone deny delete` entry with no ACL
or inheritance flags. Leave that home ACL in place. Put BASE in a private
subdirectory and use its canonical path. Remote serve checks the walk again before polling or
applying a result, so an ACL change can stop the reader.

Use a version 2 `BASE/events/source-grants.json`. Match each live row to the
exact source ID, adapter, account, endpoint, operation and channel list.
Use the lowercase SHA-256 of the exact `events.json` bytes for
`config_sha256`. For example, a Telegram source named `inbox` with a grant for
chat `-12345` has this row after replacing the digest placeholder.

```json
{
  "version": 2,
  "grants": [
    {
      "source_id": "inbox",
      "adapter": "telegram",
      "config_sha256": "REPLACE_WITH_THE_EXACT_64_HEX_DIGEST",
      "account": "example-bot",
      "endpoint": "https://api.telegram.org",
      "operation": "getUpdates",
      "channels": ["-12345"]
    }
  ]
}
```

The serve invocation for live sources is:

```sh
noko events serve --source-grants --remote-sources --runtime-environment-channel stdin
```

Supply the initial runtime environment frame over stdin with the credential
value at the source's `token_env` slot, alongside the values for any other
admitted sources. Keep credential values out of command arguments, grants,
workflow input and logs. Read-only and dry-run modes leave upstream feeds
untouched.

## Allow a reply

When the operator grants an inbound reply worker, start serve with
`--chat-replies` as well. Place the separate reply grant in
`BASE/events/reply-grants.json`. It binds the owner, live source grant,
account, channel, rule and exact active workflow revision to the reply
operation in the table. A workflow supplies only the reply text. The connector
sends to the authenticated source channel in reply to the original message.
Telegram uses `reply_to_message_id`, Discord uses `message_reference`, and
Slack uses the exact message timestamp as `thread_ts`.

Reply text must be nonblank UTF-8 and at most 4,096 bytes. Discord also
limits text to 2,000 Unicode characters. The connector sends a single POST
for the authorized effect attempt. An incomplete or ambiguous result can
leave that attempt uncertain for inspection.

The complete serve-side grant, runtime frame and receipt rules are in the
[native event origins design](eventorigins.md).
