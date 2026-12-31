# Native YouTube connector

Use `noko connector youtube --help --operations` for the current inventory
and `noko connector youtube OP --help --operation` for one command.
The reader has five API resources and a bounded collection command.

| Command | YouTube resource or result |
| --- | --- |
| `subscriptions` | Subscriptions. The `list` alias still requires the `subscriptions` grant. |
| `videos` | Videos, including batches of up to 50 exact video IDs |
| `channels` | Channels |
| `playlist-items` | Playlist items |
| `captions` | Caption metadata |
| `collect` | Ordered video records and per-target failures |

## Private accounts

Create distinct reader and writer aliases. The private app root contains
owner-approved policy files, credentials and the YouTube receipt directory.
Policies use the canonical `socialauth.policy_encode` format and the YouTube
catalog adapter. The policy owner is the effective Unix UID as 16 lowercase
hex digits. Set the Google issuer to `https://accounts.google.com`, the OAuth
client ID and provider subject, fixed YouTube audience and bearer credential.
The reader's exact scope is
`https://www.googleapis.com/auth/youtube.readonly`. The writer's exact scope is
`https://www.googleapis.com/auth/youtube.force-ssl`. Sort rights by canonical
name and sort the exact target and root lists. Include the literal empty entry
for operations that have no explicit target or file root.

```sh
noko connector youtube auth login --account yr --role reader --scope readonly \
  --policy reader.policy --oauth-client-file google-client.json --no-open --timeout 300
noko connector youtube auth status --account yr --role reader
noko connector youtube auth refresh --account yr --role reader
noko connector youtube auth logout --account yr --role reader
```

The login command supports a manual consent URL and single loopback callback.
An explicit private import selects `--access-token-file` first, then
`--token-json-file`, then `--saved-token-file` if provided. Each file is a
private single-link leaf under the app root. Direct access token import
requires `--expires-at` in Unix seconds. JSON imports accept RFC 3339
expiry or a finite Apple reference timestamp. Google token verification
checks the approved issuer, provider subject, client and scope. A refresh
changes the generation and invalidates old operation approvals. Auth
status and logout inspect or change the local grant. Refresh and consent
require remote authorization.

## Resource reads and collection

```sh
noko connector youtube videos --account yr --grant videos \
  --part snippet --id firstvideo1,secondvid02
noko connector youtube collect --account yr --grant collect \
  --input collect.json --read-grant collect.json
```

List each selected resource ID or handle as an exact policy target. File
paths are relative to the policy's canonical app root. Protect each file
with owner-only access and keep its exact path in the invocation grant.
The read commands preserve provider JSON with a 64 MiB bound. Grant verbs
are canonical even when a resource's provider spelling differs.

A collection file contains an `options` object and optional `context`.
Options include `videos`, `channels`, `likedAfter`, `publishedAfter`,
`maxPerChannel`, `maxLiked`, `maxRequests`, `excludeLive` and
`maxDurationSeconds`. Supply at least one source. Liked pages, channel
resolution and batched video lookups share one request budget. Results
preserve explicit and liked order, then place channel-only records newest
first. A repeated cursor, exhausted budget, auth or quota refusal stops
the collection. Missing individual videos appear in `failures`.
Input and output each have an 8 MiB ceiling.

## Mutations and receipts

The writer supports `insert`, `delete`, `caption-upload`,
`video-upload` and `video-privacy`. Writer requests require scope
`force-ssl`, an explicit expected channel and a distinct reader alias
with the `channels` grant for that channel. Caption and privacy need an
additional `videos` reader grant for the exact video. File uploads
require an exact `--read-grant`. Preview reads the authorized channel
or video state, measures the input and reports the committed phase count,
visibility and fingerprints.

```sh
noko connector youtube video-upload --account yw --grant video-upload \
  --scope force-ssl --expected-channel UCowner \
  --reader-account yr --reader-grant channels \
  --title 'Example' --media-type video/mp4 --input video.mp4 \
  --read-grant video.mp4 --correlation original-clip --plan
```

Repeat the exact command with `--apply ID --confirm DIGEST
--confirm-account UCowner` in place of `--plan` within 300 seconds.
`video-privacy` also requires `--confirm-status` matching its
`--privacy` operand. An upload always opens a **private** resumable
session, then sends one PUT per committed byte range. The published
receipt means YouTube returned the private video and matching owner.
Use a separate `video-privacy` preview and approval to change visibility.

```sh
noko connector youtube video-upload --account yw --grant video-upload \
  --scope force-ssl --status ID
```

Status reopens the private local receipt under current exact operation
authority. Include the empty target and empty root in the status policy.
It reports the confirmed prefix after interruption and the provider ID
after completion, including when stdout failed during the original apply.
A lost or unmatched final reply leaves delivery uncertain. Inspect the
provider separately and preserve the receipt. The implementation has
no provider proof route to reconcile a video whose final reply was lost.
A correlation identifies one logical upload. Reusing it after an ambiguous
response cannot resend its session or any PUT.

## Saved workflows

Use a `noko-plan-2` registered definition with a single ordinary YouTube
native step. The saved step holds the exact account and operation-specific
literal operands. Resource read operands are an ordered object of provider
parameter names and strings. A file operand uses
`"input": {"path":"video.mp4","length":1234,"sha256":"…"}`.
Writes use lower camel case operand names such as `expectedChannel` and
`mediaType`. Video upload includes
`correlation`.

Preview from the selected catalog snapshot with
`noko connector youtube OP --account ALIAS --grant OP --plan --snapshot
TOKEN --step STEP` and the exact supplemental rights. Use the workflow
launch grant `--connector-grant youtube.OP@ALIAS` and prefix secondary
grants, approval and assertions with `--connector-`. The snapshot
commits the catalog source, instance and step. A consumed approval can
identify the saved attempt during resume. Successful recovery of a saved
step requires its committed workflow result.
