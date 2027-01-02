# Saved Google Drive steps

A catalog workflow can run one Drive operation as a native step. Use
`noko connector drive --help --operations` for the saved operation IDs and
`noko connector drive OP --help --operation` for operands and rights. Choose
an explicit Google account with `drive:reader` for reads or `drive:writer`
for changes. The two roles have distinct scope sets.

## Export a file

This plan exports one file as PDF. Use a canonical absolute path under a
private directory you own and replace the example account and file ID.

```json
{"format":"noko-plan-2","id":"export-drive","entryStepId":"use","nodes":[{"id":"export","kind":"native","native":{"op":"drive.files_export","version":1,"account":"drive-reader","operands":{"file-id":"F1","mime-type":"application/pdf","output":"/private/fixture/out.pdf"}}}],"steps":[{"id":"use","nodeId":"export"}],"transitions":[]}
```

```sh
noko workflow register export-drive.json
noko workflow catalog show export-drive
noko workflow run --store /private/runs --run-id 11 --catalog-snapshot TOKEN \
  --authorize-launch --connector-grant drive.files_export@drive-reader \
  --connector-create-grant /private/fixture/out.pdf
```

The file contains the exact downloaded bytes. The workflow result gives the
byte count. Without an output path, media must be valid UTF-8 and fit the
workflow result limit. An existing sink requires both `"overwrite":true` in
the plan and `--connector-overwrite-grant` for that same path. Replacement
requires an existing, privately controlled regular file and serialized
publication in its parent directory. Use a separate run-store directory
outside the catalog roots.

## Review a change

For a rename, use operation `drive.files_rename` with
`{"file-id":"F1","confirm-file-id":"F1","name":"Quarterly report"}`.
Register the definition and use its snapshot token and actual step ID to
review the request. Review stores the exact request privately and issues an
approval ID and confirmation that expire after five minutes.

```sh
noko connector drive files_rename --account drive-writer --grant files_rename \
  --plan --snapshot TOKEN --step use

noko workflow run --store /private/runs --run-id 12 --catalog-snapshot TOKEN \
  --authorize-launch --connector-grant drive.files_rename@drive-writer \
  --connector-apply ID --connector-confirm DIGEST

noko connector drive files_rename --account drive-writer --grant files_rename --status ID
```

An upload also requires the canonical `input` path and `inputSha256` over
the exact file bytes in the plan. Pass the identical `--connector-read-grant`
path at review, run, and resume. A replacement input file needs a new
review, even if the contents are identical. A permanent delete requires
`"acknowledge-permanent-delete":true`. Sharing with a domain or anyone
requires `"acknowledge-broad-access":true`.

To reopen a run, use `noko workflow resume --store /private/runs --run-id N`
with the original authorization, path grants, and approval values. Resume
uses the original catalog selection and committed result. If a run stopped
after a possible change, check local review status before deciding what to
do. An uncertain or spent approval cannot submit a second change.

Saved list operations accept decimal strings for page size and page limit.
Set `"page-all":true` to follow cursors, with a default limit of ten pages.
A response at the page limit includes its continuation. The direct `noko
gdocs` commands continue to serve ad hoc use.
