# Noko: read Google Docs, Sheets and Drive

Design for slice `noko-gdocs-read` (audit item N36), base commit `a7b0d28`. Rust reference: `3c7ee38`, read with `git show`.

Status: implemented, not built or run; only type checks. Section 13 lists what only a real account can show.

Found while implementing, and now part of the text below:

- The URL limit is 8 KiB less 64 bytes, not 32 KiB: the pinned HTTP client refuses a longer request line. A longer URL is `INPUT_TOO_LARGE` before any sign-in.
- A reply or input file with a NUL byte anywhere is refused, not only at its end: the JSON tokenizer stops at one, so later bytes would pass unchecked.
- `scan` looks for the end of the text before the tokenizer error, because the tokenizer reports the end as an error too. The first sketch would have refused every reply.

## 1. Outcome

`noko gdocs` reads Google Docs, Sheets and Drive with the account of `noko google auth`. It has the 26 read commands of the three Rust readers. The write commands are the next slice, [noko-gdocs-write.md](noko-gdocs-write.md) (N37).

### User journeys

1. **Read a document.** The user has signed in with the default services. `noko gdocs document get --document-id ID` prints Google's JSON.
2. **A service is missing.** The default sign-in has Docs but not Drive or Sheets. `noko gdocs files list` prints `The Google account "google-personal" has not allowed drive:reader. Run: noko google auth login --account google-personal --service drive:reader`. Nothing was sent.
3. **Find files.** `noko gdocs files list --query "name contains 'plan'" --page-all --max-pages 3` prints `{"nextPageToken":...,"pages":[...]}`. A token that is not null says that more is left.
4. **Save a file.** `noko gdocs files download --file-id ID --output photo.jpg` writes any file, also a binary one. An existing file stays unless `--overwrite` is given, and stays whole if the download fails.
5. **Save a Google Doc.** `files download` on a Google Doc is refused by Google. The message names `files export --mime-type application/pdf`.
6. **Try it first.** `--dry-run` checks arguments and input file and needs no sign-in.

## 2. Verified current gap

| Fact | Where |
| --- | --- |
| There is no Docs, Sheets or Drive code. The audit says MISSING and is right | `odin/connectors/` has `auth catalog gmail google host registry secret transport web`; `docs/migration/noko-connector-guide.md:134-138` names N36 |
| `google.lease` returns a token for an account and a need, and sends nothing when the scope is missing | `odin/connectors/google/google.odin:666` |
| The needs `docs:reader`, `sheets:reader` and `drive:reader` exist with the Rust scopes | `odin/connectors/google/services.odin:77-87` |
| `google.message` names the sign-in command for each failure | `google.odin:795` |
| A credential goes to one authority only | `odin/connectors/transport/transport.odin:457` |
| `download` streams into a new 0600 file and refuses an existing target. It cannot replace one | `transport.odin:220`, `file_darwin.odin:49` and `:85` |
| `Pager` finds a repeated cursor and limits pages and bytes | `transport/pager.odin:28` |
| Every dispatched word must be in `SERVICE_RESERVED`, in order | `odin/cmd/noko/service_serve.odin:25`, `service_serve_test.odin:77-79` |
| No file under `odin/connectors` or `odin/cmd` except tests may name `Test_Setup` | `tests/connector_base/check.py:596-610` |

### The Rust reference

`crates/plugins/google-documents/read/src/lib.rs` (requests, pages), `core/src/catalog.rs` (commands and flags), `cli/src/lib.rs` (arguments, exit codes), `bins/noko-google-docs-reader/src/read_handler.rs` (plan, limits, errors, output).

| Topic | Rust | Here |
| --- | --- | --- |
| Commands and flags | 1 + 7 + 18 commands in three binaries | The same words and flags in one command, plus `--account` |
| Response limit | 8 MiB; `--max-bytes` 1 and up, capped at 64 MiB | Same |
| Pages | 10 by default, 1 to 100, `--page-all` | Same, plus 64 MiB in total |
| Request body | JSON file up to 8 MiB, depth 128, 16,384 nodes | Same; the depth counts objects and arrays only, and the file must hold an object |
| Redirects, retries | None | None, except one repeat after a 401 |
| Output | Google's JSON; `{"nextPageToken","pages"}`; `{"command","dryRun"}` | Same fields |
| Exit codes | 2 input, 3 stale, 4 sign-in, 5 service | Same |

### Deliberate differences, with the reason

