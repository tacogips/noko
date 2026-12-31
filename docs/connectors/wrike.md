# Wrike Connector

Wrike supports task, folder and attachment reads, task and folder changes, and
group removal. Use a separate account alias for each role. The provider scope,
the account policy and the exact command grant must all authorize the operation.

## Set up a private account

Wrike uses the private application directory at `$HOME/.noko/nokoapp`. Create
that directory and its `.noko` parent with mode 0700 if they do not exist. Put
the policy and any token record inside the application directory with mode
0600. Pass their paths relative to that directory. The account store saves the
approved policy and credential together.

The policy owner records the effective uid and the device and inode of the
application directory. On macOS, run
`stat -f 'uid=%u device=%d inode=%i' "$HOME/.noko/nokoapp"` to obtain the numbers.
For a download, record the device and inode of the private destination
directory in the same way. Moving a profile to another application root
requires a new login.

This reader policy grants one task, one folder-scoped task listing and one
attachment download. Replace the owner numbers, tenant, identifiers and sink
with the approved values. Sort rights by operation, target kind and target ID.
Repeat a row only for a different exact target.

```json
{
  "version": 1,
  "family": "wrike",
  "owner": {"uid": 501, "device": 16777230, "inode": 12345},
  "account": "work-read",
  "subject": "TENANT",
  "role": "reader",
  "origin": "https://www.wrike.com",
  "scope": "wsReadOnly",
  "credential": {"kind": "oauth", "clientId": "YOUR_CLIENT_ID"},
  "rights": [
    {
      "operation": "attachments.download",
      "target": {"kind": "attachment", "id": "ATTACHMENT"},
      "maxPages": 1,
      "maxItems": 1,
      "maxBytes": 1048576,
      "sink": {"path": "/Users/you/private/downloads/report.bin", "device": 16777230, "inode": 67890}
    },
    {
      "operation": "tasks.get",
      "target": {"kind": "task", "id": "TASK"},
      "maxPages": 1,
      "maxItems": 1,
      "maxBytes": 65536
    },
    {
      "operation": "tasks.list",
      "target": {"kind": "folder", "id": "FOLDER"},
      "maxPages": 4,
      "maxItems": 200,
      "maxBytes": 1048576
    }
  ]
}
```

Wrike accepts only `www.wrike.com`, `app-eu.wrike.com` and `app-us2.wrike.com`
over HTTPS. Set `WRIKE_API_CLIENT_ID` and, where required,
`WRIKE_API_CLIENT_SECRET` in the login process environment. A configured
`WRIKE_API_BASE_URL` must be that host's exact `https://HOST/api/v4` URL.
`WRIKE_OAUTH_CALLBACK_PORT` selects an IPv4 loopback port. The default is an
ephemeral port. For each setting, `WRIKE_*` takes precedence over
`WRIKE_GATEWAY_*`.

```sh
noko connector wrike auth login --account work-read --role reader \
  --host www.wrike.com --policy work-read.json
noko connector wrike auth status --account work-read
```

Open the printed authorization URL while the command is running. Finish
through the single loopback callback within 120 seconds. The token exchange
must establish the policy's exact host, tenant and scope. Refresh stays at that
host and advances the generation. Obtain a fresh plan after a refresh.

For an opaque credential, use `"credential":{"kind":"token"}` and supply
`--token-file token.json` at login. The private record carries
`access_token`, `host`, `account_id` and `scope`. You can alternatively set
`WRIKE_ACCESS_TOKEN` for that login invocation. The opaque token's tenant is an
owner assertion. The input record limit is 1 MiB and the native secret and
canonical policy limits are each 16 KiB. Remove unneeded input copies from
their private location after setup. `auth logout` revokes access to the stored
profile locally.

## Read selected fields

```sh
noko connector wrike tasks.get --account work-read --grant tasks.get \
  --id TASK --select 'taskId:id title'
noko connector wrike tasks.list --account work-read --grant tasks.list \
  --folder-id FOLDER --select 'id title'
noko connector wrike query-file query.graphql --account work-read \
  --grant tasks.get --operation Inspect --variables-file variables.json
```

