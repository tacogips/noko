# Noko: change Google Docs and Sheets, upload to Drive

Design for slice `noko-gdocs-write` (audit item N37), base commit `f7bbc98`. Rust reference: `3c7ee38`, read with `git show`.

Status: implemented, type checked; not built, run or proved. Section 13 lists what only a real account can show.

Found while implementing, and different from the text below:

- `INPUT_LIMIT` is declared in `commands.odin`, because `file_other.odin` builds without the Darwin file.
- `emit_string` reserves the exact quoted length first, so a failed growth cannot drop bytes in the middle of a body.
- The session address is checked on every 308, but copied only when the upload continues.
- `check.run_cases` takes the list of cases, and `mutants.control` is shared by both suites.

## 1. Outcome

`noko gdocs` gets the write commands of the three Rust writers, in the package, command and sign-in that the read slice made (`noko-gdocs-read.md`). There are 30 commands that send a change. The 31st, `files replace-content`, is refused, as in Rust.

### User journeys

1. **Add text.** `noko gdocs document batch-update --document-id ID --text "Hello"` adds the text at the end of the document and prints Google's JSON.
2. **The permission is missing.** A read sign-in never writes. The command prints `The Google account "google-personal" has not allowed docs:writer. Run: noko google auth login --account google-personal --service docs:writer`. Nothing was sent.
3. **Fill a sheet.** `noko gdocs values append --spreadsheet-id ID --range 'Sheet1!A1' --values '[["a",1]]' --value-input-option RAW`.
4. **Upload.** `noko gdocs files upload --input report.pdf --name report.pdf --parent-id root --mime-type application/pdf` prints the new file with its id.
5. **Delete.** `noko gdocs files delete --file-id ID --confirm-file-id ID --acknowledge-permanent-delete`. Without the repeated id or the flag, nothing is sent.
6. **The answer is lost.** The connection ends after the request was sent. The command prints `OUTCOME_UNKNOWN` and says to look before running it again. It does not send the change twice.

## 2. Verified current gap

| Fact | Where |
| --- | --- |
| All 31 write commands are unknown words | `odin/connectors/googledocs/googledocs_test.odin`, test `write_commands_are_unknown`; `commands.odin`, `COMMANDS` |
| A request is GET, or POST for three reads. No other method | `googledocs/run.odin`, `send_once` |
| Success is HTTP 200 only, and an answer that got lost is `TRANSPORT_FAILURE`. Both are wrong for a change | `run.odin`, `outcome_of` |
| The writer scopes exist: `docs:writer`, `sheets:writer`, `drive:writer` (`drive.file`) | `odin/connectors/google/services.odin`, `docs_writer`, `sheets_writer`, `drive_writer` |
| `google.lease` sends nothing when the scope is missing | `odin/connectors/google/google.odin:666` |
| The transport has PUT, PATCH and DELETE, sends a request without a key once, and says in `Failure.delivery` whether it may have arrived | `transport/transport.odin`, `run` and `fail` |
| `Limits.head` runs from the start through the answer's head, so it also limits the time to send a body | `vendor/odin-http-client/odin/http/types.odin:80`, `exchange.odin` |
| A 308 without `redirects` is an ordinary answer with all its headers in `Response.inner.head.fields` | `transport.odin`, `decide` |
| Each request opens a connection of its own | `vendor/odin-http-client/odin/http/request.odin`, `Connection: close` |
| The family has 26 `.Read` operations and three hosts, without `upload.googleapis.com` | `registry/family_googledocs.odin` |
| The registry already knows the effects `Write` and `Delete` | `registry/registry.odin` |

The production base lacks nothing. `transport`, `auth`, `secret`, `google` and the registry core do not change. The scripted server of the base tests has one defect: `tests/connector_base/server.py` adds `Content-Length: 0` to a 204. RFC 9110, section 8.6, forbids that, and the pinned client refuses it (`vendor/odin-http-client/odin/http/decoder.odin`, `decide_framing`). The server must leave out `Content-Length` and `Transfer-Encoding` for 1xx and 204. The client stays as it is. The 204 row in `statuses` of the read suite needs the same repair.

### The Rust reference

`crates/plugins/google-documents/write/src/{lib,operations,upload}.rs` (requests, upload), `core/src/catalog.rs` (commands, flags, request names), `bins/noko-google-docs-writer/src/write_handler.rs` (plan, guards, errors), `write/tests/*.rs`, `formal/NokoSpec/Plugins/Google/DocsCalendarMutate.lean` (`uploadChunkStep`).

| Topic | Rust | Here |
| --- | --- | --- |
| Commands and flags | 2 + 10 + 19 | The same words and flags |
| Request body | JSON up to 8 MiB, depth 128, 16,384 values | Same |
| Batch requests | 40 Docs and 69 Sheets names, one name per item | Same |
| Confirmations | exact repeat of the id or range; three flags | Same |
| Repeats | none | none, except once after a 401 |
| Upload size | 8 MiB by default, `--max-bytes` 1 to 64 MiB | Same |
| Upload stalls | 3 repeats without progress | Same |
| Exit codes | 2 input, 3 stale, 4 sign-in, 5 service or unknown outcome | Same |
| `files replace-content`, `--expected-modified-time`, `--expected-role` | `COMMAND_UNAVAILABLE`, exit 5 | Same |

### Deliberate differences, with the reason