1. **Binary files.** Rust turns every download into UTF-8 text, so an image or PDF always fails with `PROVIDER_RESPONSE_INVALID`. Here `--output` streams the bytes unchanged. Without `--output`, bytes that are not UTF-8 are refused with `OUTPUT_REQUIRED`.
2. **`fields=*` for `about`, `comments` and `replies`.** Drive v3 requires `fields` there. Rust never sends it, so those five commands get HTTP 400.
3. **Shared drives.** Drive v3 needs `supportsAllDrives=true` for a file on a shared drive, and `corpora=drive` plus `includeItemsFromAllDrives=true` for a list with `driveId`. Rust sends none, so these reads fail. The routes table has the exact additions. A list without `--drive-id` is the same as in Rust.
4. **A 403 is not always a scope problem.** Rust reports `SCOPE_MISMATCH` for each. The scope is checked before sending here, so the usual causes are others. Section 5 tells them apart by Google's fixed reason words. Google's own message is never printed.
5. **An echoed token stops the output.** Rust replaces it with `[REDACTED]`, which changes the document. Here the reply is refused with `REDACTION_FAILURE`. A file saved with `--output` is not scanned: it is streamed and must stay unchanged.
6. **Errors go to standard error** as one JSON line, as in `noko google`. Standard output stays empty on failure.
7. **Pages keep Google's text.** Rust sorts all keys. The values are equal.
8. **A download ends without an added newline** on standard output, so that the text is exact.
9. **`--output` answers `{"bytes":N}`** instead of `{}`.
10. **Arguments are checked before the sign-in.** Rust reports `AUTH_REQUIRED` for a missing id when nobody is signed in.
11. **Meaningless options are refused:** `--max-pages` without `--page-all`, `--overwrite` without `--output`, a page size outside 1 to 1000, an unknown view mode. Rust ignores the first two and sends the others.
12. **No token from the environment.** Rust also took `*_ACCESS_TOKEN`, service accounts and `gcloud`. The sign-in design left those out.
13. **A download may take 120 s** (the default of the base). Rust stops all requests after 30 s, too short for 64 MiB on a slow line. Other requests keep 30 s.

The statements about Google in 2 and 3 come from the published Drive v3 reference as known to the author. They were not looked up again in this phase and are in section 13.

## 3. Invariants

- **D1.** Only the 26 routes of section 5 can be sent, to three fixed hosts. Three of them are POST and all of them only read.
- **D2.** No caller text can add a path segment, a query parameter or a host. Ids are `[A-Za-z0-9_-]{1,1024}`; every other value is percent-encoded and never `.` or `..` in a path.
- **D3.** The token goes only into the `Authorization` header of the route's own host. It is never in a URL, message or standard output.
- **D4.** Arguments, input file and output target are checked before a lease is asked for. `--dry-run` opens neither store nor network.
- **D5.** A request is sent at most twice: once, and once more after a 401 with a renewed token.
- **D6.** On failure standard output is empty, and the target file is as before.
- **D7.** A reply is used only as a whole: HTTP 200, one JSON object, at most 128 levels, within the limit.
- **D8.** Paging ends: at most 100 pages and 64 MiB plus one page, and a repeated cursor, the one of `--page-token` included, is an error even when a limit is reached with it. A limit is not an error; the output keeps the next cursor. A cursor from Google that `--page-token` or the URL limit would refuse is an invalid reply and is neither followed nor returned.
- **D9.** An existing file is replaced only with `--overwrite`, and only by a complete download.

## 4. Packages and public API

```
odin/cmd/noko/googledocs_darwin.odin   HOME, store, signals, two clients, output
        |
odin/connectors/googledocs             commands, requests, replies, files
        |          |            |
connectors/google  connectors/auth  connectors/transport
```

`googledocs` imports `google`, `auth`, `transport`, `secret` and `core` only. Its test file may import `registry`.

```odin
package connector_googledocs

MUTANT :: #config(GDOCS_MUTANT, "")

Operation :: enum u8 {
	Document_Get,
	Spreadsheet_Get, Spreadsheet_Filter, Values_Get, Values_Batch_Get, Values_Filter, Metadata_Get, Metadata_Search,
	About_Get, Changes_Start, Changes_List, Drives_List, Drives_Get, Files_List, Files_Get, Files_Download, Files_Export,
	Permissions_List, Permissions_Get, Comments_List, Comments_Get, Replies_List, Replies_Get,
	Revisions_List, Revisions_Get, Revisions_Download,
}

Option :: enum u8 {
	Account, Dry_Run, Document_Id, Spreadsheet_Id, File_Id, Drive_Id, Permission_Id, Comment_Id, Reply_Id, Revision_Id,
	Metadata_Id, Range, Include_Tabs, Suggestions, Input_File, Query, Page_Size, Page_Token, Page_All, Max_Pages,
	Mime_Type, Max_Bytes, Output, Overwrite,
}

// Borrows the argument strings.
Request :: struct {
	help:      bool,
	op:        Operation,
	seen:      bit_set[Option],
	values:    [Option]string,
	max_bytes: u64, // 8 MiB, at most 64 MiB
	max_pages: int, // 10, 1 to 100
}

Parsed :: enum u8 {Usage, Unknown_Command, Ok}

Env :: struct { // borrowed pointers only; one thread
	google: ^google.Env,       // store, token client, clock
	client: ^transport.Client, // opened with the hosts of registry.find("googledocs")
	cancel: ^transport.Cancel, // may be nil
}

USAGE :: `...`
HOSTS: [3]string // for the test that compares them with the family

// args are the words after "gdocs".
cli_parse :: proc(args: []string) -> (Request, Parsed)
// The registry id of an operation, for example "files_list".
operation_id :: proc(op: Operation) -> string
// The whole command except help. Fills out on success and err on failure; returns the exit code.
run :: proc(env: ^Env, r: ^Request, out, err: ^strings.Builder) -> int
// The usage error for a failed cli_parse; returns 2.
report_parse :: proc(p: Parsed, err: ^strings.Builder) -> int
```