A document can name up to ten roots and must grant every expanded root.
Document and variables inputs are at most 64 KiB each. Selection depth is
eight. The local GraphQL interpreter validates the closed Wrike schema before
sending REST requests. Task lists default to bounded traversal. An explicit
`--page-size` or `--cursor` selects one page and exposes its
`pageInfo.nextPageToken`. The maximum task page size is 1,000 and the policy can
lower it. An incomplete traversal produces an error instead of partial JSON.

Downloads stream a single response to a private part under the approved
directory. Grant the exact destination independently and supply the same path
as the destination. Publication requires that the directory still has its
approved identity and the leaf does not exist.

```sh
noko connector wrike attachments.download --account work-read \
  --grant attachments.download --id ATTACHMENT \
  --destination /Users/you/private/downloads/report.bin \
  --sink-grant /Users/you/private/downloads/report.bin
```

## Preview, apply and inspect changes

A writer policy uses role `writer` and exact scope `wsReadWrite` or `Default`.
Approve `tasks.create` and `folders.create` against the parent folder.
Approve `tasks.update` against a task and `folders.update` against a folder.
Run the operation with `--plan` to preview the changed fields and expiry.

```sh
noko connector wrike tasks.create --account work-write --grant tasks.create \
  --folder-id FOLDER --title 'Review supplier invoice' --plan
noko connector wrike tasks.create --account work-write --grant tasks.create \
  --folder-id FOLDER --title 'Review supplier invoice' \
  --apply INTENT --confirm CONFIRMATION
noko connector wrike tasks.create --account work-write --grant tasks.create \
  --status INTENT
```

Apply requires the same operands and live login within 300 seconds. An intent
can launch at most once. An uncertain response stays `outcome_unknown` and
should be investigated by using status for that intent.

To make a change reconcilable, include `--correlation ID`, `--reader-account
work-read` and the exact `--reader-grant` in preview and apply. Choose an ID
unique to the business effect using ASCII letters, digits, underscores and
hyphens, with at most 64 bytes. For an edit, supply the full replacement
description as well. Wrike receives the marker `[noko-correlation:ID]` in the
description. The separate reader must have the same tenant and origin and
authorize the writer's parent or target. Use `tasks.list` or `folders.list`
for creates and `tasks.get` or `folders.get` for updates. Pass the same reader
account and grant with status to enable reconciliation. Confirmation requires
one matching identity and the expected fields after the complete read. A
missing, conflicting or incomplete scan leaves the original uncertainty.

Group removal needs a separate `admin` profile with `amReadWriteGroup` and a
`groups.delete` right for the group. Preview and apply require the exact same
group in both target arguments.

```sh
noko connector wrike groups.delete --account work-admin --grant groups.delete \
  --group-id GROUP --confirm-group-id GROUP --plan
```

A delete response must confirm the requested group identifier. An empty or
mismatched receipt leaves the outcome unknown.

## Stored workflows

A native Wrike node declares its version, exact operation, literal account
and typed operands. For example, use this native node in a stored
`noko-plan-2` workflow.

```json
{
  "id": "write",
  "kind": "native",
  "native": {
    "op": "wrike.tasks.create",
    "version": 1,
    "account": "work-write",
    "operands": {"folderId": "FOLDER", "title": "Review supplier invoice"}
  }
}
```

Register the workflow and obtain its catalog snapshot. Preview the exact
stored step with `noko connector wrike tasks.create --account work-write
--grant tasks.create --snapshot SNAPSHOT --step STEP --plan`. Run that
snapshot with `--authorize-launch --connector-grant wrike.tasks.create@work-write
--connector-apply INTENT --connector-confirm CONFIRMATION`. Resume uses the
same authorization. A read uses the explicit named connector grant without
a mutation plan. The workflow holds operands and account references. The
private account store supplies credentials at dispatch.

## Odin consumer boundary

`connectors/wrike/spec` defines the closed versioned operation and target
types. Use `wrike.inspect` and `wrike.right_for` to check profile and target
bindings. `writer.Change` and `admin.Group_Removal` are disjoint effect
operands. The synchronous account host passes its store, private root,
cancellation callback and deadline through `wrike.Env`. `wrike.preview`,
`wrike.approval`, `wrike.apply` and `wrike.status` use the same private
intent store as the CLI. A consumer can use `wrike.lookup_request` and
`wrike.lookup_correlation` with separately bound reader and writer logins.
The latter returns only a verified unique identifier or an unknown result.
