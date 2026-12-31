# Run and reopen a saved Google productivity step

Use a private project and a registered `noko-plan-2` definition with a literal
entry leading to one ordinary native step. The native object pins the operation,
version, explicit account and literal operands. For example, save this as
`read-doc.json` in the project.

```json
{"format":"noko-plan-2","id":"read-doc","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"start"},{"id":"doc","kind":"native","native":{"op":"docs.document_get","version":1,"account":"dr","operands":{"document-id":"D1"}}}],"steps":[{"id":"start","nodeId":"seed"},{"id":"use","nodeId":"doc"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"use"}}]}
```

```sh
noko workflow register read-doc.json
noko workflow catalog show read-doc
noko workflow catalog export read-doc
```

Use the snapshot token from `catalog show` and an absolute path to your private
run store. The account `dr` must have the Docs reader role for this example.

```sh
noko workflow run --store "$RUNSTORE" --run-id 11 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant docs.document_get@dr
noko workflow resume --store "$RUNSTORE" --run-id 11 \
  --authorize-launch --connector-grant docs.document_get@dr
```

The grant names one exact family, operation and account. A Sheets or Drive
grant cannot authorize a Docs step. Resume uses the run's saved snapshot and
requires its original grant, including after the run finishes. It returns the
committed result without issuing the completed request again.

## Review and secondary rights

For a remote change, review the stored step first. For example, a saved
`sheets.values_update` step with inline RAW values can be reviewed with an
account that has the Sheets writer role.

```sh
noko connector sheets values_update --account sw --grant values_update \
  --plan --snapshot "$TOKEN" --step use
noko workflow run --store "$RUNSTORE" --run-id 12 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant sheets.values_update@sw \
  --connector-apply "$ID" --connector-confirm "$DIGEST"
```

Use the ID and digest from that review. Repeat both when reopening the run.
A review authorizes one physical dispatch. Check local status using the same
family, operation and account if the outcome is uncertain.

```sh
noko connector sheets values_update --account sw --grant values_update --status "$ID"
```

Grant only the secondary rights the step requires. Use them at review when
applicable and repeat them on run and resume.

| Step | Required secondary rights |
| --- | --- |
| Docs, Sheets or Drive file input | `--connector-read-grant PATH` for the exact input |
| Drive output or Gmail attachment save | `--connector-create-grant PATH` for the exact sink |
| Authorized Drive replacement | `--connector-create-grant PATH` and `--connector-overwrite-grant PATH`, with `overwrite: true` in the operands |
| Gmail digest | `--connector-store-read` |
| Gmail reply or forward | `--connector-reader-grant message_get` to inspect the original |
| Gmail send | `--allow-send`, plus the original-reader right for reply or forward |
| Gmail mailbox change | `--connector-target TARGET` and exactly one of `--allow-modify`, `--allow-delete` or `--allow-labels` for the operation |
| Gmail ingest | `--allow-import` for `import_message` or `--allow-insert` for `insert_message` |

For a saved Gmail digest, pass `--authorize-launch`, `--connector-grant
gmail.digest@reader`, and `--connector-store-read` on both run and resume.
Use the account alias in the saved step. Supply the store-read flag once and
omit approval and mutation rights. Resume requires the original account login
that was bound to the run. Replacing the login under the same alias denies reopen.

Calendar reads, including `calendar.free_busy`, and other read and local
output operations take no apply ID or confirmation digest. Use the existing
Gmail collect, continuation and draft-create commands with their original
saved schemas. Check the operation's availability before planning a send
from an existing Gmail draft. A saved send needs provider-side binding
between the reviewed content and the submitted draft.

The host reports successful completion only after publishing the checked
result. A missing result after possible submission is an uncertain outcome.
Use status to investigate it before authorizing another change.