`run` with `Dry_Run` must accept `env = nil`.

### Two small changes in the base

1. `transport.download` gets a last parameter `replace := false`. `part_create` gets it too and stores it in `Part`: an existing target is allowed only when `replace` is true and `lstat` says regular file. `part_commit` uses flags `0` instead of `RENAME_EXCL` in that case. The stub in `transport_other.odin` takes the same parameter. Existing callers do not change. A rename from outside the package would need a second temporary name and its own cleanup.
2. In `google/flow.odin`, `Writer`, `put`, `put_encoded` and `put_field` lose `@(private)`. They are the bounded percent encoder. No second one is written.

### `odin/connectors/registry/family_googledocs.odin`

Id `googledocs`, title `Google Docs, Sheets and Drive`, `hosts` and `credential_hosts` = `docs.googleapis.com`, `sheets.googleapis.com`, `www.googleapis.com`, header `Authorization`, prefix `Bearer `. 26 operations, all `.Read`. The ids are the enum names in lower case. The scope is the full URL of `documents.readonly`, `spreadsheets.readonly` or `drive.readonly`.

## 5. Behaviour

### Arguments

`noko gdocs GROUP VERB [--name value | --name=value]...`. No arguments, `--help`, `-h` or `help` alone print `USAGE` with exit 0. The option names are those of Rust: `--account --dry-run --document-id --spreadsheet-id --file-id --drive-id --permission-id --comment-id --reply-id --revision-id --metadata-id --range --include-tabs-content --suggestions-view-mode --input-file --query --page-size --page-token --page-all --max-pages --mime-type --max-bytes --output --overwrite`.

- Every command takes `--account` (default `google.DEFAULT_ACCOUNT`, checked with `auth.valid_name`) and `--dry-run`.
- `--dry-run`, `--page-all` and `--overwrite` take no value, not even with `=`.
- A repeated option, an option of another command, a missing value, a separate value that starts with `--`, a positional word and an empty value are usage errors.
- Each value is valid UTF-8 without NUL and at most 8 KiB.
- `--include-tabs-content` is `true` or `false`. `--suggestions-view-mode` is `DEFAULT_FOR_CURRENT_ACCESS`, `SUGGESTIONS_INLINE`, `PREVIEW_SUGGESTIONS_ACCEPTED` or `PREVIEW_WITHOUT_SUGGESTIONS`.
- Numbers are ASCII digits only and are checked for overflow before each step. `--page-size` 1 to 1000, `--max-pages` 1 to 100, `--max-bytes` 1 up to the largest `u64`, then capped at 64 MiB.
- An unknown pair of words is `Unknown_Command`. The write commands were unknown here until [noko-gdocs-write.md](noko-gdocs-write.md) added them.

### Routes

`*` stands for the next id, in order. *Paged* means the options `--page-size --page-token --page-all --max-pages`. D, S, V are the hosts `docs`, `sheets` and `www`. An option is optional unless it is an id in the path or marked "required".

| Command | Host and path | Ids | Other options | Fixed query |
| --- | --- | --- | --- | --- |
| `document get` | D `/v1/documents/*` | document-id | include-tabs-content, suggestions-view-mode | |
| `spreadsheet get` | S `/v4/spreadsheets/*` | spreadsheet-id | | |
| `spreadsheet get-by-data-filter` | S `/v4/spreadsheets/*:getByDataFilter` | spreadsheet-id | input-file required | POST |
| `values get` | S `/v4/spreadsheets/*/values/*` | spreadsheet-id, range | | |
| `values batch-get` | S `/v4/spreadsheets/*/values:batchGet` | spreadsheet-id | range required, sent as `ranges` | |
| `values batch-get-by-data-filter` | S `/v4/spreadsheets/*/values:batchGetByDataFilter` | spreadsheet-id | input-file required | POST |
| `developer-metadata get` | S `/v4/spreadsheets/*/developerMetadata/*` | spreadsheet-id, metadata-id | | |
| `developer-metadata search` | S `/v4/spreadsheets/*/developerMetadata:search` | spreadsheet-id | input-file required | POST |
| `about get` | V `/drive/v3/about` | | | `fields=%2A` |
| `changes start-token` | V `/drive/v3/changes/startPageToken` | | drive-id | with drive-id: `supportsAllDrives=true` |
| `changes list` | V `/drive/v3/changes` | | drive-id, paged, page-token required | with drive-id: `supportsAllDrives=true&includeItemsFromAllDrives=true` |
| `shared-drives list` | V `/drive/v3/drives` | | query, paged | |
| `shared-drives get` | V `/drive/v3/drives/*` | drive-id | | |
| `files list` | V `/drive/v3/files` | | drive-id, query, paged | with drive-id: `corpora=drive&supportsAllDrives=true&includeItemsFromAllDrives=true` |
| `files get` | V `/drive/v3/files/*` | file-id | | `supportsAllDrives=true` |
| `files download` | V `/drive/v3/files/*` | file-id | max-bytes, output, overwrite | `supportsAllDrives=true&alt=media` |
| `files export` | V `/drive/v3/files/*/export` | file-id | mime-type required, max-bytes, output, overwrite | |
| `permissions list` | V `/drive/v3/files/*/permissions` | file-id | paged | `supportsAllDrives=true` |
| `permissions get` | V `/drive/v3/files/*/permissions/*` | file-id, permission-id | | `supportsAllDrives=true` |
| `comments list` | V `/drive/v3/files/*/comments` | file-id | paged | `fields=%2A` |
| `comments get` | V `/drive/v3/files/*/comments/*` | file-id, comment-id | | `fields=%2A` |
| `replies list` | V `/drive/v3/files/*/comments/*/replies` | file-id, comment-id | paged | `fields=%2A` |
| `replies get` | V `/drive/v3/files/*/comments/*/replies/*` | file-id, comment-id, reply-id | | `fields=%2A` |
| `revisions list` | V `/drive/v3/files/*/revisions` | file-id | paged | |
| `revisions get` | V `/drive/v3/files/*/revisions/*` | file-id, revision-id | | |
| `revisions download` | V `/drive/v3/files/*/revisions/*` | file-id, revision-id | max-bytes, output, overwrite | `alt=media` |

