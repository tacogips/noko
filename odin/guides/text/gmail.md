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

If a saved catalog workflow creates a Gmail draft and then reaches a literal
step as its final output, use `noko session result N --store ROOT` after the
run completes. It writes the saved workflow's literal bytes. Reading the
result leaves Gmail and the run store untouched.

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

### Stored workflow steps

A local catalog workflow can store one native Gmail step alongside ordinary
literal, pass and fail steps. Use `noko-plan-2` and place the Gmail operation
under the step's native node. The version-1 operands are:

```json
{"op":"gmail.collect","account":"reader","q":"in:inbox","first":2}
{"op":"gmail.resume","account":"reader","q":"in:inbox","first":2}
{"op":"gmail.draft_create","account":"drafter","mailSha256":"abababababababababababababababababababababababababababababababab"}
```

Use an explicit Google account name. Read steps need a query of 1–4,096 UTF-8
bytes without control bytes. `first` accepts 1–100 and defaults to 25. The
collection operations require the exact `gmail:reader` scope set and permit
writes to the private collection checkpoint for that account and sign-in.
Draft approval uses the exact `gmail:draft` scope set and binds to the
hash of the separately supplied message. This workflow path has no send
operation.

Register the file, then copy the snapshot token from
`noko workflow catalog show WORKFLOW`. Use
`noko workflow catalog export WORKFLOW` to inspect the stored source.

```sh
noko workflow register workflows/inbox.json
noko workflow catalog show inbox
noko workflow run --store "$RUNSTORE" --run-id 1 --catalog-snapshot "$SNAPSHOT" --authorize-launch --connector-grant gmail.collect@reader
noko workflow resume --store "$RUNSTORE" --run-id 1 --authorize-launch --connector-grant gmail.collect@reader
```

Workflow resume reopens the selected run's saved snapshot and requires the
same authorization to continue. A changed catalog head does not change this
run. Use `noko workflow status --store "$RUNSTORE" --run-id 1` to inspect
the committed receipt after an interruption.

After a failed or uncertain collection, launch a separately registered
`gmail.resume` step in a fresh run with `--connector-grant gmail.resume@reader`
and the original account, query and `first`. This continues the mailbox
checkpoint. Reopening the original workflow never restarts a committed or
uncertain Gmail dispatch. Signing in again under the same account name
cannot take over the saved sign-in or its collection.

A draft launch requires `--connector-grant gmail.draft_create@drafter`
and the reviewed `--connector-apply ID --connector-confirm DIGEST` pair.
If draft delivery is uncertain, inspect the approval's status before taking
any action on the message. Workflow resume never issues a second draft
request for that started ticket. Stored launch requires the corresponding
collector or draft handler to be installed in the local build.
### Stored workflow collection

Sign in to a named account with the exact `gmail:reader` service. Register a
`noko-plan-2` definition with one native Gmail step. Its `native` object is
`{"op":"gmail.collect","account":"reader","q":"in:inbox","first":2}`.
The query and explicit account are required. `first` is the page size, from 1
to 100, and defaults to 25. Use `noko workflow catalog show ID` to get the
snapshot token.

```sh
noko workflow run --store "$ROOT" --run-id 1 --catalog-snapshot "$COLLECT_SNAPSHOT" --authorize-launch --connector-grant gmail.collect@reader
noko workflow resume --store "$ROOT" --run-id 1 --authorize-launch --connector-grant gmail.collect@reader
```

The grant covers Gmail reads for collection and a private local checkpoint.
The checkpoint is scoped to your local owner, account and original sign-in.
A replacement sign-in cannot continue it. The report contains this invocation's
committed page count, the total unique message count and `complete`. Mail
contents and cursors stay out of the report.

Workflow resume uses the saved snapshot and the original grant. It can recover
a receipt or report an uncertain start. To continue the mailbox scan after a
failed or uncertain run, register a separate definition with `gmail.resume`
and the same account, query and page size. Launch it with a fresh run ID and
its own snapshot and grant.

```sh
noko workflow run --store "$ROOT" --run-id 2 --catalog-snapshot "$RESUME_SNAPSHOT" --authorize-launch --connector-grant gmail.resume@reader
```

Only uncommitted reads may recur. A completed checkpoint returns zero new
pages without a Gmail request or OAuth refresh. These workflow grants authorize
no draft, send or mailbox change.

## Reviewed workflow drafts

Use a Google account signed in for `gmail:draft` with exactly the Gmail
readonly and compose scopes. A stored workflow's `gmail.draft_create` step
names that account and the lowercase SHA-256 of the exact mail JSON bytes
in `mailSha256`.

Send the mail JSON to the preview on stdin. Its four fields are `from`,
`to` (an array with one recipient), `subject` and `text`.

```sh
noko connector gmail draft_create --account drafter --grant draft_create \
  --plan --snapshot "$SNAPSHOT" --step draft --mail - < mail.json
```

Review the supplied mail and confirm its hash against the preview. The
preview returns an approval ID, confirmation digest, frozen request digest
and expiry. Apply the approval within five minutes using a fresh run ID.

```sh
noko workflow run --store "$RUNS" --run-id 42 --catalog-snapshot "$SNAPSHOT" \
  --authorize-launch --connector-grant gmail.draft_create@drafter \
  --connector-apply "$APPROVAL" --connector-confirm "$CONFIRMATION"
```

For the same run, use `workflow resume` with the same store, run ID and
authorization options. Omit `--catalog-snapshot` on resume.

```sh
noko connector gmail draft_create --account drafter --grant draft_create \
  --status "$APPROVAL"
```

Status uses local evidence and reports `ready`, `expired`, `created`,
`rejected` or `outcome_unknown`. Check Gmail Drafts before approving another
creation after `outcome_unknown`. Each approval permits one draft creation.
This workflow surface has no send operation.
