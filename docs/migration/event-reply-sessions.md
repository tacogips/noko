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
transaction. The receipt log then records the dispatched session. If the
process stops between these operations, the next serve repairs the projection
using the matching durable session and pending source head. A log row by itself
authorizes no action. Resume, continue and rerun of reply sessions through the
generic session commands are denied. Recover them through the same serve owner
and pending head.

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