Query names: `driveId`, `pageSize`, `pageToken`, `q`, `mimeType`, `includeTabsContent`, `suggestionsViewMode`, `ranges`. The order in the URL is options in enum order, then the page token, then the fixed query. `changes list` needs `--page-token` also with `--page-all`.

The three POST commands send `Content-Type: application/json` and the input file's bytes as they are. Every request sends `Accept: application/json`, downloads `Accept: */*`. The URL is built in a buffer of 8 KiB less 64 bytes; one that does not fit is `INPUT_TOO_LARGE`.

### Input file

Opened read-only, close-on-exec, non-blocking and without following a final link. It must be a regular file of at most 8 MiB; the read loop handles EINTR and stops at the limit plus one byte. The content must pass `scan` (below) with `object` true and at most 16,384 nodes. Anything else is `INVALID_ARGUMENT`, a longer file `INPUT_TOO_LARGE`.

### One request

`fetch` sends with `attempts = 1` and `redirects = 0`. After a 401 it destroys the response, asks `google.lease` once more with `rejected = lease.generation` and sends once more. A second 401 is `AUTH_REQUIRED`. The new token stays in the session for later pages.

The limits: `body` = 8 MiB, or `--max-bytes` for the three media commands. `total` = 30 s, or 120 s for media.

### Reply check

`is_valid` limits the depth to 128, so its recursion is bounded, and the token loop has no recursion.

```odin
Reply :: struct {
	valid, object, leak, bad_next: bool,
	nodes:                         int,
	next:                          string, // owned; "" means the last page
}

@(private)
scan :: proc(data: []u8, token: string, allocator := context.allocator) -> (r: Reply, err: runtime.Allocator_Error) {
	// The tokenizer ends at a NUL byte, so bytes after one would pass unseen.
	if strings.index_byte(string(data), 0) >= 0 || !json.is_valid(data, .JSON) {return {}, nil}
	found: Reply
	found.valid = true
	found.leak = token != "" && strings.contains(string(data), token)
	published := false
	defer if !published {delete(found.next, allocator)}
	t := json.make_tokenizer(string(data), .JSON)
	depth, seen_next := 0, false
	before, last: json.Token
	for {
		k, terr := json.get_token(&t)
		// The end of the text is reported as an error as well.
		if k.kind == .EOF {break}
		if terr != .None {return {}, nil}
		if last.kind == .Invalid {found.object = k.kind == .Open_Brace}
		value := false
		#partial switch k.kind {
		case .Colon:
			found.nodes -= 1 // the key before it was counted as a value
		case .Comma:
		case .Close_Brace, .Close_Bracket:
			depth -= 1
		case:
			found.nodes += 1
			value = last.kind == .Colon
		}
		if value && depth == 1 && before.text == `"nextPageToken"` {
			if seen_next {found.bad_next = true}
			seen_next = true
			if k.kind == .String && len(k.text) > 2 {
				if found.next == "" {
					text, uerr := json.unquote_string(k, .JSON, allocator)
					if uerr != .None {return {}, .Out_Of_Memory}
					found.next = text
				}
			} else if k.kind != .Null {
				found.bad_next = true
			}
		}
		if k.kind == .Open_Brace || k.kind == .Open_Bracket {depth += 1}
		if token != "" && !found.leak && k.kind == .String && len(k.text) >= len(token) + 2 && strings.index_byte(k.text, '\\') >= 0 {
			plain, uerr := json.unquote_string(k, .JSON, allocator)
			if uerr != .None {return {}, .Out_Of_Memory}
			found.leak = strings.contains(plain, token)
			delete(plain, allocator)
		}
		before, last = last, k
	}
	published = true
	return found, nil
}
```

