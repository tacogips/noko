# noko gmail

Read and manage mail in a connected account. The default account is `google-personal`.

## Commands

```text
noko gmail message get --account NAME --id ID
noko gmail messages list --account NAME [--first N] [--after CURSOR]
noko gmail messages search --account NAME --q QUERY [--first N] [--after CURSOR]
noko gmail collect --account NAME
noko gmail resume --account NAME
noko gmail digest --account NAME
noko gmail profile --account NAME
noko gmail labels --account NAME
noko gmail thread get --account NAME --id ID
noko gmail threads list --account NAME [--first N] [--after CURSOR]
noko gmail attachment get --account NAME --message ID --id ID
```

## Examples

```sh
noko gmail labels --account "$ACCOUNT"
```

## Notes

For account sign-in, see `noko help google`. For draft and send commands, see `noko gmail --help`.

### Mailbox changes

Use `noko gmail mailbox OP [--account NAME] OPERANDS GRANT --confirm TARGET`.

| Grant | Operations and operands |
| --- | --- |
| `--allow-modify` | `modify-message-labels` or `modify-thread-labels` with `--id ID`. `batch-modify-message-labels` with `--ids IDS`. Each supports `--add IDS` and `--remove IDS`. |
| `--allow-modify` | `trash-message`, `untrash-message`, `trash-thread` or `untrash-thread` with `--id ID`. |
| `--allow-delete` | `delete-message` or `delete-thread` with `--id ID`. `batch-delete-messages` with `--ids IDS`. Deletion is permanent. |
| `--allow-labels` | `create-label --label JSON`, `update-label --id ID --label JSON` or `delete-label --id ID`. |

Use one matching grant. Confirm the exact ID, the entire comma-separated batch in order, or the
decoded name of a new label. Supply label definitions as a JSON object. Gmail assigns the ID
on creation. System label definitions are protected. Membership changes can use system label IDs.

`--allow-modify` and `--allow-labels` require the literal Gmail modify scope. Sign in with
`noko google auth login --service gmail:threads`. `--allow-delete` requires the full-mail
scope. Sign in with `noko google auth login --service gmail:message-box`. Use `--account NAME`
on the sign-in and operation to select a named account. Read, draft, and send permissions
alone cannot authorize mailbox changes.

```sh
noko gmail mailbox trash-thread --id "$THREAD" --allow-modify --confirm "$THREAD"
noko gmail mailbox batch-delete-messages --ids "$IDS" --allow-delete --confirm "$IDS"
noko gmail mailbox create-label --label '{"name":"Receipts"}' --allow-labels --confirm Receipts
```

If the command reports `outcome_unknown`, inspect the mailbox before trying again. If Gmail
accepted the change but the receipt could not be read or printed, do not repeat the command.

Mailbox exit codes include 0 for success, 2 for invalid arguments, 3 for refused permission
or sign-in, 5 for provider, transport, receipt or storage failures, and 6 for cancellation
before a request could be delivered.
