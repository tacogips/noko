# noko connector

Use local connectors or opt into a service connector. The local host is read-only and offline. It serves
the document detect and convert operations and PDF info. Results are untrusted data.

## Commands

```text
noko connector list
noko connector google-service --help
noko connector create --store ABS
noko connector install --store ABS --store-id HEX --operation ID --release N --generation G --pin HEX
noko connector inspect --store ABS --store-id HEX --operation ID
noko connector activate --store ABS --store-id HEX --operation ID --generation G --pin HEX --authorize-read --directory ABS --file LEAF --content-digest HEX --expires TIME
noko connector resolve --store ABS --store-id HEX --operation ID --generation G --pin HEX --directory ABS --file LEAF
noko connector invoke --store ABS --store-id HEX --operation ID --generation G --pin HEX --directory ABS --file LEAF
noko connector revoke --store ABS --store-id HEX --operation ID --generation G --pin HEX
noko connector remove --store ABS --store-id HEX --operation ID --generation G --pin HEX
noko connector upgrade --store ABS --store-id HEX --operation ID --generation G --pin HEX --release N --new-pin HEX
```

## Examples

```sh
noko connector list
noko connector create --store "$STORE"
noko connector google-service projects.list --account cloud-read --grant projects.list
noko connector google-service projects.get --account cloud-read --grant projects.get --project demo-project
noko connector google-service services.list --account cloud-read --grant services.list --project 123456789
```

## Notes

For local connectors, `activate --authorize-read` grants one file read until TIME, written as
YYYY-MM-DDTHH:MM:SSZ. Each call prints one JSON object. See `noko connector --help`.
Exit 0 ok, 1 failure, 2 usage or refusal, 3 stale generation or existing store, 4 unknown write,
130 cancelled. See also `noko help document`.

Google Service uses the network and requires an explicit account and exact operation grant.
Choose one role per account. Pass the operation name unchanged as `--grant`.

| Role | Operations |
| --- | --- |
| reader | `projects.list`, `projects.get`, `services.list`, `services.get`, `keys.list`, `keys.get`, `iam.test`, `quotas.list`, `overrides.list` |
| writer | `services.enable`, `overrides.create`, `overrides.update`, `keys.create`, `keys.restrict` |
| deleter | `projects.delete`, `projects.restore`, `keys.delete`, `keys.restore`, `overrides.delete` |
| admin | `billing.get`, `billing.link`, `billing.unlink` |

Sign in for your role.

```sh
noko google auth login --account cloud-read --service google-service:reader --no-browser --timeout 300
noko google auth login --account cloud-write --service google-service:writer --no-browser --timeout 300
```

Finish in the running command. If it expires, rerun login and use the fresh sign-in link.
Never paste a callback URL.

`services.list` takes a project number and lists enabled services only.
Get the number in `projects/N` via separately granted `projects.get`.
Check a service with `services.get`. Absence from the list does not prove it is disabled.

Preview each change with `--plan`. Review the target and effect before confirming it.

```sh
noko connector google-service services.enable --account cloud-write --grant services.enable --project 123456789 --service api.example --plan
noko connector google-service services.enable --account cloud-write --grant services.enable --project 123456789 --service api.example --apply "$ID" --confirm "$DIGEST"
noko connector google-service services.enable --account cloud-write --grant services.enable --status "$ID"
noko connector google-service keys.create --account cloud-write --grant keys.create --project 123456789 --service api.example --plan
```

Apply the reviewed preview ID and digest to the same account and target.
Status uses the ID and saved target. Plan workflows with `--plan --snapshot SNAPSHOT --step STEP`.

Register a workflow with operation, account and typed operands in its native step.
Copy the exact snapshot from `noko workflow catalog show`, preview that step
and launch with its ID and confirmation within five minutes of approval.

```sh
noko connector google-service services.enable --account cloud-write --grant services.enable --plan --snapshot "$SNAPSHOT" --step enable
noko workflow run --store "$RUNSTORE" --run-id 1 --catalog-snapshot "$SNAPSHOT" --authorize-launch --connector-grant google-service.services.enable@cloud-write --connector-apply "$ID" --connector-confirm "$DIGEST"
noko workflow resume --store "$RUNSTORE" --run-id 1 --authorize-launch --connector-grant google-service.services.enable@cloud-write --connector-apply "$ID" --connector-confirm "$DIGEST"
noko connector google-service services.enable --account cloud-write --grant services.enable --status "$ID"
```

Resume uses the saved snapshot and never repeats a started change.
After interruption, status can poll saved operations even after approval expires.
If the reply was lost before Noko saved the operation ID, status reports `outcome_unknown`.


Use `noko service effects --profile reader --id noko.document.detect` to compare the direct
document CLI with the activated connector form. The comparison shows the shipped release caps
and the required private-directory grant. The installed invocation still requires its own
activation for the store ID, release pin, generation, exact file digest, byte caps and expiry.
The comparison opens no installation and conveys no directory access.

## Wrike, Resend and Google Document OCR

On macOS, offline lists show each executable operation's canonical grant,
example, effect and required account authority.

```sh
noko connector wrike --help --operations
noko connector resend --help --operations
noko connector google-document-ocr --help --operations
noko connector wrike tasks.get --help --operation
noko connector resend emails.send --help --operation
noko connector google-document-ocr projects.locations.processors.process --help --operation
```

Use the exact listed suffix for operation help. Set `native.op` to `FAMILY.OP`.
Register with `noko workflow register FILE --output json` and get the snapshot
with `noko workflow catalog show ID`. Launch authority is supplied separately
with the exact `--connector-grant FAMILY.OP@ACCOUNT` and the reviewed rights
for that operation. See `docs/connectors/service-workflow-discovery.md` for
example definitions and catalog commands.

## Saved Google productivity

Use the offline operation lists for Docs, Sheets, Drive, Calendar and Gmail.
The detail page shows the account role, exact saved fields, launch grant and
an example `native` object with synthetic values.

```sh
noko connector docs --help --operations
noko connector sheets values_update --help --operation
noko connector drive files_export --help --operation
noko connector calendar free_busy --help --operation
noko connector gmail digest --help --operation
```

Put one native node in an ordinary step of a `noko-plan-2` workflow.
Register it, then take the snapshot from `noko workflow catalog show ID`.
Use `--connector-grant FAMILY.OP@ACCOUNT` on run and resume. For a remote
change, review the exact snapshot and step with `--plan --snapshot TOKEN
--step STEP`, then pass the preview ID and digest with `--connector-apply`
and `--connector-confirm`. Repeat applicable secondary rights on resume.
Use `noko gdocs --help`, `noko calendar --help` and `noko gmail --help` for
direct commands. See `docs/connectors/saved-google-productivity.md` for
definitions, secondary rights and recovery examples.

## Native social, video, advertising and analytics

Use `noko help connector FAMILY` for setup and `noko connector FAMILY --help --operations`
for the executable operation list. Each operation has separate offline help at
`noko connector FAMILY OP --help --operation`.

The native families are `x`, `youtube`, `thread`, `instagram`, `tiktok-business`,
`google-marketing`, `google-analytics`, and `meta-marketing`. Use the exact account
and operation grant shown by family and operation help. See
`docs/connectors/social-native-discovery.md` for discovery, saved effects and status.