The length test keeps the cost low: the token is printable ASCII, so an escaped copy is never shorter than the token, and most strings of a document are shorter.

### Output

- JSON commands: the reply without white space at its end, then one newline. The checks come in this order: `valid`, `object`, `leak`.
- `--page-all`: `{"nextPageToken":null,"pages":[...]}` or the cursor as a JSON string (`google.write_json_string`). The pages are Google's own text, separated by commas. `bad_next` is `PROVIDER_RESPONSE_INVALID`.
- Media without `--output`: exact bytes if they are valid UTF-8, else `OUTPUT_REQUIRED`. The token check is a plain search, plus `scan` when the text is valid JSON.
- Media with `--output`: before the lease, `lstat` the target. Absent is fine. A regular file needs `--overwrite`, else `OUTPUT_EXISTS`. A link, folder or other kind is `INVALID_ARGUMENT`. Then `transport.download(..., replace = Overwrite in seen)`, and `{"bytes":N}` with a newline. The file has mode 0600.
- `--dry-run`: `{"command":"files list","dryRun":true}` and a newline. The output target is not checked.

### Pages

```
pager_open(&pager, max_pages, 64 MiB)
execute builds the first URL
repeat: fetch the URL, scan, place the page in the output
        step = pager_advance(&pager, next, len(body))
        More  -> cursor = next, build its URL once
        Done  -> stop, nextPageToken null
        Limit -> stop, nextPageToken next, or null when next is empty
        Cycle -> PROVIDER_RESPONSE_INVALID
        Memory -> MEMORY
```

### Failures

`run` keeps an `Outcome{status, http, code, sign_in}`. The first enum value of `Status` is `Unset` with exit 5, so an unset outcome is never a success. Each failure is one line through `google.write_error`.

| Cause | Code | Exit | Message |
| --- | --- | --- | --- |
| Bad argument, input file or target | `INVALID_ARGUMENT` | 2 | what is wrong, without the value |
| Unknown command | `FORBIDDEN_COMMAND` | 2 | `noko gdocs has no such command. Run: noko gdocs --help` |
| Input or URL too long | `INPUT_TOO_LARGE` | 2 | |
| Target exists | `OUTPUT_EXISTS` | 2 | `The output file exists. Add --overwrite to replace it.` |
| Binary data without `--output` | `OUTPUT_REQUIRED` | 2 | `This file is not text. Add --output PATH.` |
| Token in the reply | `REDACTION_FAILURE` | 2 | |
| 403 `fileNotDownloadable` | `UNSUPPORTED_DOCUMENT` | 2 | `Google cannot download this file as it is. For a Google Doc, Sheet or Slides file use: noko gdocs files export --mime-type application/pdf` |
| 409, 412 | `STALE_REMOTE_STATE` | 3 | |
| `google.lease` failed | from `google.exit_of` | 1, 4, 5, 130 | from `google.message` |
| 401 twice | `AUTH_REQUIRED` | 4 | `google.message` with `Sign_In_Again` |
| 403 `insufficientPermissions`, `ACCESS_TOKEN_SCOPE_INSUFFICIENT` | `SCOPE_MISMATCH` | 4 | `google.message` with `Scope_Missing` |
| 403 `accessNotConfigured`, `SERVICE_DISABLED` | `API_DISABLED` | 4 | names the API to enable in the user's Google Cloud project: Google Docs, Google Sheets or Google Drive |
| other 403 | `ACCESS_DENIED` | 4 | for a media command with the export hint |
| 404 | `NOT_FOUND` | 5 | `Google found nothing with this id, or the account cannot see it.` |
| 429; 403 `rateLimitExceeded`, `userRateLimitExceeded`, `dailyLimitExceeded`, `RATE_LIMIT_EXCEEDED`; transport `Rate_Limited` | `RATE_LIMITED` | 5 | |
| any other status, 3xx and other 2xx included | `PROVIDER_ERROR` | 5 | the HTTP status number |
| bad JSON, no object, bad cursor, transport `Protocol` or `Encoding` | `PROVIDER_RESPONSE_INVALID` | 5 | |
| too long, 403 `exportSizeLimitExceeded` | `RESPONSE_LIMIT_EXCEEDED` | 5 | names `--max-bytes` for media commands |
| no answer | `TRANSPORT_FAILURE` | 5 | `Google was not reached: ` and `transport.code_text` |
| target cannot be written (transport `File`) | `OUTPUT_FAILED` | 5 | with `published`, the message says that the whole file is there but its folder was not synced |
| cancelled | `CANCELLED` | 130 | |
| memory; unsupported system | `MEMORY`; `UNSUPPORTED` | 1 | |

