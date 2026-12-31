# Saved Gmail actions

A saved Gmail step uses `noko-plan-2` and names a Google account alias explicitly. For example, register this as a catalog definition:

```json
{"format":"noko-plan-2","id":"mail-digest","entryStepId":"use","nodes":[{"id":"gmail","kind":"native","native":{"op":"gmail.digest","version":1,"account":"mail-reader","operands":{"q":"in:inbox","first":2}}}],"steps":[{"id":"use","nodeId":"gmail"}],"transitions":[]}
```

The catalog snapshot pins the compiled definition. Run the registered digest with the same reader login that collected the mailbox:

```sh
noko workflow register mail-digest.json
noko workflow catalog show mail-digest
noko workflow run --store /private/work/runs --run-id 11 \
  --catalog-snapshot TOKEN --authorize-launch \
  --connector-grant gmail.digest@mail-reader --connector-store-read
noko workflow resume --store /private/work/runs --run-id 11 \
  --authorize-launch --connector-grant gmail.digest@mail-reader --connector-store-read
```

Digest reads the committed collection for the exact login, query, and first-page size. Use the existing flat `gmail.collect` and `gmail.resume` steps to populate and continue that collection. Each digest identifies whether the collection is complete. Reopening returns the run's committed result, even when a later collection page has arrived.

## Operations and rights

Use `noko connector gmail --help --operations` for the list and `noko connector gmail OP --help --operation` for the exact operands and permissions. Every run and reopen needs `--authorize-launch --connector-grant gmail.OP@ACCOUNT`.

| Operations | Google login | Additional rights and operands |
|---|---|---|
| `profile`, `labels`, `message_get`, `messages_list`, `messages_search`, `thread_get`, `threads_list` | `gmail:reader` | Use `id` for get. List and search take `q`, integer `first` from 1 to 100, and `after`. Search requires `q`. Default `first` is 25. |
| `attachment_get` | `gmail:reader` | Use `message` and `id`. To save decoded bytes, set `save` to a canonical absolute path in a private owner-controlled directory and repeat it with `--connector-create-grant PATH`. The target must be absent at launch. Publication is exclusive. |
| `digest` | `gmail:reader` | Require `q`, optionally set integer `first`, and give `--connector-store-read`. |
| `drafts_list`, `draft_get` | `gmail:draft` | Draft get takes `id`. List takes `q`, integer `first`, and `after`. |
| `draft_create_mail`, `draft_update`, `draft_delete`, `draft_reply`, `draft_forward` | `gmail:draft` | Review each change. Update and delete take `id`. Create and update may set `thread`. Replies and forwards take `message` and require `--connector-reader-grant message_get`. |
| `send_message`, `send_reply`, `send_forward` | `gmail:sender` | Review each send and give `--allow-send`. Send message may set `thread`. Replies and forwards take `message` and require `--connector-reader-grant message_get`. |
| Modify labels on messages or threads, batch modify, trash and untrash | `gmail:threads` | Review and give `--allow-modify --connector-target TARGET`. Use `id` for one resource or `ids` for an ordered comma-separated batch. Label modification also accepts `add` and `remove`. |
| Permanently delete messages, threads, or a batch of messages | `gmail:message-box` | Review and give `--allow-delete --connector-target TARGET`. Use `id` or the complete ordered `ids` batch. |
| `create_label`, `update_label`, `delete_label` | `gmail:threads` | Review and give `--allow-labels --connector-target TARGET`. Create confirms the new name. Update and delete confirm `id`. Create and update take `label`, a string containing the JSON object. |
| `import_message`, `insert_message` | `gmail:message-box` | Review with `--raw -` and give `--allow-import` or `--allow-insert`, respectively. Use `rawSha256` over the decoded RFC822 bytes. |

Grant flags in the table apply on review, run, and reopen where relevant. Attachment save and digest take their extra rights on run and reopen. A batch confirmation repeats the IDs in source order. Draft or send mail takes a `mailSha256` operand over the exact JSON input bytes. Supply `--mail -` at review. Embed attachments in that JSON. For an RFC822 forward attachment set `"as-attachment":true` in the definition. The dedicated flat `gmail.draft_create` route remains available for its existing reviewed draft format.

MessageBox review reads base64url from stdin, with optional padding. It accepts up to 25 MiB decoded. Optional operands are the literal array `labelIds`, `threadId`, `internalDateSource` with `dateHeader` or `receivedTime`, and a Boolean `deleted`. Import also accepts Booleans `neverMarkSpam` and `processForCalendar`. Use the dedicated insert allowance for insertion and the import allowance for import.

## Review, execute, and reopen a send

For `gmail.send_message`, register a step with numeric version 1, your explicit sender account, and the SHA-256 of the private JSON as `operands.mailSha256`. Use the snapshot from catalog show and the definition's actual step ID. Here `private-mail.json` is a file held by the operator and redirected to stdin:

```sh
noko connector gmail send_message --account mail-sender --grant send_message \
  --plan --snapshot TOKEN --step use --allow-send --mail - < private-mail.json
noko workflow run --store /private/work/runs --run-id 12 \
  --catalog-snapshot TOKEN --authorize-launch \
  --connector-grant gmail.send_message@mail-sender --allow-send \
  --connector-apply ID --connector-confirm DIGEST
noko connector gmail send_message --account mail-sender --grant send_message --status ID
```

Review privately. Check the actual recipients, subject, thread, attachment details, byte counts, and request commitment. Approval expires after five minutes and authorizes one dispatch. For reply and forward, Noko checks the original again before dispatch. A changed original requires a new review. Saved `send_draft` is held pending provider support for binding reviewed draft contents atomically at submission.

Reopen the same run with `noko workflow resume`, the original run ID and the same authorization flags, including the original approval and confirmation. The stored snapshot and workflow journal identify the run. Status reads local evidence with the same original Google login. `applied` records a checked provider response. `accepted_unread` records acceptance without a complete checked response. `outcome_unknown` records an unresolved dispatch. Reconcile those outcomes in Gmail before giving a new approval. Inbox delivery is a separate provider outcome.
