# Reviewed Gmail drafts in stored workflows

On macOS, sign in with a Google account for `gmail:draft` using the Gmail
readonly and compose scopes. Choose the account alias explicitly on every
command.

```sh
noko google auth login --account drafter --service gmail:draft --no-browser --timeout 300
```

Keep the message in a private file. The input is a single UTF-8 JSON object
up to 64 KiB, with a sender, exactly one recipient and nonempty subject and
text. For example

```json
{"from":"sender@example.test","to":["reader@example.test"],"subject":"Review","text":"Please review the proposal."}
```

Hash the exact bytes of the file, including any final newline. Use that
lowercase SHA-256 in the native node of a `noko-plan-2` workflow.

```json
{"op":"gmail.draft_create","account":"drafter","mailSha256":"REPLACE_WITH_64_LOWERCASE_HEX_DIGITS"}
```

Register and inspect the workflow to obtain its snapshot token. Pass that
token and the step ID to the preview command. The preview checks the local
account binding and reads the mail from stdin.

```sh
noko workflow register workflow.json
noko workflow catalog show review
noko connector gmail draft_create --account drafter --grant draft_create \
  --plan --snapshot "$SNAPSHOT" --step draft --mail - < mail.json
```

Review the supplied message and check its SHA-256 against `mailSha256` in
the preview. The preview also returns `requestSha256` for the frozen Gmail
request, `expiresAt` in Unix seconds, `id` and `confirmation`. Keep the
approval values private. The approval expires five minutes after issue.

```sh
noko workflow run --store "$RUNS" --run-id 42 --catalog-snapshot "$SNAPSHOT" \
  --authorize-launch --connector-grant gmail.draft_create@drafter \
  --connector-apply "$APPROVAL" --connector-confirm "$CONFIRMATION"
```

The worker consumes the approval durably before attempting creation.
Success returns the draft ID and `created` in the workflow receipt. The
worker can create a draft only. The preview does not accept attachments,
threads, replies or additional recipients.

Use the original authorization options to resume the same run. Resume uses
the saved snapshot and does not issue the draft request a second time.

```sh
noko workflow resume --store "$RUNS" --run-id 42 \
  --authorize-launch --connector-grant gmail.draft_create@drafter \
  --connector-apply "$APPROVAL" --connector-confirm "$CONFIRMATION"

noko connector gmail draft_create --account drafter --grant draft_create \
  --status "$APPROVAL"
```

Status opens authenticated local evidence for that account and ID. It remains
available after the approval expires or the account signs out.

| Status | Meaning |
| --- | --- |
| `ready` | The approval is current and its frozen request is available. |
| `expired` | The unused approval expired. Status removes its private request body. |
| `created` | The checked receipt contains the Gmail draft ID as `draftId`. |
| `rejected` | Gmail gave a definitive refusal and the worker saved it. |
| `outcome_unknown` | Consumption or delivery lacks a checked terminal receipt. Reconcile in Gmail Drafts before creating a new approval. |

A lost response, an interrupted run after consumption or a failed receipt
publication can leave `outcome_unknown`. Reopening status or resuming the
run preserves the one-use boundary. Successful consumption removes the
private request body and keeps authenticated digests and evidence for status.