The 403 reasons are read with `json.get_token` from the error body (at most 64 KiB): each string that follows the key `"reason"` is compared with the closed list. When several match, the first one found counts. Bad JSON means no reason. `transport.download` returns no error body, so a 403 with `--output` is `ACCESS_DENIED` with the export hint.

### Host

`gdocs_main(args)` in this order: `cli_parse`, then help or `report_parse`; for `--dry-run` call `run` with nil; ignore SIGPIPE; read `HOME`; `approot.open_explained(home, .App, false)`; `auth.open(<App>/credentials, false)`. An absent folder or store leaves the store closed, and `google.lease` then says `Not_Signed_In`. Next SIGINT and SIGTERM call `transport.cancel`; open one client with the hosts of `registry.find("google")` and one with those of `registry.find("googledocs")`; `run`; write both builders completely. A failed write of the result is exit 5.

The store steps repeat about 20 lines of `google_main`. They are copied because the Gmail and Calendar slices change the same place now; see section 12.

## 6. Ownership and failure paths

- `Session` in `run` owns the lease and one `defer` destroys it. A renewal destroys the old lease first and publishes the new one only for `.Ok`.
- `fetch` returns the response to its caller, which destroys it. On failure it destroys it and returns an empty one.
- `scan` returns `next` to the caller. `read_pages` holds one cursor, frees it when it takes the next one, and frees the last one on every exit.
- The URL lives in one buffer of `run`, reused for every page. It is borrowed until `perform` returns. It holds no secret.
- The input file is owned by `run` until the last request.
- `out` belongs to the host. `run` clears it with `strings.builder_reset` on every failure after the first byte. Each write of a body checks count and error.
- Both clients are closed after every response is destroyed.
- No thread and no foreign callback besides the signal handler, which sets one atomic flag.

## 7. Quint and Lean

**None.** The program is one sequence with no stored state of its own. The one protocol with concurrency, renewing a token across processes, is `odin/connectors/auth/refresh.qnt`, and this slice calls it unchanged. The only decisions with numbers are three range checks and `Pager`, which the base owns; unit test 3 checks each edge. The bound of D5 is a single repeat and is checked against the server's record.

## 8. Files

| File | Change |
| --- | --- |
| `odin/connectors/googledocs/commands.odin` | new: enums, the command table, `USAGE`, `cli_parse` |
| `odin/connectors/googledocs/request.odin` | new: `build_url` |
| `odin/connectors/googledocs/reply.odin` | new: `scan`, `reason_of`, `Status`, codes, messages |
| `odin/connectors/googledocs/run.odin` | new: `Env`, session, `fetch`, `read_pages`, media, `run` |
| `odin/connectors/googledocs/file_{darwin,other}.odin` | new: `read_input`, `target_state` |
| `odin/connectors/googledocs/googledocs_test.odin` | new, `#+test` |
| `odin/connectors/registry/family_googledocs.odin` | new |
| `odin/connectors/transport/{transport,file_darwin,transport_other}.odin` | `replace` |
| `odin/connectors/google/flow.odin` | four `@(private)` removed |
| `odin/cmd/noko/googledocs_darwin.odin` | new |
| `odin/cmd/noko/main.odin` | one route after `google` |
| `odin/cmd/noko/service_serve.odin` | `"gdocs"` between `"gc"` and `"gmail"` |
| `tests/google_docs/{check,mutants}.py`, `driver/main.odin` | new |
| `mise.toml` | the task and one entry in `[tasks.test]` |
| `docs/migration/noko-connector-guide.md` | "Not there yet": Docs exists; `download` can replace |
| `ODIN-PACKAGES.md` | one paragraph after `connectors/google` |

`connectors/catalog` and `odin/operator` do not change. `noko gmail` and `noko google` have no operator entry either.

## 9. Acceptance tests

Expected values are written by hand from section 5 and the Rust sources. The Python server is the authority for what was sent.

### Unit tests, 10 procedures

1. `routes`: for each of the 26 commands the full URL as a literal, with every option set. Range `A 1!B2:C/3?x=1&y` gives `A%201%21B2%3AC%2F3%3Fx%3D1%26y`. The same commands without optional options.
2. `arguments`: both option forms, repeats, foreign options, missing and empty values, `--base-url`, a positional word, ids with `/`, `.`, `%`, a space and 1,025 bytes, range `.` and `..`, invalid UTF-8.
3. `numbers`: page size 0, 1, 1000, 1001, `+5`; pages 0, 1, 100, 101; bytes 0, 1, 67108864, 67108865 (capped), 18446744073709551615 (capped), 18446744073709551616 (refused).
4. `unknown_commands`: words that neither version has, and the refused `files replace-content` (until N37 it checked that all 31 write commands were unknown).
5. `family_matches_the_commands`: 26 ids equal `operation_id`, all `.Read`, hosts equal `HOSTS`, and the scope per product.
6. `scan_values`: an object that holds 127 nested arrays passes, 128 are refused; a top-level array; empty data; a NUL at the end; the node count of `{"a":[1,{"b":null}]}` is 5; a cursor that is absent, null, empty, a number, escaped, repeated, or only nested.
7. `scan_finds_the_token`: raw, with `\u002d`, with `\/`, as a key; one byte different is not found.
8. `reasons`: each word of section 5; both error forms of Google; a known word under another key; broken JSON.
9. `scan_without_memory`: an allocator that fails at the first and at the second allocation gives an error and no leak.
10. `messages`: exact code, exit and text for each row of the failures table.

