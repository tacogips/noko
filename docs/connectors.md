# Connectors

| Term | Meaning in Noko |
| --- | --- |
| Connector | The connection to an external service and the operations Noko offers through it. Use Connector for Noko external-service features previously called Gateway. |
| Provider | Supplies capabilities or credentials. |
| Adapter | Translates service data or calls to an internal interface. |
| Integration | The overall feature that connects Noko to another service. |
| Driver | The low-level, service-specific implementation. |

Connector names in commands and configuration use their exact spellings.
A registered family or discovery entry describes operations. Execution
requires a route, a handler and authorization for the operation.

## Available connectors and commands

Directories are relative to `odin/connectors/`.

| Directory | What it serves |
| --- | --- |
| `google/` | Shared OAuth, account selection and credential leases for Google connectors. Use `noko google auth` to manage accounts. |
| `googleservice/` | `noko connector google-service` handles Google Cloud discovery, services, quotas, API keys, projects and billing. |
| `gmail/`, `gmailcli/`, `gmailwrite/` | `noko gmail` reads mail through `gmail/`, with CLI support in `gmailcli/` and draft and send operations in `gmailwrite/`. |
| `calendar/` | `noko calendar` reads and changes Google Calendar. |
| `googledocs/` | `noko gdocs` reads and changes Docs, Sheets and Drive. |
| `notion/` | `noko notion` provides Notion operations. |
| `github/` | `noko package` fetches public GitHub repository archives anonymously. |

## Google account setup on macOS

Obtain a Desktop OAuth client file from Google. Store it at an absolute path
as a regular file you own, with mode `0600`. At login Noko uses the first
configured path in this order.

1. The `--client-file` option.
2. The `NOKO_GOOGLE_SERVICE_OAUTH_CLIENT_PATH` environment variable.
3. `$HOME/.noko/nokoapp/google-client.json`.

The following example uses a fictional account name. With `--no-browser`,
Noko leaves browser launch to you. Keep the login command running
until you finish the consent flow. Then check the new account's status. Consent requires
a connection to Google.

```text
noko google auth login --account demo-mail --service gmail:reader --no-browser
noko google auth accounts
noko google auth status --account demo-mail
```

See the [Google account guide](migration/noko-google-auth.md) for details.

## Google Service

Use `noko connector google-service --help` to see all 22 operations. Ten
read current state and twelve require a reviewed plan. The shared Google
connector manages sign-in. The Google Service connector uses that account
to call Google Cloud. Creating a restricted API key does not create a
Desktop OAuth client.

### Accounts and grants

Use the Desktop OAuth client file described above. Give each Google Service
profile one role and an explicit account name. Keep the command running
until it reports the result. If the local callback listener has closed,
run login again and open the new link. Never reuse a callback URL or paste
one into a chat or log.

```sh
noko google auth login --account demo-read --service google-service:reader --no-browser --timeout 300
noko google auth login --account demo-write --service google-service:writer --no-browser --timeout 300
```

| Role | OAuth scope | Exact operation grants |
| --- | --- | --- |
| `reader` | `https://www.googleapis.com/auth/cloud-platform.read-only` | `projects.list`, `projects.get`, `services.list`, `services.get`, `keys.list`, `keys.get`, `iam.test`, `quotas.list`, `overrides.list` |
| `writer` | `https://www.googleapis.com/auth/cloud-platform` | `services.enable`, `overrides.create`, `overrides.update`, `keys.create`, `keys.restrict` |
| `deleter` | `https://www.googleapis.com/auth/cloud-platform` | `overrides.delete`, `projects.delete`, `projects.restore`, `keys.delete`, `keys.restore` |
| `admin` | `https://www.googleapis.com/auth/cloud-platform` | `billing.get`, `billing.link`, `billing.unlink` |

Each request requires a matching account login and role, live policy allowing
the operation grant and target, and the necessary Google Cloud permissions.
The `--grant` flag requests a specific operation grant. Authorization comes
from policy. Sharing an OAuth scope confers no additional role. A reader
cannot enable a service, and billing requires the admin role.

### Discover projects and read service state

`projects.list` discovers projects accessible to the reader. `services.get`
checks a service in one project. An explicit `ENABLED` or `DISABLED` response
reports service state. A failed request is an error.

```text
noko connector google-service projects.list --account demo-read --grant projects.list
noko connector google-service services.get --account demo-read --grant services.get \
  --project demo-cloud-123 --service maps.example.invalid
```

### Plan, apply and check status

The `--plan` mode may read current state without performing the
mutation. Inspect the account, operation, target, restrictions and expiry.
For `--apply`, use the intent ID and confirmation digest from that operation's
reviewed plan. Copy the returned values into `ID` and `DIGEST` for that
plan. The example project number and service name are fictional. A plan
expires after 300 seconds. Changed state, an incorrect confirmation, stale authority or an
already consumed intent prevents dispatch.

If a reply is lost or the result is uncertain, use `--status` with the same
account, grant and intent ID. Status reconciles the outcome without resending
the mutation. Insufficient evidence can leave `outcome_unknown`. Do not
automatically reapply.

#### Enable a service

Use the numeric part of `projects/N` returned by `projects.get`. Check the
specific service with `services.get`. The enabled-services list alone cannot
distinguish all service states.

```text
noko connector google-service services.enable --account demo-write --grant services.enable \
  --project 123456789 --service maps.example.invalid --plan
noko connector google-service services.enable --account demo-write --grant services.enable \
  --project 123456789 --service maps.example.invalid --apply "$ID" \
  --confirm "$DIGEST"
noko connector google-service services.enable --account demo-write --grant services.enable \
  --status "$ID"
```

#### Create a restricted API key

The new key is restricted to the named service. Noko returns sanitized
operation or resource metadata and keeps the key string out of the response.
Review this plan separately and use its own ID and digest.

```text
noko connector google-service keys.create --account demo-write --grant keys.create \
  --project 123456789 --service maps.example.invalid --plan
noko connector google-service keys.create --account demo-write --grant keys.create \
  --project 123456789 --service maps.example.invalid --apply "$ID" \
  --confirm "$DIGEST"
noko connector google-service keys.create --account demo-write --grant keys.create \
  --status "$ID"
```


### Stored workflow changes

A native step records its operation, account and typed operands. For example,
use the following value for the node's `native` field.

```json
{"op":"google-service.services.enable","account":"demo-write","project":"123456789","service":"maps.example.invalid"}
```

Keep the grant and approval outside the workflow definition. Register the
workflow in the local catalog and use `noko workflow catalog show` to get
its exact snapshot. Set `SNAPSHOT` to that value and `RUNSTORE` to a private
run store. This example assumes a step named `enable` after a literal entry.

```sh
noko connector google-service services.enable --account demo-write --grant services.enable \
  --plan --snapshot "$SNAPSHOT" --step enable
```

Review the returned target and set `ID` and `DIGEST` from this preview.
Use a fresh run ID in that store.

```sh
noko workflow run --store "$RUNSTORE" --run-id 7 --catalog-snapshot "$SNAPSHOT" \
  --authorize-launch --connector-grant google-service.services.enable@demo-write \
  --connector-apply "$ID" --connector-confirm "$DIGEST"
```

After an interruption check the intent with `--status "$ID"` as above.
Resume with the same run ID, grant and approval. The pinned snapshot stays
with the run. Resuming cannot repeat a change that already started.
Status can continue to check a saved operation after the preview expires.
See the [embedded connector guide](../odin/guides/text/connector.md) for
the exact resume command.