1. **`files upload` prints Google's answer.** Rust throws it away and prints `{}`, so the id of the new file is lost.
2. **An empty answer prints `{}`.** Drive answers a delete with 204 and no body. Rust prints nothing.
3. **One repeat after a 401.** Google refused the token, so nothing happened. This is the rule of the connector guide.
4. **`--value-input-option` is required for `values append` and `values update`**, and must be `RAW` or `USER_ENTERED`. Google refuses these calls without it, and the two values treat a formula differently, so noko does not choose.
5. **For the two `batch-update` commands of `values` the option goes into the body.** Google defines it as a body field there; Rust puts it into the query. It must be given either in the file or as an option, not both.
6. **`replies create --action resolve|reopen` is sent.** Rust accepts the option and ignores it.
7. **`fields=*` for creating and updating comments and replies.** Drive requires `fields` there. Rust never sends it.
8. **`supportsAllDrives=true` for files, folders, uploads and permissions**, as in the read slice.
9. **Unclear input is refused before sending.** Two content options at once for `document create`, `--major-dimension` with an object, a `--values` list with items that are no lists, an unknown permission type or role, `--email` without a user or group, `--domain` without a domain. Rust ignores or sends these.
10. **`--role owner` is refused.** Drive needs an extra parameter for a transfer of ownership that Rust does not send, so it always failed.
11. **A batch body must write its names plainly.** A repeated `requests`, or a top level name with a `\` escape, is refused. Otherwise the check and Google could read two different documents.
12. **Upload parts are 4 MiB, not 256 KiB**, with 300 s each. Each request opens a TLS connection: 16 instead of 256 for 64 MiB.
13. **An upload has at most 256 parts.** Rust has no limit when Google takes a few bytes at a time.
14. **`OUTCOME_UNKNOWN` for uploads only where a file may exist.** Drive creates the file when it has the last byte. A failure while starting or in an earlier part is reported as what it is, with "The file was not created." Rust reports it as unknown.
15. **A 308 that acknowledges the whole file is `OUTCOME_UNKNOWN`.** Rust reports `PROVIDER_ERROR`, although Google has every byte.
16. **A change may take 120 s.** Rust stops after 30 s and then does not know the outcome.
17. **Bodies from a file or argument are sent as written**, Rust sorts the keys. The values are equal.
18. **Too large an upload is `INPUT_TOO_LARGE`**, with the hint to `--max-bytes`. Rust says `INVALID_ARGUMENT`.

## 3. Invariants

- **W1.** Only the 30 routes of section 5 can change anything, on four fixed hosts. D2 to D4 of the read slice hold for them too.
- **W2.** A change needs the writer access of its product. A read sign-in sends nothing.
- **W3.** A request that may have reached Google is never sent again, except after a 401.
- **W4.** A failure that does not rule out the change is `OUTCOME_UNKNOWN`, never another code. After a 2xx no text says that nothing happened.
- **W5.** A command that names an existing thing in `--confirm-*` is sent only when both values are equal byte by byte. `--acknowledge-*` and `--confirm-clear` are needed as listed.
- **W6.** A batch body reaches Google only with known request names, one per item.
- **W7.** Upload: each part starts at the last acknowledged byte, which never goes back and never passes what was sent. `Done` needs a 2xx for a part that ends at the last byte. At most 256 parts are sent.
- **W8.** The token goes only to the route's host, or for an upload to `www.googleapis.com` or `upload.googleapis.com` over HTTPS. The session address is never printed.
- **W9.** `--dry-run` makes every local check, reads the input files and opens neither store nor network.

## 4. Packages and public API

No new package. `connector_googledocs` keeps its imports: `google`, `auth`, `transport`, `secret`, `core`. `cli_parse`, `operation_id`, `run`, `report_parse` and `Env` keep their signatures. The host file does not change.

Public additions:

```odin
Parsed :: enum u8 {Usage, Unknown_Command, Ok, Unavailable}

UPLOAD_HOST :: "upload.googleapis.com"
HOSTS := [4]string{DOCS_HOST, SHEETS_HOST, DRIVE_HOST, UPLOAD_HOST}

// Public for tests/google_docs/vectors, which compares them with the Lean model.
Upload :: struct {offset, total: u64, stalls, parts: int}
Upload_Step :: enum u8 {Invalid, Again, Done, Unknown}
upload_next :: proc "contextless" (u: Upload, end: u64, complete: bool, acked: u64) -> (Upload, Upload_Step)
```

`Operation` gets these 30 values after `Revisions_Download`; the registry id is the lower-case name:

```
Document_Create, Document_Update,
Spreadsheet_Create, Spreadsheet_Update, Sheet_Copy, Values_Append, Values_Update, Values_Clear,
Values_Batch_Update, Values_Batch_Clear, Values_Filter_Clear, Values_Filter_Update,
Folders_Create, Files_Upload, Files_Copy, Files_Rename, Files_Move, Files_Trash, Files_Untrash, Files_Delete,
Permissions_Create, Permissions_Update, Permissions_Delete,
Comments_Create, Comments_Update, Comments_Delete, Replies_Create, Replies_Update, Replies_Delete,
Revisions_Update,
```

`Option` gets these 35 values after `Overwrite`. The order of the first three is the order in a URL, and the order from `Title` to `Publish` is the order in a body:

```
Value_Input, Add_Parents, Remove_Parents,
Title, Name, Parent_Id, Destination, Content, Action, Type, Role, Email, Domain, Keep_Forever, Publish,
Text, Json, Json_File, Json_Values, Values, Major_Dimension, Sheet_Id, Input,
Confirm_Spreadsheet, Confirm_Range, Confirm_Clear, Confirm_File, Confirm_Permission,
Confirm_Comment, Confirm_Reply, Confirm_Revision,
Acknowledge_Delete, Acknowledge_Broad, Expected_Modified, Expected_Role,
```

`Command` gets:

```odin
	change:         Change, // enum {None, Post, Put, Patch, Delete}; None is a read
	batch:          Batch, // enum {None, Docs, Sheets}: which request names the body may hold
	fields:         bit_set[Option], // written into the JSON body, never into the query
	wrap, constant: string, // an object around the fields; a member that is always sent
	one_of, any_of: bit_set[Option], // exactly one, or at least one, must be given
