# Event reply sessions and recovery

A reply originates from a live Telegram, Discord or Slack source that the serve
owner has admitted. Use `--chat-replies` with `--remote-sources`,
`--source-grants` and `--runtime-environment-channel stdin`. Register the
worker as a local catalog workflow, select it in the matching event rule, and
install the independent reply grant in `BASE/events/reply-grants.json`. The grant
names the exact source, principal, channel, rule, catalog authority, workflow
sequence, digest and send operation. See the
[trusted event source configuration](eventorigins.md#chat-reply).

For example, if the configured event root is `/private/example/events`, use:

```sh
noko events serve --source-grants --remote-sources --chat-replies --runtime-environment-channel stdin
noko events list --local-root /private/example
noko events replies --local-root /private/example
```

## Register and bind a worker

Save the following as `chat-reply.json` and register it with
`noko workflow register chat-reply.json`. The first step constructs the input
for the reply step. A reply workflow can use the registered pure data steps
and has one terminal reply worker.

```json
{
  "id": "chat-reply",
  "nodes": [
    {"id":"data","kind":"plugin","pluginId":"noko/json-compose","version":"1",
     "config":{"payload":{"replyText":"{{text}}","received":true}}},
    {"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker",
     "config":{"textTemplate":"Received: {{inbox.latest.output.payload.replyText}}"}}
  ],
  "steps": [
    {"id":"data","nodeId":"data","transitions":[{"toStepId":"reply"}]},
    {"id":"reply","nodeId":"reply"}
  ]
}
```

Use the [Telegram source and credential-frame example](eventorigins-owner.md#configure-a-telegram-source)
with this rule in the `rules` array. Update the source grant's configuration
digest after saving `events.json`.

```json
{"id":"reply-inbox","source":"inbox","workflow":"chat-reply",
 "input_template":{"text":"{{event.payload.text}}"}}
```

Create `BASE/events/reply-grants.json` with mode 0600. Copy the catalog
authority and sequence from the snapshot shown by
`noko workflow catalog show chat-reply`. If the snapshot is
`AUTHORITY/chat-reply/1`, the origin is `AUTHORITY/chat-reply` and the
sequence is the number `1`. Use the revision digest that registration reports
for `workflow_sha256`. For `source_grants_sha256`, hash the exact saved bytes
of `source-grants.json` with `shasum -a 256`.

```json
{
  "version": 1,
  "grants": [{
    "owner": "local:owner",
    "source_id": "inbox",
    "source_grants_sha256": "REPLACE_WITH_SOURCE_GRANTS_SHA256",
    "account": "inbox-bot",
    "channel": "123456789",
    "rule_id": "reply-inbox",
    "catalog_origin": "REPLACE_WITH_AUTHORITY/chat-reply",
    "workflow_id": "chat-reply",
    "sequence": 1,
    "workflow_sha256": "REPLACE_WITH_WORKFLOW_SHA256",
    "capability": "telegram.inbox",
    "operation": "sendMessage"
  }]
}
```

For Discord use `discord.<source_id>` and `channel.messages.create`. For Slack
use `slack.<source_id>` and `chat.postMessage`. The reply binds the original
message from the live reader. The template controls only the reply text,
limited to 4,096 UTF-8 bytes and the platform's character cap.

## Inspect and recover

The same root holds the dispatched receipt log and a sibling
`sessions/runtime-message-log.sqlite` database. For the default local root,
`BASE` is `$HOME/.noko/nokoapp`. The writer requires private, owner-controlled
directories and database files. Directory replacement fences the old owner.
An existing SQLite database in WAL mode must be handled separately by its
operator. Reply-enabled serve refuses both an active WAL and a checkpointed
WAL-format database. Writable reopen recovers a private rollback journal
through SQLite. A live rollback transaction or hot journal can temporarily
prevent a read-only inspection.

A new receipt creates a session and reserves ownership in the same SQLite
transaction. The receipt log then records the dispatched session. Keep the private
reply witness files under `events/sources.v1` with the pending source state. If the
process stops between these operations, the next serve repairs the projection
using the matching durable session and pending source head. A log row by itself
authorizes no action. Resume, continue and rerun of reply sessions through the
generic session commands are denied. Recover them through the same serve owner
and pending head. If startup refuses a changed grant or catalog head, preserve
the armed source state, receipt log and session database for recovery.

| Reply history state | Meaning |
| --- | --- |
| `claimed` | The session is durable and an outbound attempt has not been fenced. |
| `delivered` | The single matching attempt returned a definite confirmation and the terminal transaction committed. |
| `rejected` | The platform explicitly refused the attempt, or recovery established that no attempt could have sent. |
| `dispatch_started` | The attempt is uncertain, including a lost response or interrupted confirmation save. It can remain uncertain after the session ends. |

An uncertain reply can already be visible in the original conversation. Check
there before taking any independent action. Restart and grant revocation
preserve the one-attempt fence. Retention can remove eligible confirmed
deliveries and terminal rejections after 30 days, up to a per-origin limit of
65,536 retained claims. Uncertain or still-pending rows keep their places.
Keep the event source's durable replay evidence with its receipt log and
session database when archiving them. Delivery timestamps and a dispatched
receipt cannot establish delivery on their own.
