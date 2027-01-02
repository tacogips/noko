# Run a saved connector step

Save the workflow as a `noko-plan-2` definition and register it with
`noko workflow register`. Use the snapshot token shown for the registered
definition. The workflow can have ordinary literal, pass and fail steps
around one connector step. The selected step ID comes from `steps`,
and its `nodeId` points to the node with `kind: "native"`.

For example, a Wrike task read can use this node:

```json
{"id":"task","kind":"native","native":{"op":"wrike.tasks.get","version":1,"account":"reader","operands":{"id":"T","select":"id title"}}}
```

Authorize the saved operation using the exact account and canonical
operation in the definition. Use a private run store separate from the
catalog roots.

```sh
noko workflow run --store "$RUN_STORE" --run-id 7 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant wrike.tasks.get@reader
noko workflow resume --store "$RUN_STORE" --run-id 7 \
  --authorize-launch --connector-grant wrike.tasks.get@reader
```

For a reviewed effect, preview the saved step using its step ID and exact
operation. For example, if step `create` saves `wrike.tasks.create`
under account `writer`:

```sh
noko connector wrike tasks.create --account writer --grant tasks.create \
  --plan --snapshot "$TOKEN" --step create
noko workflow run --store "$RUN_STORE" --run-id 8 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant wrike.tasks.create@writer \
  --connector-apply "$INTENT_ID" --connector-confirm "$CONFIRMATION"
```

Use the intent ID and confirmation from that preview. Keep the confirmation
private. The approval is valid for up to five minutes and permits one
submission. Resume omits the snapshot selector and uses the saved
definition and the original grant, secondary rights and approval. A
consumed approval can identify its saved run on resume. If the journal
cannot prove publication, the run follows its existing uncertain-outcome
handling. Use family status only under the original account and required
status rights. A provider's pending or accepted receipt reports that
state even when the workflow has finished recording it.

Use the rights required by the selected operation:

| Saved operation | Additional run and resume rights |
| --- | --- |
| Wrike attachment download | `--connector-create-grant PATH` for the exact destination. |
| Wrike reviewed writer with a correlation reader | `--connector-reader-account NAME --connector-reader-grant OP`. The preview uses `--reader-account NAME --reader-grant OP`. |
| Resend send or batch | `--connector-read-grant PATH --connector-paid-send`. The preview uses the exact `--input PATH --read-grant PATH --paid-send`. |
| Resend update | `--connector-read-grant PATH --connector-state-account NAME --connector-state-grant emails.get`. The preview uses the exact input, message ID and the corresponding state reader options. |
| Resend writer with a previewed idempotency key | `--connector-idempotency-key KEY`. Use the same key for preview, run and resume. |
| Resend attachment download | `--connector-read-grant OP` for the matching attachment metadata operation and `--connector-create-grant PATH` for the exact destination. |
| Resend webhook verification | `--connector-headers-grant PATH --connector-body-grant PATH` for the two distinct files. |
| Document OCR beta operation | `--connector-version v1beta3` and `--version v1beta3` on preview. |
| Document OCR process or batch | `--allow-paid` on preview, run and resume. Local processing also requires the account policy's exact file and MIME right. |
| Document OCR batch or delete with a reader | `--ocr-reader NAME --reader-grant projects.locations.operations.get` on all three commands. Batch also requires `--storage-account NAME --storage-grant buckets.get --storage-grant objects.get --storage-grant objects.list`. |

Use `noko workflow run --store --catalog-snapshot --help` for the catalog
grant syntax and `noko workflow resume --help` for the resume syntax.
