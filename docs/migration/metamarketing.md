# Native Meta Marketing

Run `noko connector meta-marketing --help --operations` for canonical names,
examples and limits. For one operation use
`noko connector meta-marketing OP --help --operation`. Each command uses an
explicit account alias and an exact `--grant OP`. Readers, writers and
deleters use separate aliases. `catalog list`, `health` and `version` are
local inspection commands. Health reports the remote status as unchecked.

## Accounts and local state

A private import uses the application's `metamarketing/imports/ALIAS`
directory. The owner supplies three private regular files. `policy` contains
the canonical socialauth policy from `socialauth.policy_encode` with the
Meta catalog. `access` contains the exact access token bytes. `expires-at`
contains its Unix expiry in decimal, or zero for a credential with no
reported expiry. Keep directories at mode 0700 and files at mode 0600.

Set the policy origin to Facebook, credential kind to Bearer and issuer to
`https://graph.facebook.com`. The subject and client are the numeric
provider user and app IDs. Include the exact operation IDs, Graph paths,
file roots and request limits. The policy owner is the application root's
decimal UID, device and inode joined by colons. Reader operations accept
`ads_read` or `ads_management`. Writers and deleters require
`ads_management`. The token must have permission to inspect itself through
the Graph token debugger. Import checks the reported app, user, scopes,
credential type and expiry before storing it.

Use `auth login --account ALIAS --role reader` for an explicit reader import.
The writer and deleter roles use their own labels. `auth status` inspects the
local record and `auth logout` revokes local access to the selected login.
An updated token uses a new explicit import. Previous approvals cannot use a
different generation.

The application root's private `metamarketing` directory holds `files`,
`effects`, `anchor`, `broker.json` and a 32-byte private random
`effect-key` provisioned by its owner. Retain the original key and durable
state across restarts. A plan file grant names a relative path under
`files`. A plan apply policy includes that file root, the empty target used
for separately authorized input inspection, and the exact Graph target.

## Reads and offline plans

```sh
noko connector meta-marketing ads.campaigns.list --account fr \
  --grant ads.campaigns.list --id 123

noko connector meta-marketing graph.collect --account fr --grant graph.collect \
  --api-version v25.0 --path act_123/campaigns --query 'fields=id%2Cname' \
  --max-pages 2 --max-items 10 --max-bytes 65536

noko connector meta-marketing graph.post --account operator --grant graph.post \
  --target-account act_123 --path act_123/campaigns --body '{"status":"PAUSED"}' \
  --plan-out pause.json --create-grant pause.json
```

Collect publishes selected items, total provider bytes and completed pages
only after bounded pagination finishes. The query parser rejects
credential and method parameters before contacting Graph. Continuations
stay on the original API version, path and query with a checked cursor.
Every page is limited to 4 MiB. Collection allows at most 1,000 pages,
1,000,000 items and 64 MiB of provider responses.

The last command exclusively creates a credential-free schema 5 file.
The typed update rows also create offline files and preserve the catalog's
numeric object paths. Brokered POST requires a valid Graph path beginning
with the exact `act_` account. A schema 5 file with a bare object ID remains
usable for offline inspection. Only a JSON object with a single
`"status":"PAUSED"` member can become an approved remote write.

## Broker, approval and recovery

Run the broker in the foreground under its independent owner.

```sh
noko connector meta-marketing broker --state-dir BROKER_STATE \
  --socket BROKER_SOCKET --writer-uid WRITER_UID
```

Keep broker state at mode 0700 and the separate socket parent at mode 0750
under the broker owner. Use the socket parent's group to give the writer
access. Both processes verify the other's kernel peer UID. The writer's
private `broker.json` contains two fields named `socket` and `uid`, the
absolute socket path and the pinned broker UID. Its journal uses authenticated
heads and completes any matching pending transition before lookup or
submission.

```sh
noko connector meta-marketing plan.apply --account fw --grant plan.apply \
  --target-account act_123 --api-version v25.0 --input pause.json \
  --read-grant pause.json --plan
```

Repeat the same operands with `--apply ID --confirm DIGEST` and
`--confirm-account act_123 --confirm-path act_123/campaigns
--confirm-status PAUSED`. A schema 5 file must be at most 900 seconds old
when applied. The separate native approval expires after 300 seconds.
For deletion, use a deleter role and its own operation. Typed deletes
require `--confirm-id ID`. The generic delete requires
`--confirm-path PATH`.

Inspect a receipt with the exact operation, account and grant followed by
`--status ID`. A durable receipt survives loss of stdout. An interrupted
effect may remain unknown. The reconciliation API requires an independently
granted reader and a trusted proof adapter for the exact claimed attempt.
An observed present or absent object alone is insufficient. Only verified
no-effect permits a fresh preview that explicitly names the prior attempt
with `--previous ID`. Remote media upload requires its separately reviewed
session and range protocol. The checked media preview and reader expose no
media dispatch.

## Saved workflow

The saved literal uses the same canonical operation and camel-case
operands. For a campaign read, use `ads.campaigns.list` with
`{"id":"123"}`. For a paused create, use `ads.campaign.create` with
`{"targetAccount":"act_123","body":{"status":"PAUSED"}}`. A stored file
operand requires `path`, `length` and lowercase `sha256` under `input`.
The separately supplied file grant must name that exact path.

The family callbacks are ready for the shared social cursor, grant,
preview and dispatch integration. Use the catalog snapshot and exact
step for preview, then supply the approval and the connector-prefixed
target assertions at launch. The family receipt cannot publish a missing
host result. The shared integration and registered saved journeys still
require coordinator verification.
