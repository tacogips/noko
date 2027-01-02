# Native Google Marketing

`noko connector google-marketing --help --operations` lists the executable
operations and their exact grants. `catalog list` also reports the historical
planned AdSense ad-unit reader and excluded Trends API. `health` reports local
availability and leaves remote health unchecked.

## Accounts and policy

Use a separate alias per role. `auth login --account ALIAS --role PRODUCT:ROLE
--no-browser` uses a private, owner-approved input file redirected to stdin.
The historical product default for an unqualified role is `google-ads`. Use
`--product PRODUCT` with an unqualified role to choose another product.
Google sign-in uses PKCE and gives you a URL to open manually. `auth status`,
`auth refresh`, and `auth logout` select the same alias and role. Refresh and
replacement require a new approval for any pending effect.

| Product | Role | Required provider scopes |
|---|---|---|
| Google Ads | Reader, writer, deleter, admin | `adwords` on four distinct role profiles |
| AdSense | Reader | `adsense.readonly` |
| AdMob | Reader | `admob.readonly`, `admob.report` |
| AdMob | Writer | `admob.monetization`. The native ad unit plan runs locally |
| Analytics Data | Reader | `analytics.readonly` under the Marketing profile |
| Search Console | Reader | `webmasters.readonly` |

### Prepare the private login file

In a directory you own with mode 0700 and no ACL, put the reviewed decision
in `approval.json` and the private client file or token import in `credential`.
Use those exact names. Each input must be a regular 0600 file that you own,
with one link and no ACL. Use a separate private directory per alias.

```sh
noko connector google-marketing prepare-login --check --read-grant approval.json --read-grant credential
noko connector google-marketing prepare-login --read-grant approval.json --read-grant credential --create-grant login.packet
noko connector google-marketing auth login --account mr --role google-ads:reader --no-browser < login.packet
```

Check validates the would-be packet offline. Create repeats the validation
and publishes `login.packet` exclusively. Both are silent on success.
Preparation installs no credentials and issues no grants. The separate login
selects the approved alias and qualified role again and can contact Google.
If preparation fails, inspect the files privately before retrying. Keep all
three files private and remove sensitive copies under your control when done.

The example uses synthetic identifiers. Supply the provider subject and OAuth
client ID you have already verified and approved.

```json
{
  "version": 1,
  "approved": true,
  "owner": "local",
  "account": "mr",
  "role": "google-ads:reader",
  "mode": "pkce",
  "issuer": "https://accounts.google.com",
  "subject": "synthetic-subject",
  "client": "synthetic-client",
  "scopes": "https://www.googleapis.com/auth/adwords",
  "rights": ["google-ads.agency-search"],
  "targets": ["123"],
  "roots": [""],
  "limits": {
    "requestBytes": 262144,
    "responseBytes": 8388608,
    "fileBytes": 0,
    "requests": 1,
    "seconds": 120
  }
}
```

Choose `pkce` for Google OAuth client JSON, `bearer-import` for a bearer
token import, or `developer-import` for a separate Ads developer token.
In either import mode, `credential` holds the four LF-terminated fields
described below. Bearer modes use the exact scope set for the selected
profile. The Ads developer token uses empty scopes.

Use the operation names from `--help --operations`. List rights and exact
targets in sorted order with no duplicates. The approval covers every
combination. An explicit empty target covers account-wide listing or bearer
receipt status where supported. Use a single empty root and zero file bytes.
Removal requires the customer and full resource name. Inspection binds both
`siteUrl` and `inspectionUrl`. Cover each row's ceilings, including the
256 KiB request cap, 8 MiB response cap, 120-second deadline and three
requests for a manager link.

Ads requires the bearer alias plus one independently provisioned
developer-token alias for the same Ads role, OAuth client and Google subject.
Pass `--related-grant OP@DEVELOPER_ALIAS`. The developer alias uses an
`.App_Secret` policy with empty scopes. The owner supplies the developer token
through the import channel. Google verifies its use together with the bearer
on Ads requests. The native adapter independently verifies the OAuth subject
and client during bearer login.

