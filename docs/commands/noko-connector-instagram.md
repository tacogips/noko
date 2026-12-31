# Instagram native connector

Use `noko connector instagram --help --operations` for the canonical
operation names, exact grants and bounds. Use
`noko connector instagram OP --help --operation` for one operation.
Word selectors such as `media list` still require the canonical
`--grant media.list`.

## Accounts and rights

Choose an explicit `--account` alias and `--login facebook` or
`--login instagram`. The hosts are `graph.facebook.com` and
`graph.instagram.com` respectively, both on Graph API v26.0.
`--target-account` identifies the provider account independently of the
local alias. The account, login, operation, target and file root must be
allowed by the installed policy. Resource-specific requests also check the
owner's exact policy target.

The shared account commands accept `--role facebook:reader`,
`facebook:writer`, `reader`, `writer`, `oembed` or `webhook`.
Account provisioning requires an installed private login channel that
verifies the provider identity, client and scopes. The local host can open
existing bound credentials. Refresh requires an installed provider refresh
callback. Use `config validate` and `doctor --offline` to check local
operation configuration. These checks perform no remote authorization.

```sh
noko connector instagram media.list --account ir --grant media.list \
  --login instagram --target-account 123 --limit 2
```

Pass the returned `paging.cursors.after` with `--after` or `--cursor`
to request another page. Message paging is nested inside the conversation
projection. Mention media accepts `--comments-after` and
`--comments-limit` for embedded comments. oEmbed requires its feature and an
independent application login with `--related-grant oembed.get@APP`.

## Writes and recovery

Put private input files under the Instagram input root, normally
`~/.noko/nokoapp/instagram/inputs`. Supply the exact relative path with
both `--input` and `--read-grant`. The host checks a file's identity and
digest before approval and again before a send. Use the preview to inspect
the target, recipient, wire digest, file digest and expiration.

```sh
noko connector instagram moderate.reply --account iw --grant moderate.reply \
  --login instagram --target-account 123 --comment-id 456 \
  --input reply.json --read-grant reply.json --plan
```

Repeat the operands and rights with `--apply ID --confirm DIGEST --yes`
within five minutes. The optional `--issued` and `--expires` pair must
match the reported timestamps if supplied. A receipt reports the confirmed
phase and delivery category. Use the same alias, login and target with
`--status ID` to reopen durable evidence. An unknown delivery does not
authorize another submission.

Container creation, upload and publication require distinct approvals.
`publish.create` accepts a Graph creation document. For a resumable Reel,
use `{"media_type":"REELS","upload_type":"resumable"}` and retain the
returned container ID and upload URI. Upload uses `--creation-id`, the
exact `--uri`, `--offset`, `--predecessor` with the creation intent ID
and an independent `--upload-account` with matching provider identity.
The URI authority is `rupload.facebook.com`. The local predecessor reader
accepts zero offset from authenticated creation evidence. Nonzero offset
requires a host-provided, authenticated progress proof for the same file
and session.

Publish uses `--input` with `{"creation_id":"…"}` plus the same ID in
`--creation-id`. Use `--predecessor` with the completed upload intent, or
the completed creation intent for a nonresumable container. Supply the
exact `--reader-account` and `--reader-grant` for the preceding operation.
For local journal status, use the original writer alias and either
`publish.create` or `upload` as appropriate.

## Webhooks and saved steps

`webhooks.decode` checks `--signature` against the untouched raw file,
using the separate webhook credential. Match `--input` with
`--body-grant` and keep input within 1 MiB. Story insights and unknown
changes retain their additional fields. Challenge verification accepts
`--mode subscribe` and obtains the challenge and presented token through
the private host callback. `webhooks.subscriptions` lists subscriptions.
Writer operations `subscriptions.subscribe` and `subscriptions.delete`
have separate approval and grants. Subscribe takes repeated `--field`
with comments, mentions, messages, messaging_postbacks or story_insights.

The saved adapter uses the exact family operation and an object of literal
operands. Use CLI operand spellings as keys and set `login`. An input
reference is an object with `path`, `length` and `sha256`. Preview the
ordinary saved node with its snapshot and step plus exact rights. Run with
the connector-prefixed grants, approval and yes assertion. A family
receipt remains distinct from the saved workflow's committed result.
