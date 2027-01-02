# Gmail workflows in Noko

Use `noko help gmail` for the command guide and `noko gmail --help` for direct
Gmail options. Stored workflows require a local Noko build with the matching
Gmail collection or reviewed draft handler. Use named Google sign-ins and
keep the workflow project, run store and mail files private.

## Collect a mailbox search

Sign in with `noko google auth login --account reader --service gmail:reader`.
Save this definition as `inbox.json` in the workflow project.

```json
{
  "format": "noko-plan-2",
  "id": "inbox",
  "entryStepId": "collect",
  "nodes": [
    {
      "id": "collect",
      "kind": "native",
      "native": {"op": "gmail.collect", "account": "reader", "q": "in:inbox", "first": 2}
    }
  ],
  "steps": [{"id": "collect", "nodeId": "collect"}],
  "transitions": []
}
```

Register and inspect the definition. Copy the `snapshot` field from catalog show
into `SNAPSHOT`. Use a private run-store path for `ROOT` and an unused run ID.

```sh
noko workflow register inbox.json
noko workflow catalog show inbox
noko workflow catalog export inbox
noko workflow run --store "$ROOT" --run-id 1 --catalog-snapshot "$SNAPSHOT" \
  --authorize-launch --connector-grant gmail.collect@reader
```

The report's `pages` counts pages committed during this invocation.
`messages` counts all unique messages in the checkpoint, and `complete`
marks the end of the scan. The report omits mail contents and cursors.
The grant covers Gmail reads and the private checkpoint.

### Recover the run or continue the scan

Inspect the existing run after interruption. To reopen it, pass the same
authorization as before. Noko uses the run's saved snapshot even if the
catalog head has changed. It can recover a committed receipt or report an
uncertain start. It does not restart a committed or uncertain Gmail dispatch.

```sh
noko workflow status --store "$ROOT" --run-id 1
noko workflow resume --store "$ROOT" --run-id 1 \
  --authorize-launch --connector-grant gmail.collect@reader
```

To continue collecting after a failed or uncertain run, copy `inbox.json`
to `inbox-resume.json`, set the workflow ID to `inbox-resume` and change
`native.op` to `gmail.resume`. Keep the original sign-in, account, query
and page size. The local owner, account and original sign-in identify the
private checkpoint. A replacement sign-in under the same account name
cannot take it over.

```sh
noko workflow register inbox-resume.json
noko workflow catalog show inbox-resume
noko workflow run --store "$ROOT" --run-id 2 --catalog-snapshot "$RESUME_SNAPSHOT" \
  --authorize-launch --connector-grant gmail.resume@reader
```

Use the snapshot from the second catalog show as `RESUME_SNAPSHOT`.
Only uncommitted reads may recur. A completed checkpoint reports zero new
pages without a Gmail request or OAuth refresh. For a direct CLI collection
whose report was lost, use `noko gmail digest --account NAME --q QUERY` to
read its local summary.

## Create one reviewed draft

Sign in with `noko google auth login --account drafter --service gmail:draft`.
Use the exact Gmail readonly and compose scopes. Prepare a private mail JSON
file with the signed-in sender, exactly one recipient in `to`, `subject` and
`text`. This example uses synthetic addresses.

```json
{"from":"sender@example.test","to":["reader@example.test"],"subject":"Draft review","text":"Example draft"}
```

Calculate the SHA-256 of the exact file bytes, including any final newline.
Place the 64 lowercase hex digits in the `mailSha256` field before
registering. The mail itself stays outside the workflow definition.

```json
{
  "format": "noko-plan-2",
  "id": "review-draft",
  "entryStepId": "draft",
  "nodes": [
    {
      "id": "draft",
      "kind": "native",
      "native": {"op": "gmail.draft_create", "account": "drafter", "mailSha256": "REPLACE_WITH_MAIL_FILE_SHA256"}
    },
    {"id": "finish", "kind": "literal", "text": "Draft workflow finished"}
  ],
  "steps": [
    {"id": "draft", "nodeId": "draft"},
    {"id": "finish", "nodeId": "finish"}
  ],
  "transitions": [
    {"fromStepId": "draft", "target": {"kind": "local", "toStepId": "finish"}}
  ]
}
```

Save the definition as `review-draft.json`. Register it and copy the
catalog snapshot to `DRAFT_SNAPSHOT`. Preview from the unchanged mail file.

```sh
noko workflow register review-draft.json
noko workflow catalog show review-draft
noko connector gmail draft_create --account drafter --grant draft_create \
  --plan --snapshot "$DRAFT_SNAPSHOT" --step draft --mail - < "$MAIL"
```

Review the mail and compare the file hash with the preview's `mailSha256`.
The preview also returns the frozen request hash (`requestSha256`), expiry
(`expiresAt`), approval ID (`id`) and confirmation digest (`confirmation`).
Copy the last two to `APPROVAL` and `CONFIRMATION`. Apply within five
minutes using a fresh run ID. The approval authorizes one draft creation.

```sh
noko workflow run --store "$ROOT" --run-id 42 --catalog-snapshot "$DRAFT_SNAPSHOT" \
  --authorize-launch --connector-grant gmail.draft_create@drafter \
  --connector-apply "$APPROVAL" --connector-confirm "$CONFIRMATION"
```

To reopen run 42, use `workflow resume` with the same store, run ID, grant,
approval and confirmation. Omit `--catalog-snapshot`. Resume never issues a
second draft request for a started ticket.

```sh
noko connector gmail draft_create --account drafter --grant draft_create --status "$APPROVAL"
noko workflow status --store "$ROOT" --run-id 42
```

Approval status reads local evidence and reports `ready`, `expired`,
`created`, `rejected` or `outcome_unknown`. On `outcome_unknown`, check
Gmail Drafts before approving another creation. Once the run above completes,
`noko session result 42 --store "$ROOT"` prints the final literal bytes. The
result read leaves Gmail and the run store untouched.

## Confirm direct mailbox changes

The shell examples assume you have signed in to `ACCOUNT` for the required
role. For `--allow-delete`, sign in for `gmail:message-box`. `IDS` holds the
comma-separated message IDs in the order you intend to confirm. Batch
deletion is permanent.

```sh
noko gmail mailbox batch-delete-messages --account "$ACCOUNT" \
  --ids "$IDS" --allow-delete --confirm "$IDS"
```

For `--allow-labels` or `--allow-modify`, sign in for `gmail:threads`.
When creating a label, confirm the decoded label name.

```sh
noko gmail mailbox create-label --account "$ACCOUNT" \
  --label '{"name":"Receipts"}' --allow-labels --confirm Receipts
```

If the outcome is unknown, inspect the mailbox before retrying. If Gmail
accepted the change and receipt recovery failed, leave the change in place.

## Protect mail and test credentials

Keep OAuth access and refresh tokens, message contents, attachments,
collection cursors and approval data out of shared logs. Use a private
sign-in and run store for production. The examples above are command
templates. For offline acceptance use the repository's fixture-controlled
CLI tests with a private temporary HOME, synthetic mail and synthetic
access and refresh tokens. Keep the test tokens and endpoints confined to
the loopback fixture. A catalog snapshot selects saved source, a cursor
continues a listing, and a draft approval confirms a frozen request.
Keep each value in its matching option.
