# Google Sheets in saved workflows

Saved Sheets workflows select one operation for one ordinary step. Use a
Google sign-in alias with the exact Sheets reader scope for a read or the
exact Sheets writer scope for a change. Aliases are the lowercase account
names from `noko google auth`. The workflow selects an explicit alias. A
new sign-in under the same alias requires a new review for a change.

List the saved operations with `noko connector sheets --help --operations`.
Use `noko connector sheets values_update --help --operation` for one row.
Standalone `noko gdocs` commands keep their existing syntax.

## Operands

Use the suffix in the table after `sheets.` in the native object. All rows
take `spreadsheet-id` except `spreadsheet_create`. Option values are literal
strings except `confirm-clear`, which is the JSON boolean `true`.

| Suffix | Role | Additional operands |
|---|---|---|
| `spreadsheet_get` | Reader | None |
| `spreadsheet_filter` | Reader | `input-file` with a filter object |
| `values_get` | Reader | `range` |
| `values_batch_get` | Reader | `range`, sent as the `ranges` query field |
| `values_filter` | Reader | `input-file` with a filter object |
| `metadata_get` | Reader | `metadata-id` |
| `metadata_search` | Reader | `input-file` with a filter object |
| `spreadsheet_create` | Writer | `title` |
| `spreadsheet_update` | Writer | `confirm-spreadsheet-id` repeating the target and `input-file` with batch requests |
| `sheet_copy` | Writer | `sheet-id` and `destination-spreadsheet-id` |
| `values_append` | Writer | `range`, `value-input-option`, exactly one of `input-file`, `json-values` or `values`, and optional `major-dimension` for arrays |
| `values_update` | Writer | Same operands as append |
| `values_clear` | Writer | `range` and `confirm-range` repeating that range |
| `values_batch_update` | Writer | `input-file` and a single value input mode in the file or as `value-input-option` |
| `values_batch_clear` | Writer | `input-file` and `confirm-clear` |
| `values_filter_clear` | Writer | `input-file` and `confirm-clear` |
| `values_filter_update` | Writer | `input-file` and a single value input mode in the file or as `value-input-option` |

Supply `inputSha256` next to each `input-file`, using the lowercase SHA-256
of the exact bytes. Use a canonical absolute path through owner-controlled
directories. The file, its parent and the exact bytes are checked. Review,
run and resume each require `--connector-read-grant` with that exact path.
Keep the reviewed file in place when reopening a run. Symlinks, hard links
and replacement files fail the authority check.

Choose `RAW` to store values as given or `USER_ENTERED` to use Sheets'
input interpretation, including formulas. The array dimension defaults to
`ROWS` and may be set to `COLUMNS`. When you provide a JSON value object,
include its dimension in the object.

## Review and execute

For a loopback fixture with a synthetic writer named `fixture-sheets`,
save the following as `update.json`.

```json
{"format":"noko-plan-2","id":"sheet-update","entryStepId":"use","nodes":[{"id":"sheet","kind":"native","native":{"op":"sheets.values_update","version":1,"account":"fixture-sheets","operands":{"spreadsheet-id":"S","range":"Tab!A1","value-input-option":"RAW","values":"[[7]]"}}}],"steps":[{"id":"use","nodeId":"sheet"}],"transitions":[]}
```

Register with `noko workflow register update.json`. Take the snapshot token
from `noko workflow catalog show sheet-update`. Preview the pinned step.

```sh
noko connector sheets values_update --account fixture-sheets \
  --grant values_update --plan --snapshot "$token" --step use
```

The preview identifies the account, operation, resource, mode, request
size and digest. It issues a private approval ID and confirmation valid
for five minutes. Use them to launch the selected snapshot. The example
uses a private, absolute run store.

```sh
noko workflow run --store "$store" --run-id 11 \
  --catalog-snapshot "$token" --authorize-launch \
  --connector-grant sheets.values_update@fixture-sheets \
  --connector-apply "$approval" --connector-confirm "$confirmation"
```

For a read, grant the selected read operation and account. Include the
file grant when required, including for the three filter/search POST reads.
Those operations require neither a review nor an apply or confirmation
flag. The example fixture issues one PUT to set `Tab!A1` to `7` in RAW
mode. The loopback gate checks the affected cell and the committed result.
See `tests/productivitynative/sheets/journeys.py`.

## Inspect and reopen

`noko session result 11 --store "$store"` shows the complete committed
text. A saved result is bounded to 65,536 bytes including framing.

Reopen with `noko workflow resume --store "$store" --run-id 11` and the
original authorization switches from `--authorize-launch` onward.
Reopen uses the original snapshot. A spent approval can authenticate that
run and cannot authorize another submission. An interrupted or uncertain
submission stays fenced against repetition.

Query private effect evidence under the original bound sign-in.

```sh
noko connector sheets values_update --account fixture-sheets \
  --grant values_update --status "$approval"
```

The status lookup makes no provider request. It can report a ready,
expired, applied, rejected, unread or uncertain outcome. Family evidence
and the committed workflow result are separate. If a response is missing
after a possible effect, check the target and the status before considering
a new review.
