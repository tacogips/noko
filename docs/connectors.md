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
Noko leaves browser launch to you. Complete Google's consent flow manually
before listing accounts or checking the new account's status. Consent requires
a connection to Google.

```text
noko google auth login --account demo-mail --service gmail:reader --no-browser
noko google auth accounts
noko google auth status --account demo-mail
```

See the [Google account guide](migration/noko-google-auth.md) for details.

## Google Service (in progress)

> **Preview only.** This checkout cannot execute the Cloud setup or commands
> below. Discovery lists read and write metadata for the `google-service`
> family. The proposed `odin/connectors/googleservice/` package and Cloud
> routes are in progress.

### Proposed account setup and grants

The proposed setup uses the Desktop OAuth client file described above and a
dedicated profile with one explicit Google Service role. These fictional
profiles illustrate separate reader and writer logins.

```text
noko google auth login --account demo-read --service google-service:reader --no-browser
noko google auth login --account demo-write --service google-service:writer --no-browser
```

| Role | OAuth scope | Operations |
| --- | --- | --- |
| `reader` | `https://www.googleapis.com/auth/cloud-platform.read-only` | Read Cloud resources and service state. |
| `writer` | `https://www.googleapis.com/auth/cloud-platform` | Enable services and create restricted API keys, subject to operation grants. |
| `deleter` | `https://www.googleapis.com/auth/cloud-platform` | Delete or restore approved resources, with separate grants for each operation. |
| `admin` | `https://www.googleapis.com/auth/cloud-platform` | Access and manage billing, subject to operation grants. |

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

The proposed `--plan` mode may read current state without performing the
mutation. Inspect the account, operation, target, restrictions and expiry.
For `--apply`, use the intent ID and confirmation digest from that operation's
reviewed plan. The values below are fictional. A plan expires after 300
seconds. Changed state, an incorrect confirmation, stale authority or an
already consumed intent prevents dispatch.

If a reply is lost or the result is uncertain, use `--status` with the same
account, grant and intent ID. Status reconciles the outcome without resending
the mutation. Insufficient evidence can leave `outcome_unknown`. Do not
automatically reapply.

#### Enable a service

```text
noko connector google-service services.enable --account demo-write --grant services.enable \
  --project demo-cloud-123 --service maps.example.invalid --plan
noko connector google-service services.enable --account demo-write --grant services.enable \
  --project demo-cloud-123 --service maps.example.invalid --apply demo-enable-intent \
  --confirm 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
noko connector google-service services.enable --account demo-write --grant services.enable \
  --status demo-enable-intent
```

#### Create a restricted API key

The new key would be restricted to `maps.example.invalid`. Results would
show only sanitized operation or resource metadata, never the key string.

```text
noko connector google-service keys.create --account demo-write --grant keys.create \
  --project demo-cloud-123 --service maps.example.invalid --plan
noko connector google-service keys.create --account demo-write --grant keys.create \
  --project demo-cloud-123 --service maps.example.invalid --apply demo-key-intent \
  --confirm fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210
noko connector google-service keys.create --account demo-write --grant keys.create \
  --status demo-key-intent
```
