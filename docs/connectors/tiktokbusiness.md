# TikTok Business

TikTok Business uses the v1.3 API at `business-api.tiktok.com`. Discover the
exact native commands and grants with `noko connector tiktok-business --help
--operations`. Use `OP --help --operation` after the family name for the
selected row. A command can use separate words, such as `campaigns list`.
Its grant always uses the canonical dotted spelling, such as `campaigns.list`.

## Accounts and private inputs

Create reader and writer aliases with `noko connector tiktok-business auth
login --account ALIAS --role reader|writer`. Feed an independently approved
login packet through a private stdin channel. A regular input file must be
owned by you, mode 0600, and have one link. The alias and role in the packet
must match the command. Use `auth status` and `auth logout` with the same
selectors. Replace an expired token with an explicit login. Replacement
changes the credential generation and invalidates outstanding approvals.

A packet contains `policy`, `credential`, `proof`, and `expiresAt` as
Unix seconds. `credential` holds the token being imported. For a bearer
login, `proof` supplies the matching app secret. For a reader app-secret
login, `credential` holds the app secret and `proof` supplies its matching
bearer token. The proof secret exists only during import. The paired
credentials must return the approved advertiser subject and each named
advertiser through the fixed advertiser inventory endpoint.

For example, an approved bearer policy for one campaign reader has this
shape. Use the actual scope assertion supplied with the credential and
the approved advertiser and application IDs.

```json
{
  "version": 1,
  "account": "br",
  "role": "reader",
  "kind": "bearer",
  "issuer": "https://business-api.tiktok.com",
  "subject": "123",
  "client": "321",
  "scopes": "approved-scope",
  "operations": ["campaigns.list"],
  "advertisers": ["123"],
  "roots": [""],
  "limits": {
    "requestBytes": 65536,
    "responseBytes": 8388608,
    "fileBytes": 0,
    "requests": 3,
    "seconds": 120
  }
}
```

List operations, advertiser targets and roots in lexical order with no
duplicates. An empty target authorizes advertiser inventory, which filters
the result to the approved named advertisers. The supplementary app login
for that operation uses its own alias, capability `reader`, kind
`app-secret`, empty scopes, target and root, and the sole operation
`advertisers.list`. Both logins must identify the same subject and app.
Use `--related-grant advertisers.list@APP_ALIAS` along with the primary
`--account` and `--grant advertisers.list`.

Place report request files in `$HOME/.noko/nokoapp/tiktok-business`. Use
a private directory and mode-0600 regular files, and include its absolute
path in the approved policy roots with `fileBytes` set to 65536. Pass the
relative path as `--input` and repeat it exactly in `--read-grant`.
Supply `--advertiser-id` separately so authority can be checked before
opening the file. If the file declares an advertiser, it must match.

`catalog show` lists the supported inventory offline. `config validate`
checks a historical profile inventory offline. It accepts the default
`profiles.json` in the private family directory or
`--config FILE --read-grant FILE` for another relative file in that
directory. The legacy fields that name environment variables remain
configuration metadata. Native requests use the imported account selected
by `--account` or its alias `--profile`.

## Reads

- `advertisers.list` reads the filtered advertiser list using the separate
  application grant. `advertisers.get` takes `--advertiser-id`.
- `campaigns.list`, `adgroups.list`, and `ads.list` take one advertiser,
  optional comma-separated `--ids`, and optional `--page` and
  `--page-size`. Each invocation returns one checked page. Defaults are
  page 1 and size 100. At most 100 distinct positive decimal ID strings are
  accepted, with up to 64 digits each.
- `reports.integrated` takes an inline JSON `--request` or an authorized
  request file. Inputs use the historical snake_case keys. A BASIC report
  requires an advertiser, `start_date`, `end_date`, `data_level`, unique
  `dimensions` and unique `metrics`. The inclusive range is at most
  31 days and ends no later than UTC today. The allowed levels are
  `AUCTION_ADVERTISER`, `AUCTION_CAMPAIGN`, `AUCTION_ADGROUP` and
  `AUCTION_AD`. Dimensions are `advertiser_id`, `campaign_id`,
  `adgroup_id`, `ad_id` and `stat_time_day`. Metrics are `spend`,
  `impressions`, `clicks`, `ctr`, `cpc`, `cpm`, `reach`, `conversion`,
  `cost_per_conversion`, and `video_play_actions`.

## Manual status updates

Only `campaigns.status.update`, `adgroups.status.update` and
`ads.status.update` can mutate provider state. Each accepts one advertiser
and one resource, `--resource-family MANUAL`, and `--status ENABLE|DISABLE`.
Preview first. Repeat those operands on apply, with the private ID and
confirmation from the preview. Echo the requested status verbatim.

```sh
noko connector tiktok-business campaigns.status.update --account bw \
  --grant campaigns.status.update --advertiser-id 123 --resource-id 456 \
  --resource-family MANUAL --status DISABLE --plan

noko connector tiktok-business campaigns.status.update --account bw \
  --grant campaigns.status.update --advertiser-id 123 --resource-id 456 \
  --resource-family MANUAL --status DISABLE --apply "$ID" --confirm "$DIGEST" \
  --confirm-status DISABLE

noko connector tiktok-business campaigns.status.update --account bw \
  --grant campaigns.status.update --status "$ID"
```

The status form reads the private, authenticated receipt. If the result is
uncertain, the resource stays fenced across previews. The corresponding
list operation can inspect current provider state under its separate
reader account and grant. Current state alone cannot establish which
attempt changed it.

## Saved workflows

Use one ordinary native step in a registered `noko-plan-2` definition.
For example, the `change` step can point to this node:

```json
{
  "id": "pause",
  "kind": "native",
  "native": {
    "op": "tiktok-business.campaigns.status.update",
    "version": 1,
    "account": "bw",
    "operands": {
      "advertiserId": "123",
      "resourceId": "456",
      "resourceFamily": "MANUAL",
      "status": "DISABLE"
    }
  }
}
```

```sh
noko connector tiktok-business campaigns.status.update --account bw \
  --grant campaigns.status.update --plan --snapshot "$TOKEN" --step change

noko workflow run --store "$STORE" --run-id 27 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant tiktok-business.campaigns.status.update@bw \
  --connector-apply "$ID" --connector-confirm "$DIGEST" --connector-confirm-status DISABLE

noko workflow resume --store "$STORE" --run-id 27 --authorize-launch \
  --connector-grant tiktok-business.campaigns.status.update@bw \
  --connector-apply "$ID" --connector-confirm "$DIGEST" --connector-confirm-status DISABLE
```

Saved reads use `advertiserId`, `ids`, `page`, and `pageSize` where
applicable. Inline reports add `startDate`, `endDate`, `dataLevel`,
`dimensions`, and `metrics`. A file report uses `advertiserId` and
`input` with `path`, `length`, and `sha256`, plus the exact
`--connector-read-grant` path at launch. An advertiser inventory uses
`--connector-related-grant advertisers.list@APP_ALIAS`. If one response
exceeds the workflow result limit, request a smaller page or use the
standalone read. A family receipt can identify an original approval on
resume. The workflow result comes from the durable workflow store.

A deliberate subsequent update to the same resource must name the preceding
complete private receipt. Add `--after-receipt ID` at both preview and apply,
or add `afterReceipt` to the saved operands. The receipt must name the same
operation, alias, advertiser and resource. Each complete receipt opens one
successor slot. A pending or uncertain receipt opens none.