### End-to-end cases with the driver

The driver fills `Test_Setup` with a private CA and one loopback server per host. Secrets arrive on standard input and start with `canary-`.

| Case | Expectation |
| --- | --- |
| `routes` | For all 26 commands: method, host, path, query and one bearer as in a table in Python. No other host gets a connection |
| `document` | Output equals the fixture bytes and a newline. A 200 with HTML, an array or half a body is refused, and output is empty |
| `pages` | Three pages with cursors such as `a+/=&b`. `--max-pages 2` keeps the third cursor. The first cursor comes from `--page-token`. A repeated cursor ends after two requests |
| `body` | Body bytes and content type of the three POSTs. Depth 129, 16,385 nodes, 8 MiB + 1, a link and a FIFO send nothing |
| `save` | 3 MiB of random bytes: SHA-256, mode 0600, `{"bytes":3145728}`. An existing file, a link and a folder send nothing |
| `replace` | `--overwrite` replaces the file. A cut transfer, a 404 and a file that is too long leave the old bytes and no `.part` file |
| `show` | Text with UTF-8 is exact. Random bytes give `OUTPUT_REQUIRED` and empty output |
| `sizes` | `--max-bytes 10`: 10 bytes pass, 11 do not, with and without `--output` |
| `renewed` | One 401: one POST to `/token`, then the new bearer. The same on page 2 of a list and for a download. Always 401: two requests, exit 4 |
| `due` | An expired record is renewed before the first request |
| `statuses` | Each status and reason of section 5 except 401 gives its code and exit after one request. A 307 is not followed. The text `canary-detail` from the error body is not printed |
| `echo` | A reply with the token, raw and escaped, is refused with empty output |
| `sign_in` | No record; a record with Docs only and a Drive command; a revoked record. The message names the command. No connection |
| `cancel` | SIGINT is replaced by the driver's cancel once the server has the request: exit 130 within 2 s. During a download the target is absent |
| `shipped` | The real `noko` with an isolated `HOME`: help, `files delete`, `--dry-run` for all 26 commands, exit 4 without a sign-in. `HOME` stays empty |

`shipped` never prepares a credential record, because the real command would then contact Google. Every case scans output and all files except the record for `canary-`.

### Mutation controls

Each `GDOCS_MUTANT` must fail exactly its case. A clean run comes before and after.

| Mutant | Defect | Case |
| --- | --- | --- |
| `raw_segment` | the range is not encoded | `routes` |
| `retry_twice` | two repeats after a 401 | `renewed` |
| `cursor_lost` | `nextPageToken` is null at the page limit | `pages` |
| `raw_token_only` | escaped copies of the token are not found | `echo` |
| `binary_shown` | bytes that are not UTF-8 are printed | `show` |
| `always_replace` | the target check and `replace` ignore `--overwrite` | `save` |

Only `routes` uses a range that needs encoding.

## 10. The mise task

Insert after `verify:google-auth`, and add `"verify:gdocs-read"` after `"verify:google-auth"` in `[tasks.test] depends`.

```toml
[tasks."verify:gdocs-read"]
description = "Verify noko gdocs: package boundaries, unit tests, loopback reads of Docs, Sheets and Drive over TLS, the real CLI without network, and mutation controls"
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
python -B "$deps" odin/connectors/registry --forbid odin/connectors/googledocs --forbid odin/connectors/google --forbid odin/connectors/transport --forbid vendor
python -B "$deps" odin/cmd/noko --require odin/connectors/googledocs
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in googledocs:10 registry:2; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$d/$mode/$package-fixture.XXXXXXXX")
    out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  odin build "$suite/driver" -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko -vet -vet-packages:main,connector_googledocs -o:"$mode" -out:"$d/$mode/noko"
  python -B "$suite/check.py" run "$d/$mode/driver" "$d/$mode/noko" "$d/$mode/run"
done
python -B "$suite/mutants.py" "$d/mutants"
'''
```

Cases and mutants use at most 2 workers. `mutants.py` builds only the driver, with `-o:none`.

## 11. Implementation instructions

This phase allows `odin check` and `typecheck.py` only. Write every test, but run none.

