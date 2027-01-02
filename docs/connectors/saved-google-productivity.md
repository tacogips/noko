# Saved Google productivity workflows

Use saved operations to pin a Google request to a catalog revision and a
single ordinary workflow step. On macOS, discover the exact suffix, account
role, effect, operands and rights with offline help.

```sh
noko connector docs --help --operations
noko connector sheets --help --operations
noko connector drive --help --operations
noko connector calendar --help --operations
noko connector gmail --help --operations
noko connector docs document_get --help --operation
```

The example in each entry is a `native` object. Replace the synthetic
account, resource IDs, dates and file paths with values for your project.
For input files, compute the lowercase SHA-256 of the exact file bytes and
include the digest beside the path. File examples assume private fixture
files with appropriate contents for the operation.

## Register, inspect and run a read

Use absolute private paths for the catalog's config, store and project
directories and for your run store. Initialize a new catalog with
`noko workflow catalog init`. Save this definition as `read-doc.json` in
the catalog project.

```json
{
  "format": "noko-plan-2",
  "id": "read-doc",
  "entryStepId": "use",
  "nodes": [{
    "id": "doc",
    "kind": "native",
    "native": {
      "op": "docs.document_get",
      "version": 1,
      "account": "dr",
      "operands": {"document-id": "D1"}
    }
  }],
  "steps": [{"id": "use", "nodeId": "doc"}],
  "transitions": []
}
```

```sh
noko workflow register read-doc.json --output json
noko workflow catalog show read-doc
noko workflow catalog export read-doc "$TOKEN"
```

Set `TOKEN` to the snapshot from `show`. Export returns the exact registered
source; the revision digest is its SHA-256. Registration and inspection
work offline. For execution, sign in to the exact account and role listed
by operation help. Keep the account in the definition. Supply authority
when you launch it.

```sh
noko workflow run --store "$RUNSTORE" --run-id 11 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant docs.document_get@dr
noko workflow resume --store "$RUNSTORE" --run-id 11 \
  --authorize-launch --connector-grant docs.document_get@dr
```

Resume uses the stored snapshot and identical authority. A completed run
reopens with the original committed result and makes no new request.
Use a fresh run ID for each new launch.

## Review a Sheet change

In a separate definition, use this object in the native node, with ordinary
step ID `use`. Register the definition under a fresh ID and take its snapshot.

```json
{"op":"sheets.values_update","version":1,"account":"sw","operands":{"spreadsheet-id":"S","range":"Tab!A1","value-input-option":"RAW","values":"[[7]]"}}
```

```sh
noko connector sheets values_update --account sw --grant values_update \
  --plan --snapshot "$TOKEN" --step use
noko workflow run --store "$RUNSTORE" --run-id 12 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant sheets.values_update@sw \
  --connector-apply "$ID" --connector-confirm "$DIGEST"
noko connector sheets values_update --account sw --grant values_update --status "$ID"
```

Use the ID and confirmation from the preview. Approvals expire after five
minutes and authorize a single dispatch. Check local status after an
interruption. A lost response can leave the effect unknown. Resume with the
same run ID and authority to recover a committed result, and inspect the
target before deciding whether to prepare another change.

## Authorize a Drive export

```json
{"op":"drive.files_export","version":1,"account":"vr","operands":{"file-id":"F","mime-type":"application/pdf","output":"/private/fixture/out.pdf"}}
```

Give this read `--connector-grant drive.files_export@vr` and
`--connector-create-grant /private/fixture/out.pdf`. Choose a new path under
an owner-controlled directory. The workflow commits a byte-count receipt
and writes the binary to the sink. A preexisting sink is refused unless
you explicitly select authorized Drive replacement, with source
`overwrite:true` and a matching `--connector-overwrite-grant PATH` in
addition to the create grant. Gmail attachment saves are exclusive.

Use `--connector-read-grant PATH` for checked Office inputs. A file path in
a definition describes the requested input or output. Review, run and
resume need each applicable explicit right.

## Read Calendar availability and update an event

These are separate definitions and separate grants.

```json
{"op":"calendar.free_busy","version":1,"account":"cr","operands":{"body":"{\"timeMin\":\"2026-01-01T00:00:00Z\",\"timeMax\":\"2026-01-02T00:00:00Z\",\"items\":[{\"id\":\"primary\"}]}"}}
```

```json
{"op":"calendar.update","version":1,"account":"cw","operands":{"calendar":"primary","id":"E","body":"{\"summary\":\"Planning\"}"}}
```

Free/busy is a reader operation even though its request uses POST. Update
needs the writer role, its own preview and the returned approval. Use the
exact event ID for an individual recurring occurrence. Raw Calendar
operations have distinct grants.

