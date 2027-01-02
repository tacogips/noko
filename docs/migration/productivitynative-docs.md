# Saved Google Docs operations

Saved workflows can read a document, create a document or apply an ordered batch
to a document. Use `noko connector docs --help --operations` to list the
operations. Use `noko connector docs OP --help --operation` for a single operation.

| Native operation | Google sign-in role | Operands |
|---|---|---|
| `docs.document_get` | `docs:reader` | `document-id`, optional `include-tabs-content` and `suggestions-view-mode` |
| `docs.document_create` | `docs:writer` | Exactly one of `title`, `json` and `json-file` |
| `docs.document_update` | `docs:writer` | `document-id` and exactly one of `text`, `json` and `json-file` |

Use separate account aliases for the reader and writer roles. The account must
have exactly the scope for its role. Get accepts the strings `"true"` and
`"false"` for `include-tabs-content`. It accepts
`DEFAULT_FOR_CURRENT_ACCESS`, `SUGGESTIONS_INLINE`,
`PREVIEW_SUGGESTIONS_ACCEPTED` and `PREVIEW_WITHOUT_SUGGESTIONS` for
`suggestions-view-mode`. Update inserts the `text` form at
`endOfSegmentLocation`. The JSON form sends the approved `requests` array in
order and accepts the same request names as `noko gdocs document batch-update`.

## Register and launch

Place this source in `read-doc.json` in the catalog project.

```json
{"format":"noko-plan-2","id":"read-doc","entryStepId":"use","nodes":[{"id":"doc","kind":"native","native":{"op":"docs.document_get","version":1,"account":"dr","operands":{"document-id":"D1","include-tabs-content":"true"}}}],"steps":[{"id":"use","nodeId":"doc"}],"transitions":[]}
```

```sh
noko workflow register read-doc.json
noko workflow catalog show read-doc
noko workflow run --store "$RUN_STORE" --run-id 11 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant docs.document_get@dr
```

Set `RUN_STORE` to the absolute path of your private run directory and `TOKEN`
to the snapshot shown by the catalog. The complete document response is stored
in the private run result. The result limit is 65,536 bytes including the final
newline. Use `noko workflow resume` with the original run ID, directory and
authorization to reopen the committed result.

## Review a change

Change the source to use a writer account and `docs.document_create` with
`{"title":"Planning"}` or `docs.document_update` with
`{"document-id":"D1","text":"Notes"}`. Register the definition and obtain its
own snapshot. For an update at step `use`, run:

```sh
noko connector docs document_update --account dw --grant document_update \
  --plan --snapshot "$TOKEN" --step use
noko workflow run --store "$RUN_STORE" --run-id 12 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant docs.document_update@dw \
  --connector-apply "$ID" --connector-confirm "$DIGEST"
```

Use the displayed `apply` and `confirm` values as `ID` and `DIGEST`.
The review shows the document target, ordered request names, prepared size,
digest and expiry. The approval lasts five minutes and authorizes at most one
dispatch. Preview and status perform no Google requests.

For `json-file`, put the file at its canonical absolute path under an
owner-controlled directory. Supply the exact lowercase SHA-256 of the file
bytes as `inputSha256` in `operands`. At review, run and resume supply
`--connector-read-grant "$FILE"` with the identical path. Retain the original
file and directory while the run may need to reopen. Replacing the file with
another inode invalidates the binding, even when the bytes match.

To check whether the original mutation was applied, use
`noko connector docs document_update --account dw --grant document_update --status "$ID"`.
An unknown outcome means the available evidence cannot determine whether
Google applied the change. An applied receipt without a committed workflow
result does not restore a missing result. Resume with the original grant,
apply value, confirmation and any read grant to reopen an existing run.