1. Read this document, `noko-connector-guide.md`, `odin/connectors/google/{google,flow,cli}.odin`, `transport/{transport,file_darwin,pager}.odin`, `odin/cmd/noko/google_darwin.odin`, `tests/google_auth/{check,mutants}.py` with its driver, and the safety `SKILL.md` and sections 2 to 6 of its `GUIDE.md`.
2. Look at the type check first. At this base `typecheck.py` fails on `odin/cmd/noko` and on every package that uses `transport`, because `vendor/odin-http-client/.raven/tls` is not prepared. If it is still missing, do not write below `vendor/`. Copy the checkout's sources to `$TMPDIR`, put a copy of the prepared `tls` folder from another checkout of the same pin into the copy, and run `odin check` there. Report both results.
3. Add `replace` to `download`, `part_create` (Darwin and stub), `Part` and `part_commit`. `part_create` accepts an existing target only for `replace` and `posix.S_ISREG` of the `fstatat` result.
4. Remove the four `@(private)` lines in `google/flow.odin`.
5. Add `family_googledocs.odin`.
6. Write `commands.odin`. One table `COMMANDS := [Operation]Command` with group, verb, id, need (`google.Need`), API name, host, path with `*`, `ids: []Option`, `required` and `optional` as `bit_set[Option]`, `fixed` and `with_drive` as strings, and `traits: bit_set[{Post, Paged, Media}]`. No other place may switch over single operations.
7. Write `request.odin`: `build_url(r: ^Request, cursor: string, buffer: []u8) -> (string, bool)` with `google.Writer`. An id goes through `put` after its check, a range through `put_encoded`. `cursor` replaces the value of `--page-token`. The first query field follows `?`, later ones `&`.
8. Write `reply.odin` with `scan` from section 5, `reason_of(body: []u8) -> Reason`, `status_of_http(status: int, body: []u8) -> Status`, and one table from `Status` to code and exit. Each message is fixed text; only the HTTP number, the API name, the account and `transport.code_text` vary.
9. Write `file_darwin.odin` and the stub. `read_input(path) -> (data: []u8, st: Status)` returns an owned slice that has exactly the length read: read into a buffer of `st_size + 1`, refuse when it fills up, then copy or shrink once. `target_state(path) -> enum {Absent, Regular, Other}` uses `lstat`; any error except `ENOENT` is `Other`.
10. Write `run.odin`. Order: input file and its checks, first URL, dry run, target, then the session. Build each `transport.Request` as one literal in the same block as its `perform` call, so that the header literal stays alive. Copy no struct that owns a response or lease.
11. In `read_pages`, write the pages into a second builder, then the head with the cursor and the pages into `out`. Check every body write for count and error.
12. Write `googledocs_darwin.odin` and the route `if len(args) >= 2 && args[1] == "gdocs" {os.exit(gdocs_main(args[2:]))}`. Add the reserved word. No name of the test setup may appear there.
13. Write the unit tests. Every `Operation` needs a row in test 1; use an `[Operation]string` literal, so that a missing row does not compile.
14. Write the driver: `driver put <config.json>` prepares a record, `driver run <config.json>` calls `cli_parse` and `run` with the arguments from the file. Its cancel starts when a named file exists. Take the thread form from the Google driver.
15. Write `check.py`: import `Server`, `reply` and `Pki` as `tests/google_auth/check.py` does, and do not change those files. The server for `www.googleapis.com` and the others answer by path. Compare the raw query string, not a parsed one.
16. Add the mutants with `when MUTANT == "..."`, then `mutants.py`.
17. Add the task and the entry in `[tasks.test]`. Update the guide and `ODIN-PACKAGES.md`.
18. Run `typecheck.py` and the safety check. Trace each test by hand. In `notes/implementation.md` list every test as NOT RUN and what needs attention first in the build phase: the URL limit of 8 KiB less 64 bytes against the request limits of the pinned client, the test count 10, the `replace` path, and `verify:connector-base` because of it.

## 12. Left open

- **Writing** Docs, Sheets and Drive: N37. It extends this package.
- **More than one `--range`** for `values batch-get`, and a `--fields` option. Rust has neither. `files list` therefore returns Google's default fields: id, name, type and kind.
- **Readable text** from a document. Rust returned Google's JSON only.
- **Retry** after 429 or 503. Rust did not retry, and its tests require that. The base can do it.
- **Workflow steps.** The Rust plugin manifest offered `noko/google-docs-read`, `noko/google-sheet-read` and `noko/google-drive-read` to workflows. No Odin workflow host calls `noko gdocs` yet.
- **One helper for the Google store.** `google_main` and `gdocs_main` open it with the same lines, and Gmail and Calendar will too. Extract one helper after those slices are merged.
- **Aborting a blocked read of the input path:** a folder on a stalled network volume can block `open`.
- **Linux and Windows:** `UNSUPPORTED`, as in the base.
- **Root help** does not list `gdocs`, as with `google` and `gmail`.

## 13. What only a real account can show

- That Google accepts each of the 26 requests, above all `fields=*`, the shared drive parameters and the encoded range.
- The real 403 bodies: the reason words come from Google's published references.
- That `www.googleapis.com` serves `alt=media` itself and does not redirect.
- Real response sizes and times. A large spreadsheet can pass 8 MiB, and that command has no option for more.
- That ids of all kinds match `[A-Za-z0-9_-]`.
- The certificate chains and DNS of the three hosts.

## 14. Gekko gaps

None. This slice has no window, drawing or native text.
