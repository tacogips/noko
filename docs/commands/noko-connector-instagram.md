# Instagram native connector

Use `noko connector instagram --help --operations` for canonical operation
names, grants and bounds, or `noko connector instagram OP --help --operation`
for one operation. Word selectors such as `media list` require the same
canonical `--grant media.list`.

## Accounts and rights

Choose a local `--account` alias and `--login facebook` or
`--login instagram`. Each pins its corresponding Graph host
(`graph.facebook.com` or `graph.instagram.com`) at API v26.0.
`--api-version` accepts `26.0` and `v26.0`. Use one of
`--target-account` and `--account-id` for the provider account. The
installed policy must allow the operation, target, resource and file root.
The account alias and provider account have separate meanings.

Select `facebook:reader`, `facebook:writer`, `reader`, `writer`,
`oembed` or `webhook` with `auth login --account ALIAS --role ROLE`.
Use `auth status` and `auth logout` with the same account and role.
Rotation requires another explicit, independently verified import.

Under the private application directory `~/.noko/nokoapp/instagram`,
provision `imports/ALIAS/policy`, `access`, `expires-at` and
`attestation`. The files must be single-link 0600 files in current-owner
0700 directories. Use canonical socialauth policy bytes, the exact access
bytes and a decimal Unix expiration. The credential authority must
explicitly attest any nonexpiring import, encoded as expiry zero.
Import checks the selected role, audience, subject, client, rights and
scopes. Actual credential use also verifies the signed attestation and
current account generation. Preview and saved binding use policy metadata.

The deployment owner provisions three independent raw 32-byte Ed25519
public keys under `/Library/Application Support/Noko/instagram`
as `credential.pub`, `features.pub` and `progress.pub`. The directory
chain and pins must be root-owned and closed to non-root writers. The
independent credential inspector verifies provider account records or
the authorized application secret registry before signing. Signing keys
stay with the authorities. See the private record formats in the
[migration design](../migration/metacompletion.md#private-instagram-host).

`config validate` checks the operation catalog. With
`--account ALIAS --role ROLE` it inspects the corresponding local account
status. `doctor --offline` checks the private host and the deployment pins.

```sh
noko connector instagram media.list --account ir --grant media.list \
  --login instagram --target-account 123 --limit 2
```

Request a further page with `paging.cursors.after` via `--after` or
`--cursor`. Message paging uses the inner message projection. Mention
media accepts `--comments-after` and `--comments-limit` for embedded
comments. oEmbed requires a signed feature for the current reader binding
and a distinct linked application credential with
`--related-grant oembed.get@APP`. Messaging with `HUMAN_AGENT` or owned
media also requires the matching signed feature. Store feature records at
`features/K` using the lowercase hexadecimal binding digest. Re-login
changes that binding.

## Writes and recovery

Put input files under `~/.noko/nokoapp/instagram/inputs` and give their
exact relative path to `--input` and `--read-grant`. The host checks file
identity and digest before approval and before submission.

```sh
noko connector instagram moderate.reply --account iw --grant moderate.reply \
  --login instagram --target-account 123 --comment-id 456 \
  --input reply.json --read-grant reply.json --plan
```

Repeat the operands and rights with `--apply ID --confirm DIGEST --yes`
within five minutes. If supplied, `--issued` and `--expires` must both
match the preview. Inspect a receipt with the original operation,
`--account`, `--grant`, `--login`, target account and `--status ID`.

Container creation, upload and publication require distinct approvals.
For a resumable Reel, give `publish.create` an input such as
`{"media_type":"REELS","upload_type":"resumable"}` and retain its returned
container ID and upload URI. For `upload`, use that exact URI and
`--creation-id`, the original video and `--offset 0`. Supply the create
intent with `--predecessor`, the original writer alias with
`--reader-account`, and `--reader-grant publish.create`. Supply a separate
`--upload-account` with a rupload credential for the same Graph login,
issuer, subject and client.

After interrupted upload, check status. A new tail requires an independent
auditor to correlate `upload-v1-ID` and `upload-claim-v1-ID` with the
provider's authenticated delivery evidence and confirm the attempt has
settled with exclusive custody of the session. The auditor places its
signed record at `progress/D`, where `D` is the lowercase hexadecimal
claim digest. Use the interrupted upload intent as `--predecessor`,
`--reader-grant upload` and the auditor's exact acknowledged offset with
the same file, container, URI and aliases. Preview and apply this tail
with a fresh approval while the proof is valid. Each claim can authorize
one tail. If that tail is interrupted, its own claim needs a new proof.
At end of file use status. A settled prefix leaves the original delivery
outcome unknown.

Publish with a matching `{"creation_id":"…"}` input and `--creation-id`.
Supply a completed upload intent with `--reader-grant upload`, or a
completed nonresumable create intent with `--reader-grant publish.create`.
In both cases use the original writer alias for `--reader-account`.

## Webhooks and saved steps

Provision separate single-purpose webhook aliases for challenge verification
and body signatures. `webhooks.challenge --mode subscribe` reads a private
anonymous pipe presented on FD 3. Its writer sends one UTF-8 JSON object
with exactly these string fields and closes the pipe.

| Field | Value |
| --- | --- |
| `account`, `login`, `targetAccount` | The invoked alias, Graph login and provider account |
| `mode` | `subscribe` |
| `challenge` | The presented challenge, up to 4096 bytes |
| `presentedToken` | The presented token, up to 16384 visible ASCII bytes |

Keep the entire object within 131072 bytes. Supply its contents from the
caller that received the challenge. The command compares the presented
token with the currently leased expected token and emits the challenge
alone on success.

`webhooks.decode` authenticates the raw input, up to 1 MiB, before reading
its JSON. Use `--signature sha256=…` and pass the same exact path to
`--input` and `--body-grant`. Story insights and unknown event fields
retain their additional data. `webhooks.subscriptions` lists subscriptions.
The separately approved writer operations are `subscriptions.subscribe`
and `subscriptions.delete`. Subscribe takes repeated `--field` with
`comments`, `mentions`, `messages`, `messaging_postbacks` or
`story_insights`.

The saved adapter uses exact operation names and literal operands. Match
CLI operand spellings and set `login`. An input reference contains
`path`, `length` and `sha256`. Preview the saved node with the snapshot,
step and exact rights. Run with connector-prefixed grants, approval and
yes assertion. The saved workflow commits its own result alongside the
family receipt.