```

`Trait` gets `Upload`. The three POST reads keep `change = .None` and `.Post`.

### Registry family

`hosts` and `credential_hosts` get `upload.googleapis.com` as the fourth entry. 30 operations are added with the full scope URL of `documents`, `spreadsheets` or `drive.file`. The effect is `.Delete` for `files_delete`, `permissions_delete`, `comments_delete` and `replies_delete`, otherwise `.Write`. The title and id stay. The comment "read only" goes.

## 5. Behaviour

### Routes

`*` is the next id. D, S and V are the hosts `docs`, `sheets` and `www`. SAD means the fixed query `supportsAllDrives=true`, FF means `fields=%2A`. Every option in the last column is required unless it is in brackets.

| Command | Method, host, path | Ids | Fixed query | Other options |
| --- | --- | --- | --- | --- |
| `document create` | POST D `/v1/documents` | | | one of title, json, json-file |
| `document batch-update` | POST D `/v1/documents/*:batchUpdate` | document-id | | one of text, json, json-file |
| `spreadsheet create` | POST S `/v4/spreadsheets` | | | title |
| `spreadsheet batch-update` | POST S `/v4/spreadsheets/*:batchUpdate` | spreadsheet-id | | confirm-spreadsheet-id, input-file |
| `sheet copy-to` | POST S `/v4/spreadsheets/*/sheets/*:copyTo` | spreadsheet-id, sheet-id | | destination-spreadsheet-id |
| `values append` | POST S `/v4/spreadsheets/*/values/*:append` | spreadsheet-id, range | | value-input-option, one of input-file, json-values, values, [major-dimension] |
| `values update` | PUT S `/v4/spreadsheets/*/values/*` | spreadsheet-id, range | | as `values append` |
| `values clear` | POST S `/v4/spreadsheets/*/values/*:clear` | spreadsheet-id, range | | confirm-range |
| `values batch-update` | POST S `/v4/spreadsheets/*/values:batchUpdate` | spreadsheet-id | | input-file, [value-input-option] |
| `values batch-clear` | POST S `/v4/spreadsheets/*/values:batchClear` | spreadsheet-id | | input-file, confirm-clear |
| `values batch-clear-by-data-filter` | POST S `/v4/spreadsheets/*/values:batchClearByDataFilter` | spreadsheet-id | | input-file, confirm-clear |
| `values batch-update-by-data-filter` | POST S `/v4/spreadsheets/*/values:batchUpdateByDataFilter` | spreadsheet-id | | input-file, [value-input-option] |
| `folders create` | POST V `/drive/v3/files` | | SAD | name, parent-id |
| `files upload` | POST V `/upload/drive/v3/files` | | `supportsAllDrives=true&uploadType=resumable` | input, name, parent-id, mime-type, [max-bytes] |
| `files copy` | POST V `/drive/v3/files/*/copy` | file-id | SAD | confirm-file-id, [name], [parent-id] |
| `files rename` | PATCH V `/drive/v3/files/*` | file-id | SAD | confirm-file-id, name |
| `files move` | PATCH V `/drive/v3/files/*` | file-id | SAD | confirm-file-id, at least one of add-parents, remove-parents |
| `files trash`, `files untrash` | PATCH V `/drive/v3/files/*` | file-id | SAD | confirm-file-id |
| `files delete` | DELETE V `/drive/v3/files/*` | file-id | SAD | confirm-file-id, acknowledge-permanent-delete |
| `permissions create` | POST V `/drive/v3/files/*/permissions` | file-id | SAD | type, role, [email], [domain], [acknowledge-broad-access] |
| `permissions update` | PATCH V `/drive/v3/files/*/permissions/*` | file-id, permission-id | SAD | confirm-permission-id, role |
| `permissions delete` | DELETE V, same path | file-id, permission-id | SAD | confirm-permission-id |
| `comments create` | POST V `/drive/v3/files/*/comments` | file-id | FF | content |
| `comments update` | PATCH V `/drive/v3/files/*/comments/*` | file-id, comment-id | FF | confirm-comment-id, content |
| `comments delete` | DELETE V, same path | file-id, comment-id | | confirm-comment-id |
| `replies create` | POST V `/drive/v3/files/*/comments/*/replies` | file-id, comment-id | FF | content, [action] |
| `replies update` | PATCH V `/drive/v3/files/*/comments/*/replies/*` | file-id, comment-id, reply-id | FF | confirm-reply-id, content |
| `replies delete` | DELETE V, same path | file-id, comment-id, reply-id | | confirm-reply-id |
| `revisions update` | PATCH V `/drive/v3/files/*/revisions/*` | file-id, revision-id | | confirm-revision-id, at least one of keep-forever, publish |

`files rename`, `move`, `trash`, `untrash` and `delete` also know `--expected-modified-time`; `permissions update` and `delete` know `--expected-role`. Both are only there to be refused.

New query names: `valueInputOption`, `addParents`, `removeParents`. `build_url` skips every option in `c.fields`. So `--mime-type` of an upload and `--value-input-option` of a batch stay out of the URL.

### Arguments

The option names are those of Rust, for example `--destination-spreadsheet-id`, `--confirm-file-id`, `--acknowledge-broad-access`. The grammar of the read slice stays. In addition:

- Flags without a value: `--confirm-clear --keep-forever --publish --acknowledge-permanent-delete --acknowledge-broad-access`.
- Checked as an id: sheet-id, destination, parent-id and each `--confirm-*` with a value, except `--confirm-range`, which follows the rule for a range. `--add-parents` and `--remove-parents` are ids separated by single commas.
- `--value-input-option` is `RAW` or `USER_ENTERED`; `--major-dimension` is `ROWS` or `COLUMNS`; `--action` is `resolve` or `reopen`; `--type` is `user`, `group`, `domain` or `anyone`; `--role` is `organizer`, `fileOrganizer`, `writer`, `commenter` or `reader`.
- Text, json, json-values, values, content, title and name may have 8 MiB (`INPUT_LIMIT`) instead of 8 KiB. The system limits a command line to about 1 MiB in any case. A text that starts with `--` is given as `--text=--x`.
- `--max-bytes` of an upload above 67108864 is a usage error, not capped.
- `files replace-content` with any further words is `Parsed.Unavailable`.

`write_problem(r) -> string` runs first in `run`, also for `--dry-run`. It returns the text of the first problem, or "":

| Problem | Text |
| --- | --- |
| A `--confirm-*` value differs from its target | `A --confirm option must repeat the value that it confirms.` |
| `one_of` is not met exactly | `Give the content with exactly one option. Run: noko gdocs --help` |
| `any_of` is not met | `There is nothing to change. Run: noko gdocs --help` |
| type user or group without `--email`, or any other type with it | `--email goes with --type user or group.` |
| type domain without `--domain`, or any other type with it | `--domain goes with --type domain.` |
| type domain or anyone without the flag | `Sharing with a domain or with anyone needs --acknowledge-broad-access.` |

The table `CONFIRMS: #partial [Option]Option` gives the target of each confirming option. The default `.Account` means none. After `write_problem`, an expected option in `r.seen` ends with `COMMAND_UNAVAILABLE`.

### Body

Commands with `fields`, `wrap` and `constant`:

| Command | Body |
| --- | --- |
| `document create --title` | `{"title":T}` |
| `document batch-update --text` | `{"requests":[{"insertText":{"text":T,"endOfSegmentLocation":{}}}]}` |
| `spreadsheet create` | `{"properties":{"title":T}}` (`wrap = "properties"`) |
| `sheet copy-to` | `{"destinationSpreadsheetId":ID}` |
| `values clear`, `files move` | `{}` |
| `folders create` | `{"name":N,"parents":[P],"mimeType":"application/vnd.google-apps.folder"}` |
| `files upload` | `{"mimeType":M,"name":N,"parents":[P]}` |
| `files copy` | `{}` with `name` and `parents` when given |
| `files rename` | `{"name":N}` |
| `files trash`, `untrash` | `{"trashed":true}`, `{"trashed":false}` |
| `permissions create` | `{"type":..,"role":..}`, then `emailAddress` or `domain` |
| `permissions update` | `{"role":..}` |
| comments and replies | `{"content":C}`, then `"action"` when given |
| `revisions update` | `keepForever` and `published`, each `true` when given |

The table `BODY_NAMES` gives the JSON name of each option, written in enum order. `Mime_Type` comes before `Name` there. Strings go through `google.write_json_string`.

The other commands send a whole document from `--input-file`, `--json-file`, `--json`, `--json-values` or `--values`:

1. A file is read as in the read slice. `scan` must find valid JSON with at most 16,384 values.
2. The walk of `scan` also collects the shape of the top (`walk_open`, `walk_step`, `walk_close`), so the document is walked once. After white space the first byte must be `{` or `[`, so a byte order mark is refused.
3. **Batch commands:** an object with one `requests` list. Each item is an object with exactly one name from the list of its product.
4. **`values append` and `update`:** a list of lists becomes `{"majorDimension":"ROWS","values":LIST}`. An object is sent as it is; then `--major-dimension` is refused. `--values` takes a list only.
5. **`values batch-update` and `batch-update-by-data-filter`:** an object. `valueInputOption` must be in the file or given as the option, not both. The option is put in front: `{"valueInputOption":"RAW",` and the rest of the object.
6. **All others:** an object.

A refusal is `INVALID_ARGUMENT` with a text that names the rule, never the content. A finished body above 8 MiB is `INPUT_TOO_LARGE`. DELETE has no body and no `Content-Type`.

The first code of the shape check, `document_body` and `build_body` is in the notes folder as `sketch/body.odin`. It passes `odin check -vet` with shortened name tables and placeholder texts.

### One change

`Call` replaces the loose arguments of `fetch` and `send_once`:

```odin
@(private)
Kind :: enum u8 {
	Read,
	Write, // a change in one request
	Start, // opens an upload session; creates no file
	Part, // a part of an upload that is not the last one
	Last, // the part with the last byte
}

@(private)
Call :: struct {
	kind:        Kind,
	url, host:   string, // lifetime: the caller of fetch
	body:        []u8, // lifetime: the caller of fetch
	path:        string, // download target of a Read
	from, total: u64, // Start: total only. Part and Last: the position of body
}
```

| Kind | Accepted status | May change something | Limits `total` and `head` |
| --- | --- | --- | --- |
| Read | 200 | no | as today |
| Write | 2xx | yes | 120 s |
| Start | 2xx | no | 30 s |
| Part | 2xx, 308 | no | 300 s |
| Last | 2xx, 308 | yes | 300 s |

`fetch` keeps its one repeat after a 401, for every kind. `attempts` stays 1. For Write and Last, `outcome_of` first applies these rules in this order:

1. An accepted status without a failure is `Ok`.
2. HTTP 400 to 499 goes through `status_of_http`, with or without a readable body. Google refused.
3. A failure with `delivery == .Not_Sent` keeps the mapping of the read slice.
4. Everything else is `Outcome_Unknown`: 3xx, 5xx, a lost or broken answer, a timeout and a cancel after sending.

Read, Start and Part use the existing mapping with their own accepted statuses.

`finish_change(s, sent, out)` handles the answer to Write and Last after a 2xx:

- an empty body prints `{}`;
- one JSON object without the token prints as in the read slice;
- the token in it is `Redaction_Failure`;
- anything else, and memory failure here, is `Outcome_Unknown` with the text `Google accepted the change, but its answer cannot be used. Check the result before you run the command again.`

### Upload

1. `read_input(path, limit)` reads the file with the limit `--max-bytes`. It must be a regular file with at least one byte. The whole file is in memory, as in Rust, so a change to it during the upload has no effect.
2. **Start:** POST with the metadata, `X-Upload-Content-Length: N` and `X-Upload-Content-Type: application/octet-stream`. The answer needs exactly one `Location` that `session_host` accepts: `https://`, one of the two hosts, `/`, printable ASCII without `#` and `\`, at most `URL_LIMIT`. Because the host must be followed by `/`, a port or user name is refused.
3. **Parts:** PUT to the session address with `Content-Range: bytes FROM-LAST/TOTAL`, at most 4 MiB, with the token and no `Content-Type`. The part that ends at the last byte is `Last`.
4. **Answer:** 2xx is `complete`. For a 308, `Range: bytes=0-LAST` gives `acked = LAST + 1`, and no `Range` gives 0. A repeated `Range`, another form, or a number that does not fit is invalid. One valid `Location` replaces the session address. An invalid or a repeated one is invalid only when the upload would continue: an answer that acknowledges every byte stays `Unknown`. The final answer is refused as `REDACTION_FAILURE` when it holds any session address of the upload, as written or with escapes.
5. `upload_next` decides: `Again` sends the next part, `Done` calls `finish_change`, `Unknown` is `Outcome_Unknown`, `Invalid` is `Response_Invalid`.

```odin
upload_next :: proc "contextless" (u: Upload, end: u64, complete: bool, acked: u64) -> (Upload, Upload_Step) {
	if complete {return u, end == u.total ? .Done : .Unknown}
	if acked < u.offset || acked > end {return u, .Invalid}
	if acked == u.total {return u, .Unknown}
	next := u
	next.parts += 1
	next.stalls = acked == u.offset ? u.stalls + 1 : 0
	next.offset = acked
	if next.stalls > MAX_STALLS || next.parts >= MAX_PARTS {return u, .Invalid}
	return next, .Again
}
```

`MAX_STALLS` is 3 and `MAX_PARTS` is 256. The file `sketch/upload.odin` holds this and the three small parsers; it passes `odin check -vet`.

### New and changed failures

| Cause | Code | Exit | Message |
| --- | --- | --- | --- |
| The change may have happened | `OUTCOME_UNKNOWN` | 5 | `Google may have made the change. Check the result before you run the command again.` or `Outcome.detail` |
| `files replace-content` | `COMMAND_UNAVAILABLE` | 5 | `noko cannot check a file before it replaces the content, so this command is not available.` |
| An expected option | `COMMAND_UNAVAILABLE` | 5 | `noko cannot check --expected-modified-time or --expected-role yet. Nothing was changed.` |
| Unknown command | `FORBIDDEN_COMMAND` | 2 | `noko gdocs has no such command. Run: noko gdocs --help` (the word "read" goes) |
| Token in the answer to a change | `REDACTION_FAILURE` | 2 | `Google made the change. Its answer holds the access token, so it was not printed.` |
| Upload larger than `--max-bytes` | `INPUT_TOO_LARGE` | 2 | today's text and ` Raise it with --max-bytes (at most 67108864).` |
| `ACCESS_DENIED` or `NOT_FOUND` for a Drive change | as today | 4, 5 | today's text and ` With this sign-in noko can change only files that it created or that were opened with it.` |
| `TRANSPORT_FAILURE`, `CANCELLED`, `PROVIDER_ERROR`, `PROVIDER_RESPONSE_INVALID`, `RATE_LIMITED` of an upload | as today | as today | today's text and ` The file was not created.` |

The last row is correct because every failure that leaves the file in doubt is `OUTCOME_UNKNOWN`.

`USAGE` lists the 30 commands under a heading `Changes:`. The line "Nothing is written to Google" goes. It says which sign-in access a change needs, and that Google sends a mail when a file is shared with a user or group.

## 6. Ownership and failure paths

- `execute` owns the body builder, the uploaded bytes and the URL buffer until the last request. One `defer` each.
- `document_body` owns the input file and frees it after copying it into the builder. Every `emit` is checked.
- `run_upload` owns every session address of the upload, each a clone made before its answer is destroyed. A `defer` wipes and frees them all.
- Each answer is destroyed in the loop iteration that received it, after `finish_change`.
- The header literals and the number buffers live in the same block as their `perform` call.
- `read_input` gets a `limit` argument. It reads into a buffer of the file's size, then asks for one more byte to see that the file did not grow. It copies only when the file got shorter. A 64 MiB upload is then in memory once, not twice.
- `out` is cleared on failure, as today.
- No thread, no callback, no stored state.

## 7. Lean and Quint

**Lean, for `upload_next`.** A wrong step can skip bytes, never end or report a file that does not exist. New file `odin/connectors/googledocs/proofs/Upload.lean`, in the style of `transport/proofs/Hop.lean`: no `sorry`, no axiom, no import. The task searches the whole file for these words, so its comments must not name them either. Numbers are `Nat`; the code only compares them and adds 1 to counters of at most 256.

```lean
namespace GoogleUpload
structure Upload where
  offset : Nat
  total : Nat
  stalls : Nat
  parts : Nat
inductive Step where | invalid | again | done | unknown deriving DecidableEq
def maxStalls : Nat := 3
def maxParts : Nat := 256
def advance (u : Upload) (acked : Nat) : Upload :=
  { u with offset := acked, parts := u.parts + 1, stalls := if acked = u.offset then u.stalls + 1 else 0 }
def next (u : Upload) (endAt : Nat) (complete : Bool) (acked : Nat) : Upload × Step :=
  if complete = true then (u, if endAt = u.total then .done else .unknown)
  else if acked < u.offset ∨ endAt < acked then (u, .invalid)
  else if acked = u.total then (u, .unknown)
  else if maxStalls < (advance u acked).stalls ∨ maxParts ≤ (advance u acked).parts then (u, .invalid)
  else (advance u acked, .again)
```

Theorems:

1. `done_is_whole`: the step is `done` exactly when `complete` is true and `endAt = u.total`.
2. `again_in_order`: for `again` with `endAt ≤ u.total`, the new offset is at least the old one, at most `endAt` and below `total`, and `total` is unchanged.
3. `again_counts`: for `again`, `parts` grows by 1 and is below 256, and `stalls` is at most 3.
4. `parts_bounded`: a list of steps that are all `again`, from `parts = 0`, has fewer than 256 entries. With the part that ends the upload, at most 256 are sent.
5. `no_gap`: with `sent` as the highest end so far and `offset ≤ sent`, after `again` the new offset is at most `max sent endAt`. So a part never starts after a byte that was not sent.

`main` prints one row for each combination, in this order of loops: `(offset, end)` in (0,5) (0,10) (4,5) (4,10) (9,10) with total 10; stalls 0, 2, 3; parts 0, 254, 255; answer `complete`, then acked 0, 3, 4, 5, 9, 10, 11. These are 360 rows of the form `offset end stalls parts answer -> step offset stalls parts`, where answer is `c` or the number. `tests/google_docs/vectors/main.odin` prints the same rows from `upload_next`. The gate compares them byte by byte.

**Quint: none.** There is one process, one sequence and no stored state. The renewal of a token across processes is modelled in `auth/refresh.qnt` and called unchanged. W3 and W4 are single decisions, checked against what the server recorded.

## 8. Files

| File | Change |
| --- | --- |
| `odin/connectors/googledocs/commands.odin` | enums, `Command` fields, 30 rows, names, checks of values, `USAGE` |
| `odin/connectors/googledocs/body.odin` | new: request names, the shape walk, `build_body`, `write_problem` |
| `odin/connectors/googledocs/upload.odin` | new: `upload_next`, header parsers, `run_upload` |
| `odin/connectors/googledocs/request.odin` | three query names; skip `c.fields` |
| `odin/connectors/googledocs/reply.odin` | two statuses, texts of section 5 |
| `odin/connectors/googledocs/run.odin` | `Call`, `Kind`, `outcome_of`, `finish_change`, branch in `execute` |
| `odin/connectors/googledocs/file_{darwin,other}.odin` | `limit` for `read_input` |
| `odin/connectors/googledocs/googledocs_test.odin` | see section 9 |
| `odin/connectors/googledocs/write_test.odin` | new, `#+test`, 7 procedures |
| `odin/connectors/googledocs/proofs/Upload.lean` | new |
| `odin/connectors/registry/family_googledocs.odin` | host and 30 rows |
| `odin/cmd/noko/main.odin` | the comment of the `gdocs` line only |
| `tests/google_docs/write_check.py`, `write_mutants.py`, `vectors/main.odin` | new |
| `tests/google_docs/check.py`, `mutants.py` | the fourth host, reuse, one changed case |
| `tests/connector_base/server.py` | a 1xx or 204 answer has no `Content-Length` and no `Transfer-Encoding` |
| `mise.toml` | the new task, its entry in `[tasks.test]`, the test count of `verify:gdocs-read` |
| `docs/migration/noko-gdocs-read.md` | the changed text of `FORBIDDEN_COMMAND` and a link to this page |
| `docs/migration/noko-connector-guide.md`, `ODIN-PACKAGES.md` | writes exist now |

`connectors/catalog`, `odin/operator`, `googledocs_darwin.odin` and the test driver do not change.

## 9. Acceptance tests

Expected values are written by hand from section 5 and the Rust tests, never taken from the program.

### Changes in `googledocs_test.odin`

- `ROUTES` becomes `#partial`. The test `routes` requires a row for each operation whose `change` is `.None` and no row for the others.
- `write_commands_are_unknown` becomes `unknown_commands`: `files shred`, `document delete`, `spreadsheet delete`, `sheet copy`, `values delete`, `folders delete`, `drives create`. `files replace-content` is `Unavailable`, with exit 5 and the exact line.
- `family_matches_the_commands` expects 56 operations, four hosts, and the effect and scope of each write row.
- `messages` gets the new text of `FORBIDDEN_COMMAND`.

The file keeps 10 procedures.

### Unit tests in `write_test.odin`, 7 procedures

1. `write_routes`: for each of the 30 commands the arguments, the full URL and the exact body as literals, once with every option and once with the required ones. The range `A 1!B2:C/3?x=1&y` gives `/values/A%201%21B2%3AC%2F3%3Fx%3D1%26y:append`. Every operation with a change needs a row.
2. `write_arguments`: each closed word list with one wrong word; lists of parents `a,b`, `a,,b`, `,a`; upload `--max-bytes` 67108864 and 67108865; a flag with a value; each required option left out once; a content of 8 KiB + 1 is accepted.
3. `guards`: each row of the `write_problem` table; each confirming option with a value that differs in the last byte; the expected options.
4. `documents`: the rules for values and batch values, `{}` with the option gives exactly `{"valueInputOption":"RAW"}`, a value in both places, in neither place, an object with `--values`, `[1,2]`, `[[1],2]`, a byte order mark.
5. `batch_requests`: `[]`; two good items; a Sheets name in a Docs body and the reverse; two names in one item; `{}` as item; a list as item; `requests` twice, as an object, missing, only nested; a name with `\u0073`; the lengths 40 and 69 and that both lists are sorted without repeats.
6. `upload_steps`: the sequences of Rust's `upload.rs` as (offset, end, answer): four stalls at 0; ack 10 of 20, stall, done; three stalls, progress, three stalls, done; going back; past the end; early 2xx; all bytes acknowledged; part 256. Then `acked_bytes` for `bytes=0-0`, `bytes=0-`, `bytes=1-5`, `bytes=0-5 `, `Bytes=0-5`, `bytes=0-18446744073709551615` and a repeated header; `session_host` for both hosts, `http`, a port, a user name, a fragment, `https://upload.googleapis.com.evil.test/x`, no path.
7. `write_messages`: code, exit and text of each row of the failures table, and `outcome_of` for all five kinds against statuses 200, 204, 302, 308, 400, 404, 500 and the codes `Connect` (not sent), `Io`, `Timeout`, `Cancelled` and `Too_Large` (after sending).

`fetch`, the upload loop and all sockets are covered by the end-to-end cases.

### End-to-end cases, `write_check.py`

It uses `Case`, `Run` and the driver of the read slice, with one more loopback server for `upload.googleapis.com`.

| Case | Expectation |
| --- | --- |
| `changes` | For the 29 commands without upload: method, host, raw target, body bytes, one bearer, `Content-Type` except for DELETE. No other host gets a connection. A 204 without `Content-Length`, as Google must send it, prints `{}` |
| `guards` | Wrong or missing confirmations and flags, `replace-content`, expected options, `--role owner`: exact code and no connection |
| `bodies` | Bytes from a file arrive unchanged. Unknown request names, 16,385 values, 8 MiB + 1, a link and a FIFO send nothing |
| `outcomes` | For POST, PUT, PATCH and DELETE: 302, 500, 503, a cut answer, a closed connection, 200 with HTML and a cancel while waiting give `OUTCOME_UNKNOWN` after exactly one request. 400, 403, 404, 409, 412 and 429 give their own code. A closed port gives `TRANSPORT_FAILURE`. An echoed token, raw and escaped, is refused with a text that says the change was made |
| `renewed` | One 401: one refresh, then the same body bytes with the new bearer. Always 401: two requests, exit 4 |
| `upload` | 9 MiB of random bytes: the headers of the start, three parts with exact `Content-Range`, the SHA-256 of the joined parts, the bearer on each, the printed answer. Files of 1 byte and of exactly 4 MiB take one part. Sessions on both hosts |
| `upload_resumed` | Google takes only a piece; no `Range` at the start; three stalls and then progress; a moved session; a 401 in the middle |
| `upload_refused` | Fourth stall, a step back, too many bytes, a bad or repeated `Range`, a bad or repeated `Location`, no `Location`: `PROVIDER_RESPONSE_INVALID` with the exact number of requests. An early 2xx, and a 308 for all bytes: `OUTCOME_UNKNOWN`. A 500 at the start and in part 1 of 2: `PROVIDER_ERROR` and "not created". A 500 for the last part: `OUTCOME_UNKNOWN`. A cancel in part 1: `CANCELLED` |
| `upload_input` | Empty, absent, link, folder, FIFO, one byte above `--max-bytes`: no connection |
| `sign_in` | A record with the three reader scopes: each product names its `:writer` access. No connection |
| `shipped` | The real `noko` with an isolated `HOME`: `--dry-run` for all 30 commands, a mismatch, `replace-content`, exit 4 without a sign-in. `HOME` stays empty |

Every case scans output and files for `canary-`. The session addresses of the fake server contain `canary-session`, so a printed one is found.

### Mutation controls

`write_mutants.py`: each value of `GDOCS_MUTANT` fails exactly its case, with a clean run before and after.

| Mutant | Defect | Case |
| --- | --- | --- |
| `confirm_ignored` | `write_problem` does not compare confirmations | `guards` |
| `names_unchecked` | every batch request name is known | `bodies` |
| `retry_write` | `fetch` sends a `Write` again after a 503 | `outcomes` |
| `unknown_as_failed` | `Write` uses the mapping of a read | `outcomes` |
| `early_done` | a 2xx before the last part is `Done` | `upload_refused` |
| `stall_more` | `MAX_STALLS` is 4 | `upload_refused` |
| `last_as_part` | the last part uses the mapping of `Part` | `upload_refused` |

`unknown_as_failed` and `retry_write` act on `Kind.Write` only, so the upload cases do not see them.

## 10. The mise task

Insert after `verify:gdocs-read`, and add `"verify:gdocs-write"` after `"verify:gdocs-read"` in `[tasks.test] depends`. In `verify:gdocs-read` change `googledocs:10` to `googledocs:17` and nothing else.

```toml
[tasks."verify:gdocs-write"]
description = "Verify the changes of noko gdocs: package boundaries, the Lean proof of the upload step with production vectors, unit tests, loopback writes and uploads over TLS, the real CLI without network, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
suite=tests/google_docs
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/connectors/googledocs --require odin/connectors/google --require odin/connectors/auth --require odin/connectors/transport --forbid odin/connectors/registry --forbid odin/connectors/gmail --forbid odin/approot --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
proof=odin/connectors/googledocs/proofs/Upload.lean
if grep -nwE 'sorry|admit|native_decide|unsafe|partial|^axiom' "$proof"; then echo "proof hole or new axiom"; exit 1; fi
.raven/raven lean prove "$proof"
odin build "$suite/vectors" -vet -o:none -out:"$d/vectors"
python -B "$suite/write_check.py" proofs "$d/vectors" "$d/proofs"
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in googledocs:17 registry:2; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$d/$mode/$package-fixture.XXXXXXXX")
    out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  odin build "$suite/driver" -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko -vet -vet-packages:main,connector_googledocs -o:"$mode" -out:"$d/$mode/noko"
  python -B "$suite/write_check.py" run "$d/$mode/driver" "$d/$mode/noko" "$d/$mode/run"
done
python -B "$suite/write_mutants.py" "$d/mutants"
'''
```

Cases and mutants use at most 2 workers. The mutants are built with `-o:none`.

## 11. Implementation instructions

This phase allows `odin check` and `typecheck.py` only. Write every test and the proof, but run none.

1. Read this page, `noko-gdocs-read.md`, the package `odin/connectors/googledocs`, `transport/transport.odin`, `tests/google_docs/*`, `tests/connector_base/{check,server}.py`, `transport/proofs/Hop.lean`, the safety `SKILL.md` and sections 2 to 6 of its `GUIDE.md`. Read `sketch/body.odin` and `sketch/upload.odin` in the notes folder.
2. `commands.odin`: add the enum values in the order of section 4, the new `Command` fields, the writer needs `google.Need{.Docs, .Writer}` and so on, and 30 rows from the routes table. Option names are `--` plus the Rust name; extend `FLAGS`. Add the options that are only refused to `optional`. Set `fields` from the body table and to `{.Value_Input}` for the two batch updates of values.
3. Extend `accept_value` with the rules of section 5. The large length limit is one constant bit set. For `.Max_Bytes`, a command with the trait `Upload` refuses more than the cap.
4. In `cli_parse`, answer `files replace-content` with `.Unavailable` before the search in `COMMANDS`. `report_parse` handles it.
5. `request.odin`: three names in `QUERY_NAMES`, and skip `o in c.fields`.
6. `body.odin`: start from the sketch. Copy the 40 and 69 names of `core/src/catalog.rs` at `3c7ee38`. Complete `BODY_NAMES` and `CONFIRMS`, write the texts of section 5, add the checks of permissions to `write_problem`, and check the 8 MiB limit at the end of `build_body`. No other place may switch over single operations.
7. `file_darwin.odin`: `read_input(path, limit, allocator)` as in section 6. Keep the open flags and the checks. Adapt the stub and `load_input`.
8. `reply.odin`: add `Outcome_Unknown` and `Command_Unavailable` to `Status` and `EXITS`, then the texts. Both print `detail` when it is set.
9. `run.odin`: introduce `Kind` and `Call`. Change `send_once`, `outcome_of` and `fetch`. `read_one`, `read_pages` and `read_media` pass `.Read` and behave as before. In `send_once`, write one request literal per kind in the block of its `perform` call. For `Write`, choose the method from `change` with one switch. A DELETE sends `Accept` only.
10. `execute`: `write_problem`, expected options, input and body, upload file, URL, dry run, then the rest as today. A command with `change != .None` goes to `run_change` or, with the trait `Upload`, to `run_upload`.
11. `upload.odin`: start from the sketch and add `run_upload`. The mutants `early_done` and `stall_more` are here. Build `Content-Range` with `google.Writer` in a buffer of 80 bytes. Take `Location` and `Range` from the answer before it is destroyed. Destroy with a `defer` inside the loop body.
12. The registry family, then `HOSTS` in the same order.
13. Tests in `googledocs_test.odin` and `write_test.odin` as in section 9.
14. `Upload.lean` and `vectors/main.odin`. Prove by unfolding `next`, splitting the conditions and `omega`; `parts_bounded` by induction over the list with the statement for any start value.
15. `check.py`: add `UPLOAD = "upload.googleapis.com"` to `APIS`, give `run_cases` a parameter `cases=CASES`, and in `shipped` use `files shred` instead of `files delete`. `mutants.py`: move the body of `main` into `control(directory, table, cases)`. The read suite must otherwise stay as it is.
16. `write_check.py`: modes `run`, `case` and `proofs`. `proofs` runs `lean --run` and the vectors program, requires 360 rows from each, compares the bytes and requires the five theorem names. For uploads the fake Google is a function that keeps the state of the session. `write_mutants.py` calls `mutants.control`.
17. `mise.toml`, the guide, `ODIN-PACKAGES.md`, the read page and the comment in `main.odin`.
18. Run `typecheck.py` with base `f7bbc98d2e6627e8176dd537cf200263e1337b2b` and the safety check. Trace each test by hand. In `notes/implementation.md` list every test, the proof and the mutants as NOT RUN. Name first: the Lean proof, the test count 17, `outcome_of` against the pinned client's phases, the read suite after the change to `send_once`, and the 308 answer with an empty body.

## 12. Left open

- **`files replace-content` and the expected options.** They need a read of the current state before the change. Drive has no condition in the request itself, so a gap between check and change would remain. Rust refuses them too.
- **Transfer of ownership**, and turning off the mail that Google sends when a file is shared.
- **Resuming an upload** after noko ended. The session address would have to be stored as a secret. Within one run, a lost connection ends the upload.
- **Uploads above 64 MiB**, the limit of Rust.
- **Conversion** of an uploaded file into a Google document. The type of the content is always sent as `application/octet-stream`, as in Rust.
- **Google's reason for a 400** is not printed, only the status. It can repeat the user's content. A batch body with a mistake is therefore hard to correct.
- **Workflow steps** `noko/google-docs-write`, `noko/google-sheet-write` and `noko/google-drive-write`: no Odin workflow host calls `noko gdocs` yet.
- **Linux and Windows:** `UNSUPPORTED`, as in the base.

## 13. What only a real account can show

These statements about Google come from its published references as known to the author. They were not looked up again in this phase.

- That Google accepts each of the 30 requests, above all `supportsAllDrives`, `fields=*` for comments and replies, the encoded range before `:append` and `:clear`, and `valueInputOption` in the batch body.
- That `drive.file` allows the changes to files that noko created, and how Google answers for other files and parent folders.
- That an upload session is on one of the two hosts, that a 308 has `Range` in the form above, and that Google takes parts of 4 MiB.
- That Drive creates no file before the last byte (difference 14).
- The real reason words of a 403 for changes.
- Times and sizes of real batch updates.

## 14. Gekko gaps

None. This slice has no window, drawing or native text.
