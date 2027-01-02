# Google Analytics

Use `noko connector google-analytics --help --operations` for the executable
catalog and `noko connector google-analytics OP --help --operation` for one
operation. Analytics Admin alpha and beta, Analytics Data alpha and beta, and
Tag Manager v2 use pinned provider authorities. The native interface supplies
no endpoint or token override.

## Accounts and policy

An administrator prepares a private owner-approved social policy under
`~/.noko/nokoapp/googleanalytics-auth-ALIAS.policy` and a private Google OAuth
client file at `~/.noko/nokoapp/google-client.json`. Both files use mode
`0600`. The policy owner is the effective UID, device and inode of the private
application directory, as decimal numbers joined with colons. Use the
`socialauth.policy_encode` codec with `googleanalytics.catalog` to prepare the
policy. The policy binds one alias, exact tier, Google issuer and subject,
OAuth client, host audience, scope set, sorted operation rights, and exact
targets. Include an empty root entry for operations without a file. An account
policy for an offset-paged report may authorize up to 100 requests. Multiple
provider authorities require separately approved aliases.

```sh
noko connector google-analytics scopes --role reader
noko connector google-analytics auth login --account ar --role reader
noko connector google-analytics auth status --account ar --role reader
noko connector google-analytics ga_account --account ar --grant ga_account --name accounts/1 --select displayName
```

Login prints the bound Google sign-in address and waits for its loopback
callback. An explicit `auth login --import` reads the private, mode-`0600`
`googleanalytics-token-ALIAS.json` under the same application directory.
It accepts `accessToken`, `expiresAt` (Unix seconds) and optional
`refreshToken`. The connector verifies the token against the approved
Google subject, client and exact tier scope set before saving the login. Use the selected role for refresh or logout. Loss, revocation or a
change of credential generation requires a new effect approval. Catalog,
GraphQL schema, scopes, version and health are local inspection commands.
An authorized provider operation measures remote availability.

## Queries

```sh
noko connector google-analytics graphql schema --role reader
noko connector google-analytics graphql query 'query A($name: String!) { account: gaAccount(name: $name) { displayName } }' \
  --variables '{"name":"accounts/1"}' --role reader --account ar --grant ga_account
noko connector google-analytics graphql query-file report.graphql --read-grant report.graphql \
  --variables-file vars.json --read-grant vars.json --role reader --account data --grant ga_run_report
```

Documents and variable files are UTF-8 and at most 64 KiB each. A document can
request at most ten query roots or one mutation. The first root requires its
canonical `--grant`. Each other distinct root requires
`--related-grant OP@ALIAS`. Aliases change result keys. They confer no
permission. Unsupported declarations such as `gaCreateProperty` remain in
the schema and refuse execution.

Use the opaque `pageInfo.nextPageToken` verbatim as `--page
'{"nextPageToken":"TOKEN"}'`. Tag Manager lists accept only a page token.
Analytics offset reports advance within the response and request bounds.
An incomplete or inconsistent page sequence fails the query.

## Mutations and recovery

```sh
noko connector google-analytics ga_create_audience --account aw --grant ga_create_audience \
  --parent properties/123 --body '{"displayName":"Synthetic"}' --plan
noko connector google-analytics ga_create_audience --account aw --grant ga_create_audience \
  --parent properties/123 --body '{"displayName":"Synthetic"}' --apply ID --confirm DIGEST
noko connector google-analytics ga_create_audience --account aw --grant ga_create_audience --status ID
```

Preview binds the exact request, target and policy generation for five minutes.
Delete operations require `--allow-delete`. Apply additionally requires
`--confirm-name` equal to the resource or parent. For a GraphQL delete use the
field's `confirm` argument. Review the receipt with `--status` after
interruption or output failure. A durable complete receipt contains the
provider resource when present and the evidence digest. Unknown delivery
remains recorded and blocks resubmission of the same logical action.

## Saved steps

Use `google-analytics.OP` at version 1 in an ordinary native node, with the
alias and literal operands in the registered definition. Saved operand names
use the GraphQL argument spelling, including `request`, `page` and
`updateMask`. A resource read can use
`{"name":"accounts/1","select":"displayName"}`.

For an effect, preview with `--plan --snapshot TOKEN --step STEP` and the
same canonical grant and account. Supply the issued ID and confirmation to
the workflow launch with `--connector-apply` and `--connector-confirm`.
Use `--connector-grant google-analytics.OP@ALIAS`; delete admission also
requires `--connector-yes` and the exact `--connector-confirm-name`
assertion. A family receipt records provider delivery. The workflow host
owns publication and reopening of the step result.
