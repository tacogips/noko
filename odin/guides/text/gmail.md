# noko gmail

Read and manage mail in a connected account. The default account is `google-personal`.

## Commands

```text
noko gmail profile [--account NAME]
noko gmail labels [--account NAME]
noko gmail message get --id ID
noko gmail messages list [--q QUERY] [--first N] [--after CURSOR]
noko gmail messages search --q QUERY [--first N] [--after CURSOR]
noko gmail thread get --id ID
noko gmail threads list [--q QUERY] [--first N] [--after CURSOR]
noko gmail attachment get --message ID --id ID [--save PATH]
noko gmail collect --q QUERY [--first N]
noko gmail resume --q QUERY [--first N]
noko gmail digest --q QUERY [--first N]
noko gmail drafts list [--q QUERY] [--first N] [--after CURSOR]
noko gmail draft get --id ID
noko gmail draft delete --id ID
noko gmail draft create --mail FILE [--thread ID] [--attach PATH]...
noko gmail draft update --id ID --mail FILE [--thread ID] [--attach PATH]...
noko gmail draft reply --message ID --mail FILE [--attach PATH]...
noko gmail draft forward --message ID --mail FILE [--as-attachment] [--attach PATH]...
noko gmail send message --mail FILE [--thread ID] [--attach PATH]... --allow-send
noko gmail send reply --message ID --mail FILE [--attach PATH]... --allow-send
noko gmail send forward --message ID --mail FILE [--as-attachment] [--attach PATH]... --allow-send
noko gmail send draft --id ID --allow-send
noko gmail mailbox OP [--account NAME] OPERANDS GRANT --confirm TARGET
```

## Examples

```sh
noko gmail labels --account "$ACCOUNT"
noko gmail collect --account "$ACCOUNT" --q 'in:inbox' --first 25
noko gmail mailbox trash-thread --account "$ACCOUNT" --id "$THREAD" --allow-modify --confirm "$THREAD"
```

## Notes

Select the account with `--account NAME` on sign-in and each Gmail command.
Use `noko google auth login --account NAME --service ROLE` with `gmail:reader`
for reads, `gmail:draft` for drafts or `gmail:sender` for sending. See
`noko help google` and `noko gmail --help`.

### Reads, drafts and sends

Use the returned `nextPageToken` as `--after` on the same list or search.
With `--save`, attachment bytes go to a new private file. Without it, stdout
reports identity and size. Keep mail output, attachments and cursors private.

Collect saves finished pages locally. After interruption, use `resume` with
the same account and query. Use `digest` for an offline summary, including
when collection finished but its report was lost.

For direct draft and send commands, use a mail JSON file or `--mail -` for
stdin. Draft deletion is permanent. Sending requires `--allow-send`.
If delivery is uncertain, check Drafts or Sent before trying again. If Gmail
accepted a change but the receipt could not be read or printed, stop there.

### Mailbox changes

| Grant | Operations and operands |
| --- | --- |
| `--allow-modify` | `modify-message-labels` or `modify-thread-labels` with `--id ID`, or `batch-modify-message-labels` with `--ids IDS`. Each supports `--add IDS` and `--remove IDS`. |
| `--allow-modify` | `trash-message`, `untrash-message`, `trash-thread` or `untrash-thread` with `--id ID`. |
| `--allow-delete` | `delete-message` or `delete-thread` with `--id ID`, or `batch-delete-messages` with `--ids IDS`. Deletion is permanent. |
| `--allow-labels` | `create-label --label JSON`, `update-label --id ID --label JSON` or `delete-label --id ID`. |

Use one matching grant. Confirm the exact ID, entire comma-separated batch
in order, or decoded name of the new label. Supply a JSON object for label
definitions. Gmail assigns new IDs. System label definitions are protected.
Membership changes can use system label IDs.

Sign in for `gmail:threads` (literal Gmail modify scope) for
`--allow-modify` or `--allow-labels`. Sign in for `gmail:message-box`
(full-mail scope) for `--allow-delete`. Read, draft and send grants cover
their own operations.

For `outcome_unknown`, inspect the mailbox before retrying. If Gmail
accepted the change but its receipt failed, do not repeat it. Mailbox exits
are 0 for success, 2 for invalid arguments, 3 for refused permission or
sign-in, 5 for provider, transport, receipt or storage failure, and 6 for
cancellation before the request could be delivered.

### Stored workflows

Register a `noko-plan-2` definition with `noko workflow register FILE`.
Use one Gmail `native` step alongside literal, pass or fail steps. Copy the
snapshot token from `noko workflow catalog show WORKFLOW` and inspect the
saved source with `noko workflow catalog export WORKFLOW`. The local build
needs the matching Gmail handler.

- `gmail.collect` and `gmail.resume` need an explicit account signed in for
  the exact `gmail:reader` scopes and `q` of 1-4,096 UTF-8 bytes without
  control bytes. `first` is 1-100 (default 25).
- `gmail.draft_create` needs an explicit account with the exact
  `gmail:draft` scopes (readonly and compose) and `mailSha256`, the
  lowercase SHA-256 of the exact mail JSON bytes.

```sh
noko workflow run --store "$ROOT" --run-id 1 --catalog-snapshot "$SNAPSHOT" \
  --authorize-launch --connector-grant "gmail.collect@$ACCOUNT"
noko workflow status --store "$ROOT" --run-id 1
noko workflow resume --store "$ROOT" --run-id 1 \
  --authorize-launch --connector-grant "gmail.collect@$ACCOUNT"
```

Workflow resume uses the saved snapshot and original authorization. Check
status for the committed receipt. To continue the mailbox scan after a
failed or uncertain run, start a fresh run of a separately registered
`gmail.resume` step with `gmail.resume@ACCOUNT` and the original account,
query and page size. Its private checkpoint is scoped to the local owner,
account and original sign-in. Replacement sign-ins cannot take it over.
Reports give committed pages, total unique messages and `complete` and omit
mail contents and cursors. A completed checkpoint returns zero new
pages without calling Gmail or refreshing OAuth.

### Reviewed workflow drafts

Preview the draft with stdin JSON containing `from`, `to` (one recipient),
`subject` and `text`. Review the mail and its hash against the preview.
Apply the approval within five minutes using a fresh run ID.

```sh
noko connector gmail draft_create --account "$ACCOUNT" --grant draft_create \
  --plan --snapshot "$SNAPSHOT" --step draft --mail - < "$MAIL"
noko workflow run --store "$ROOT" --run-id 2 --catalog-snapshot "$SNAPSHOT" \
  --authorize-launch --connector-grant "gmail.draft_create@$ACCOUNT" \
  --connector-apply "$APPROVAL" --connector-confirm "$CONFIRMATION"
noko connector gmail draft_create --account "$ACCOUNT" --grant draft_create \
  --status "$APPROVAL"
```

For the same run, use `workflow resume` with its store, run ID and
authorization, omitting `--catalog-snapshot`. Each approval applies to one
draft. After `outcome_unknown`, check local approval status and Gmail Drafts
before approving another creation. Resume cannot dispatch that draft again.
Stored Gmail workflows support reads and draft creation only.

If a finished native catalog run ends with a literal step after drafting,
`noko session result N --store ROOT` prints the saved literal bytes without
changing Gmail or the run store.

Keep OAuth tokens, mail JSON and draft approvals out of shared logs. Use only
synthetic tokens and private fixture stores for offline tests. See the Noko
repository's `docs/operations/gmail-workflows.md` for examples and recovery.