The stdin file must belong to the invoking user, have mode 0600 with one
link and no ACL, and contain at most 96 KiB. The byte format is:

1. `noko.google-marketing.login.v1` and a newline.
2. `pkce` or `import` and a newline.
3. The decimal byte length of the encoded policy and a newline, then exactly
   those policy bytes and a newline.
4. For `pkce`, the Google client JSON. For `import`, exactly four
   newline-terminated lines for Unix expiry, access or developer token,
   optional refresh token and optional private OAuth client secret. Use
   expiry `0` and two empty optional lines for the developer token.

The command refuses argv and ambient credential or endpoint overrides.

## Reads and changes

```sh
noko connector google-marketing google-ads.agency-search \
  --account ads-reader --grant google-ads.agency-search --customer-id 123 \
  --related-grant google-ads.agency-search@reader-dev

noko connector google-marketing search-console.search-analytics \
  --account console --grant search-console.search-analytics \
  --site 'sc-domain:example.test' --request-json '{"dimensions":["query"]}'
```

Each reader returns one bounded JSON response with any provider continuation
intact. Report and query bodies are JSON objects. AdMob defaults to `v1`,
with `v1beta` available on account collection and report operations.
AdSense requires a metric for reports and accepts a dimension and date range.

Use `--offline-plan` for a credential-free Ads payload preview.
`admob.adunits.create-native.plan` produces a local NATIVE ad unit plan.
Ads validate-only operations have their own `.validate` operation and grant.
Campaigns and the six removals support validation. Customer creation and
AdMob ad-unit creation have no network validation route.

For an effect, run the selected operation with `--plan`. Use the returned
`apply` ID and `confirm` digest within 300 seconds with identical operands and
rights. Campaigns require `--allow-paid` and an exact integer budget from 1
through 500000000 micros in the customer's billing currency. The single Ads
mutation creates a STANDARD budget and a PAUSED Search campaign together.
Apply with `--confirm-customer-id`. Removals also require
`--confirm-resource-name`. Client creation requires
`--confirm-manager-customer-id`.

For a manager link pass `--reader-account` and
`--reader-grant google-ads.manager-links.lookup`. Pass three exact related
grants, in order:

1. `google-ads.manager-links.link@CLIENT_ADMIN_ALIAS`
2. `google-ads.manager-links.link@ADMIN_DEVELOPER_ALIAS`
3. `google-ads.manager-links.lookup@READER_DEVELOPER_ALIAS`

Use the validate operation's name in the first two entries when validating.
Both admin policies must admit their exact customer. The manager and lookup
reader policies also admit the exact client target. Apply echoes both customer
IDs with the corresponding `--confirm-...` flags. The executor journals the
PENDING invitation, reads its exact numeric link ID under the separate reader
authority, then submits one client-side ACTIVE update. Validation uses
validate-only mutates and stops if there is no exact resource to look up.

`--status INTENT` reopens the durable receipt under the same operation and
alias with current explicit status policy. It needs no mutation operands.
Use the category, phase, confirmed count and available correlation to
distinguish a completed effect, a known prefix and unknown delivery.
`google-ads.manager-links.lookup` can inspect a known invitation with exact
manager, client and resource operands under current reader rights.
A fresh preview cannot resend a claimed logical action with unresolved
delivery. A missing acknowledgement never authorizes a retry.

## Saved operations

A registered `noko-plan-2` definition can select a Google Marketing operation
in one ordinary native step. Use the qualified name, version 1, the account
alias, and literal lower-camel-case operands. For example:

```json
{"op":"google-marketing.google-ads.campaigns.create","version":1,"account":"ads-writer","operands":{"customerId":"123","name":"paused","budgetMicros":1250000}}
```

Use objects in `requestJson` and strings for provider IDs. A snapshot preview
takes the exact `--account`, `--grant`, `--snapshot` and `--step`, alongside
the operation's runtime rights, without operand overrides.
Launch and resume with the same `--connector-grant` and prefixed secondary
rights, `--allow-paid` where required, and the original connector approval
and target assertions for effects. The private family receipt and the host's
committed result are independently stored.