## Collect, digest and send Gmail

Keep the legacy flat collection shape. `gmail.resume` in a separate
definition continues a collection. `noko workflow resume` reopens one
saved run. The digest reads the committed collection for the same
account, login, query and first value using `--connector-store-read`.
It requires no provider request.

```json
{"op":"gmail.collect","account":"mr","q":"in:inbox","first":2}
```

```json
{"op":"gmail.digest","version":1,"account":"mr","operands":{"q":"in:inbox","first":2}}
```

For `gmail.send_message`, put `mailSha256` over the exact mail JSON bytes in
the operands and supply those bytes at review using standard input.

```sh
noko connector gmail send_message --account ms --grant send_message --plan \
  --snapshot "$TOKEN" --step use --allow-send --mail - < "$MAIL"
noko workflow run --store "$RUNSTORE" --run-id 13 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant gmail.send_message@ms --allow-send \
  --connector-apply "$ID" --connector-confirm "$DIGEST"
```

Repeat `--allow-send` on resume and keep the approval and the frozen mail
private. A send receipt records provider acceptance. Delivery to a
recipient is a separate event. Replies and forwards require
`--connector-reader-grant message_get` for the original observation.
The saved draft-send operation is held until the provider can bind
submission to the exact reviewed draft content.

Mailbox actions require the matching `--allow-modify`, `--allow-delete` or
`--allow-labels` and exact `--connector-target`. A batch target is the entire
ordered comma list. Import and insert take separate grants and allowances.
At review supply base64url RFC822 bytes with `--raw -`. Compute
`rawSha256` over the decoded RFC822 bytes.

## Mapping older gateway names

The older names describe products and tiers. Select a concrete saved
operation within the corresponding destination.

| Retained spelling | Official binding | Package / action | Former executable | Saved destination |
| --- | --- | --- | --- | --- |
| `google-docs-gateway-read` | `noko/google-docs-read` | `google-documents / docs-read` | `noko-google-docs-reader` | `docs` reader |
| `google-docs-gateway-write` | `noko/google-docs-write` | `google-documents / docs-write` | `noko-google-docs-writer` | `docs` writer |
| `google-sheet-gateway-read` | `noko/google-sheet-read` | `google-documents / sheet-read` | `noko-google-sheet-reader` | `sheets` reader |
| `google-sheet-gateway-write` | `noko/google-sheet-write` | `google-documents / sheet-write` | `noko-google-sheet-writer` | `sheets` writer |
| `google-drive-gateway-read` | `noko/google-drive-read` | `google-documents / drive-read` | `noko-google-drive-reader` | `drive` reader |
| `google-drive-gateway-write` | `noko/google-drive-write` | `google-documents / drive-write` | `noko-google-drive-writer` | `drive` writer |
| | `noko/google-calendar-read` | `google-calendar / read` | `noko-google-calendar-reader` | `calendar` reader |
| | `noko/google-calendar-write` | `google-calendar / write` | `noko-google-calendar-writer` | `calendar` writer |
| `gmail-gateway-read`, `gmail-gateway-reader` | `noko/gmail-read` | `gmail / read` | `noko-gmail-reader` | `gmail` reader |
| `gmail-gateway-draft` | `noko/gmail-draft` | `gmail / draft` | `noko-gmail-draft` | `gmail` draft |
| `gmail-gateway-sender` | `noko/gmail-send` | `gmail / send` | `noko-gmail-sender` | `gmail` sender |
| `gmail-collect` | `noko/gmail-collect` | `gmail / collect` | `noko-gmail-reader` | `gmail.collect` |
| `gmail-digest` | `noko/gmail-digest` | `gmail / digest` | `noko-gmail-reader` | `gmail.digest` |
| | `noko/gmail-threads` | `gmail / threads` | `noko-gmail-threads` | `gmail` mailbox |
| | `noko/gmail-message-box` | `gmail / message-box` | `noko-gmail-message-box` | `gmail` import and insert |

The historical Gmail digest declared `kv:read` and `kv:write`. Use
`--connector-store-read` with the saved Gmail digest and the original
account, login, query and page size.

The original Gmail message get workflow returns the saved projection with
`data.id`, `data.threadId` and `data.snippet`. Use
`noko gmail message get --id M` for a direct read, and `gmail.message_get`
with operand `id` for the catalog workflow. For direct commands and their
options use `noko gdocs --help`, `noko calendar --help` and `noko gmail --help`.
Google sign-in uses `noko google auth`. Run and preview reject gateway
aliases, cross-product grants and the old bare `gmail.send` spelling.
