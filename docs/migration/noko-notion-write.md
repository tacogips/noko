# Noko Notion, writing

Design for slice `noko-notion-write` (audit item N39, second of two parts), base commit `b305d63`. Rust reference: `3c7ee38`, read with `git show`. The reading part is [noko-notion-read.md](noko-notion-read.md); its rules hold here unless this page says otherwise.

Status: implemented and type checked only. No test, case, mutant or proof was built or run, and nothing was tried with a real Notion account. Differences found while implementing are listed at the end of section 2.

## 1. Outcome

`noko notion` also creates, changes and removes Notion pages and blocks, uploads local files, and publishes a whole page from a list of blocks. A stored token may write only after the user allowed it at sign-in. Every failed write says whether something changed in Notion.

### User journeys

1. **Allow writing.** The user runs `noko notion auth login --allow-write` and pastes the token. `noko notion auth accounts` shows `"access":"read-write"`. An account that was stored by the reading part stays read-only.
2. **An agent publishes a report.** It runs `noko notion publishPage - < report.json` with `parentId`, `path`, `title` and `children`. Noko finds or creates the pages of `path`, creates the page, sends the blocks in as many requests as Notion's limits need, and prints the page id and address.
3. **Pictures.** `noko notion --allow-files ./out publishPage -` uploads each block's `local_file` that lies below `./out` and puts it into the page.
4. **It breaks in the middle.** Notion stops answering after the second request. Noko exits 5 and prints the page id, how many blocks arrived, `"outcome":"partial"` and `"retryable":false`. It has sent nothing twice.
5. **A small edit.** `noko notion updateBlock '{"blockId":"...","paragraph":{...}}'`, `archivePage`, `restorePage`, `deleteBlock`, `appendBlocks`, `updateMarkdown`.
6. **A read-only account.** `createPage` exits 4 before any request and names `noko notion auth login --account default --allow-write`.

## 2. Verified current gap

| Fact | Where |
| --- | --- |
| Every write name is known and refused with `CAPABILITY_DENIED` | `odin/connectors/notion/notion.odin`, `write_name`; `cli.odin`, `cli_refuse` |
| The operation table holds 16 reads, and a request is GET or a POST that only reads | `notion.odin`, `OPERATIONS`; `client.odin`, `send` (parameter `post`) |
| Login stores the scope word `read` for every token, and nothing checks it | `sign_in.odin`, `sign_in`; `notion.odin`, `READ_SCOPE` |
| `auth.Lease` has no scopes; `auth.acquire_with_summary` returns them from the record of the lease | `odin/connectors/auth/decide.odin`, `Lease`, `Summary` |
| The transport repeats a request after 429 only if it may also repeat it after a lost connection | `odin/connectors/transport/transport.odin`, `decide`, `run`: one flag `ctx.repeatable` |
| `Failure.status` keeps the status of an earlier attempt, and `fail` then answers `.Answered` | `transport.odin`, `run` (`if hf.status != 0`), `fail` |
| The registry lists the reads only | `odin/connectors/registry/family_notion.odin` |
| No code opens a user's file for upload below a chosen folder | `odin/connectors/*`; `auth/fs_darwin.odin` is for private folders only |

### What Rust did

Sources: `crates/plugins/notion/write/src/*`, `core/src/{catalog,lib}.rs`, `bins/noko-notion-writer/src/main.rs`.

| Topic | Rust at `3c7ee38` |
| --- | --- |
| Direct writes | `createPage`, `updatePage`, `archivePage`, `restorePage`, `appendBlocks`, `updateBlock`, `deleteBlock`, `updateMarkdown`, `createFileUpload`, `createAttachmentUpload`: one request, the other arguments are the body |
| In the catalog but always failing | `sendFileUpload`, `sendAttachmentUpload`, `ensurePagePath` (`mutations.rs`: "unsupported or composite operation"). `page_path.rs` holds the path rule, used by tests only |
| Composite | `uploadLocalFile`, `publishPage` |
| Limits | JSON body 500,000 bytes; file 1 byte to 20 MiB; 60 s per request; append request: 100 first-level blocks, 900 nested, 399,488 bytes of block array; rich text 2,000 UTF-16 units and 100 parts; path below the parent at most 9 titles plus the page title; title 2,000 characters |
| Repeats | None. 429 and 409 are reported as retryable only while nothing succeeded |
| Files | Below the working directory or a named folder, links resolved first, then opened without following links |

### Differences, with the reason

1. **A permission.** Rust had two programs, reader and writer. Here the stored record says whether the account may write. There is one permission for all writes: `updatePage`, `updateBlock` and `updateMarkdown` can remove content too, so a separate "delete" word would promise something it cannot hold. The registry still marks `archivePage` and `deleteBlock` as `Delete`.
2. **`in_trash` instead of `archived`** for `archivePage` and `restorePage`. To our knowledge version `2026-03-11` renamed the field, and the older versions accept `in_trash` too. Rust sent `archived` with that version. Not confirmed; section 13.
3. **A 429 is waited for**, up to 3 attempts within the 60 s of a request. Notion says with 429 that it did not carry the request out. Without this, one busy second in a long publish leaves half a page. Every other failure of a write is sent once, as in Rust.
4. **Outcomes are printed for every write.** Rust printed "provider mutation failed". Rust called everything after a first success `Unknown`; here it is `partial`, with the counts.
5. **Child lists are cut in order, not emptied.** Rust detached whole child lists: a table with 101 rows, or a table at the third level, was sent without rows, and a list of 101 items below a paragraph was sent as it is. Notion refuses all three, after the page exists. Section 6 sends the first part with the parent and the rest later.
6. **A tree that Notion cannot take is refused before the first request**, for example a table as the first block of a column. Rust found out in the middle.
7. **`publishPage` refuses `position`,** and with `pageId` also `parentId`, `title` and `path`. `uploadLocalFile` refuses `caption`. Rust accepted and ignored them. `appendBlocks` passes `position` on.
8. **Ids must be Notion ids**, as in the reading part. `archivePage`, `restorePage` and `deleteBlock` take the id only.
9. **Files need `--allow-files DIR`** for `publishPage`. It replaces `allowLocalFileAttachments`, `localFileRoots`, `--working-dir`, `--allow-read-root` and three environment variables. `uploadLocalFile` without the option reads below the working directory, as in Rust.
10. **Attachments are uploaded one after the other**, not three at once. No threads; a page rarely has many.
11. **Child ids are looked up once per parent.** Rust listed the same children again for each later part.
12. **`uploadLocalFile` prints** `contentType`, `fileUploadId`, `filename`, `sizeBytes` and Notion's answer as `upload`. The Rust command line dropped all but the answer.
13. **Input of `publishPage` is at most 4 MiB.** Rust took it as one argument, which macOS limits to 1 MiB.
14. **`sendFileUpload` and `sendAttachmentUpload` stay refused** and name `uploadLocalFile`. They never worked.
15. **`ensurePagePath` works** and has its own output.
16. **Found while implementing.** Every write command requires a known account that may write before its first file or request, also a publish with nothing to send, so that a missing, revoked, rejected, damaged or read-only account sends nothing at all. `failedUploads` and `uploadedFiles` are in order of first use in the blocks, not sorted by path. A write whose output cannot be built for lack of memory prints a fixed `MEMORY` failure with `outcome` `unknown`. A failed attachment that ends the command never leaves `outcome` `unknown`, since an upload that no page uses changes nothing of the user's. `resolve` reads through all the children sent with a parent. `Dir`, `Files` and `MAX_DIRS` are declared in `upload.odin` for both platforms.

## 3. Invariants

- **W1 Permission.** No write request leaves without a stored scope word `write` in the same record generation as the leased token. The check runs for each request.
- **W2 Refuse early.** Arguments, block shapes and nesting are checked before HOME, files or the network. Local files are read before the first request that needs them. All uploads end before a page is created.
- **W3 Never twice.** A write request is sent again only after 429, or once with a newer token after 401. Both mean that it was not carried out.
- **W4 Honest outcome.** `not_sent`: nothing left. `refused`: Notion refused, nothing changed. `unknown`: it may have changed. `partial`: an earlier request of this command succeeded. `retryable` is true only if running the same command again cannot repeat a change.
- **W5 Stop at the first failure.** After a failed request a command sends nothing more. The one exception is an attachment that fails: the page shows a text in its place, as in Rust, and `failedUploads` lists it.
- **W6 Whole content, in order.** The blocks in Notion after a successful publish are the normalized input: same order, same nesting, nothing missing or doubled.
- **W7 Request limits.** Each append has 1 to 100 first-level blocks, at most 900 nested blocks, at most 100 children per list, two levels below the first, and at most 399,488 bytes of block array.
- **W8 Files.** A file is read only if its real path lies below an allowed folder, and it is opened without following any link. It is a regular file of 1 byte to 20 MiB.
- **W9** N3, N7, N8 and N10 of the reading part hold: one host for the token, no secret in output, unchanged data, stop on a signal.

## 4. Packages and public API

No new package. `odin/connectors/notion` keeps its boundaries (`auth`, `transport`, `secret`, `core`), and only its tests import `registry`. HOME, signals and standard input stay in `odin/cmd/noko/notion_darwin.odin`.

### Change in the base (the only one)

`odin/connectors/transport/transport.odin`; `policy.odin` and `Hop.lean` do not change.

```odin
// in Request, after repeatable
repeat_refused: bool, // any method may be sent again after 429, which says that it was not carried out

// in Hop_Ctx, after repeatable
repeat_refused: bool,

// in run, after ctx.repeatable = ...
ctx.repeat_refused = r.repeat_refused

// in decide, the condition of the retry block
if (c.repeatable || (c.repeat_refused && status == 429)) && c.attempt < c.limits.attempts {

// in run, at `if ctx.retry.again {`
if ctx.retry.again {
	retry_wait = ctx.retry.wait_ms
	// Only after a 429: that attempt changed nothing, so it must not speak for the next one.
	if !ctx.repeatable {sent, failure.status = false, 0}
	break hop_loop
}
```

The last part matters. Without it, "429, then a lost connection" reports `.Answered` with status 429, and a write that may have happened would be called refused. The case `limited` covers it. Do not add a test procedure to `transport`: two gates count them.

### Files of `odin/connectors/notion`

| File | Content |
| --- | --- |
| `notion.odin` (changed) | New statuses, `Outcome`, `Fault.outcome/retryable/detail`, `WRITE_SCOPE`, messages; `write_name` keeps the two `send*` names |
| `text.odin` (changed) | `members_next`, `elements_next`; `member` uses the first |
| `client.odin` (changed) | `Ask` instead of the parameter `post`, permission check, `outcome_of` |
| `resolve.odin` (changed) | `look_for_child`, shared by `findChildPage` and paths |
| `sign_in.odin` (changed) | `write` argument, `access` in the output, `scope_held` |
| `cli.odin` (changed) | Verb `Write`, two options, failure fields, usage |
| `write.odin` (new) | Pure: table of writes, arguments to one request or a composite plan |
| `blocks.odin` (new) | Pure: normalizing, splitting, cutting and rendering blocks |
| `upload.odin` (new) | Multipart body, one upload |
| `publish.odin` (new) | Page path, publish, progress |
| `files_darwin.odin`, `files_other.odin` (new) | Reading a file below an allowed folder |
| `write_test.odin` (new) | `#+test`, 12 procedures |

```odin
// notion.odin
WRITE_SCOPE :: "read write"
MAX_PUBLISH :: 4 * 1024 * 1024
// Status gains, at the end:
//   Write_Not_Allowed, File_Refused, Files_Not_Allowed
Outcome :: enum u8 {None, Not_Sent, Refused, Unknown, Partial} // None: a read, or a refusal before the store
// Fault gains (no pointer into data, still copied freely):
//   outcome: Outcome, retryable: bool, detail: string // detail is static text about the argument
Id :: struct {n: int, text: [36]u8}
id_text :: proc(id: ^Id) -> string     // borrows id
id_set  :: proc(id: ^Id, s: string) -> bool // false unless uuid_ok

// text.odin; both take compact text, start with at^ = 1, and return borrowed text
members_next  :: proc(object: string, at: ^int) -> (name, value: string, ok: bool)
elements_next :: proc(array: string, at: ^int) -> (value: string, ok: bool)

// client.odin
@(private) Http :: enum u8 {Get, Query, Post, Patch, Delete} // Query is a POST that only reads
@(private) Ask :: struct {http: Http, path: string, body: []u8, content: string} // content "" is application/json
outcome_of   :: proc(code: transport.Code, delivery: transport.Delivery, status: int) -> Outcome
retryable_of :: proc(f: ^Fault) -> bool

// sign_in.odin
scope_held :: proc(scopes, word: string) -> bool // whole words between spaces
sign_in    :: proc(env: ^Env, account, token: string, write: bool, out: ^Sink) -> Fault

// write.odin
Write_Kind :: enum u8 {Direct, Page_Path, Upload, Publish}
Write_Operation :: struct {
	name:  string,
	kind:  Write_Kind,
	http:  Http,
	id:    string, // argument that fills the star of path, "" if none
	path:  string,
	fixed: string, // the whole body; "" when the other arguments are the body
}
WRITES: [13]Write_Operation // @(rodata), section 5
write_find  :: proc(name: string) -> (Write_Operation, bool)
Write_Plan  :: struct { // every string lives in the arena; do not copy or move
	arena:         mem.Dynamic_Arena,
	open:          bool,
	op:            Write_Operation,
	path, body:    string,   // Direct
	parent, page:  string,   // ids, "" when absent
	titles:        []string, // the path; for Publish the page title is the last one
	file:          Upload_Options,
	children:      string,   // Publish: compact array
	tree:          Tree,
}
write_open  :: proc(p: ^Write_Plan, op: Write_Operation, input: string, allocator := context.allocator) -> Fault
write_close :: proc(p: ^Write_Plan) // safe twice

// blocks.odin
MAX_LIST   :: 100
MAX_NESTED :: 900
MAX_BYTES  :: 399_488
MAX_DEPTH  :: 3
MAX_UNITS  :: 2000
Block, Job, Attachment, Tree // section 6
append_fits :: proc "contextless" (count, nested, bytes, more_nested, more_bytes: int) -> bool
cut_units   :: proc "contextless" (raw: string, limit: int) -> int
tree_build  :: proc(t: ^Tree, children: string, final: bool, allocator: mem.Allocator) -> Fault
take        :: proc(list: []Block) -> int            // blocks of the next request, at least 1
put_append  :: proc(out: ^Sink, list: []Block)       // {"children":[...]}

// upload.odin
Upload_Options :: struct {path, filename, content, kind: string} // "" when absent
safe_filename  :: proc(name: string) -> bool
upload_file    :: proc(s: ^Session, files: ^Files, o: Upload_Options, up: ^Uploaded) -> Fault

// files_*.odin
MAX_DIRS :: 8
Files :: struct {n: int, dirs: [MAX_DIRS]Dir} // the zero value is closed
files_open  :: proc(f: ^Files, dirs: []string) -> bool // closed again on failure
files_close :: proc(f: ^Files)                         // safe twice
files_read  :: proc(f: ^Files, path: string, before, after: int) -> (data: []u8, st: Status) // owned; the file is data[before:len(data)-after]

// publish.odin
run_write :: proc(s: ^Session, r: ^Request, p: ^Write_Plan, out: ^Sink) -> Fault // appends the value only

// cli.odin
// Verb gains Write. Request gains: write: bool, dirs: [MAX_DIRS]string, dirs_n: int
input_limit :: proc(r: ^Request) -> int // MAX_PUBLISH for publishPage, else MAX_INPUT
```

`Request` keeps a fixed array for the folders, so that `==` in `command_words` still compiles.

### Registry

`family_notion.odin` gets 13 rows after the 16 reads, in the order of `WRITES`. Effect `.Delete` for `archivePage` and `deleteBlock`, `.Write` for the others. Scope `insert_content` for `createPage`, `ensurePagePath`, `appendBlocks`, `createFileUpload`, `createAttachmentUpload`, `uploadLocalFile`, `publishPage`; `update_content` for the others. These name what the Notion integration must be allowed to do. Hosts do not change. Update the head comment.

## 5. Operations

Every argument not listed is refused, except for the operations whose other arguments are the body. `null` means absent for listed arguments. For `publishPage`, an empty string in `pageId`, `parentId` or `title` also means absent, as in Rust.

| Name | Request | Arguments (**needed**) |
| --- | --- | --- |
| `createPage` | `POST pages` | body |
| `updatePage` | `PATCH pages/ID` | **pageId**, body |
| `archivePage` | `PATCH pages/ID`, `{"in_trash":true}` | **pageId** |
| `restorePage` | `PATCH pages/ID`, `{"in_trash":false}` | **pageId** |
| `appendBlocks` | `PATCH blocks/ID/children` | **blockId**, body |
| `updateBlock` | `PATCH blocks/ID` | **blockId**, body |
| `deleteBlock` | `DELETE blocks/ID`, no body | **blockId** |
| `updateMarkdown` | `PATCH pages/ID/markdown` | **pageId**, body |
| `createFileUpload` | `POST file_uploads` | body |
| `createAttachmentUpload` | `POST file_uploads` | body |
| `ensurePagePath` | composite | **parentId**, **path** (1 to 10 titles) |
| `uploadLocalFile` | composite | **path**, filename, contentType, kind (`image` or `file`) |
| `publishPage` | composite | **children**; either **pageId**, or **parentId** and **title** with optional path (0 to 9 titles) |

- **Body.** The members of the argument object without the id, in the given order, copied from the compact text, so numbers keep their digits. Rust sorted them; JSON objects have no order. The body is `{}` if nothing is left, as in Rust. No key is checked: Notion knows its own fields. The id argument twice is refused with the name `input`.
- **Input size.** `input_limit`; larger gives `Invalid_Argument` `input`.
- **Titles** (path and page title): strings of 1 to 2,000 UTF-16 units, Notion's limit for one text. Rust counted characters.
- `children` is an array, and may be empty. With `pageId` and no blocks nothing is sent and the counts are 0, as in Rust.
- `filename`: `safe_filename`, 1 to 200 bytes, no `/`, `\`, `"` or ASCII control character. Default: the last part of `path`.
- `contentType`: 1 to 200 bytes of letters, digits and `!#$&^_.+-/`. Default: the image type of the first bytes, else `application/octet-stream`.
- `kind`: default `image` if the content type starts with `image/`. An image must have the type that its first bytes show.

Values in the envelope of the reading part (`data`, `errors`, `notice`, `ok`, `untrusted`):

```
direct           Notion's answer
ensurePagePath   {"createdPages":[{"id":I,"title":T}],"id":I}
uploadLocalFile  {"contentType":C,"fileUploadId":I,"filename":F,"sizeBytes":N,"upload":ANSWER}
publishPage      {"appendRequests":N,"blocks":N,"createdPages":[...],"failedUploads":[{"code":C,"error":E,"path":P}],
                  "pageId":I,"parentId":I or null,"uploadedFiles":[{"id":I,"path":P}],"url":U}
```

`blocks` counts the first-level blocks of all append requests, as in Rust. `url` is `""` for an existing page. `createdPages` is new and includes the page itself.

A failed write adds to the error object, in this order with the present fields: `code`, `httpStatus`, `incomplete`, `message`, `outcome`, `providerCode`, `providerMessage`, `retryAfterSeconds`, `retryable`. `outcome` and `retryable` appear together, for every failure after `cli_check`. `incomplete` appears only with `partial` and holds the object above, with `pageId` `null` while the page does not exist (`{"createdPages":[...]}` for `ensurePagePath`). With `partial`, `retryAfterSeconds` is left out.

| New code | Exit | Status |
| --- | --- | --- |
| `WRITE_NOT_ALLOWED` | 4 | `Write_Not_Allowed` |
| `FILE_REFUSED` | 2 | `File_Refused` |
| `FILES_NOT_ALLOWED` | 2 | `Files_Not_Allowed`, only inside `failedUploads` |

Messages:

- `Write_Not_Allowed`: `The account "A" may only read. Run: noko notion auth login --account A --allow-write`
- `File_Refused`: `The file cannot be uploaded. It must be a file of 1 byte to 20 MiB below an allowed folder. See --allow-files.`
- `Files_Not_Allowed`: `Local files are not allowed. Use --allow-files DIR.`
- `Denied`: `noko notion does not do this step alone. Use uploadLocalFile.`
- `Invalid_Argument` with `detail`: `Invalid children: DETAIL. Run: noko notion --help`
- After the message, for `Unknown`: ` The change may have been made. Look in Notion before you try again.` For `Partial`: ` Part of the work is already in Notion.`
- `Forbidden` drops ", for example reading comments" for a write (outcome not `None`).

## 6. Behaviour

### One write request, `call`

`send` takes an `Ask`. `Get` and `Query` stay as they are. For the other three:

```
attempts = 3, repeatable = false, repeat_refused = true
limits   = read_limits(MAX_BODY)
Content-Type only with a body; Delete has none
```

`call` takes the lease with `auth.acquire_with_summary`, so the token and the scopes come from one read of one
record. A generation alone does not name a record: a logout and a login reuse generation 1.

```
lease, sum, st = auth.acquire_with_summary(..., rejected)
st not Ok                                  -> the lease status
write and not scope_held(sum.scopes, "write") -> destroy the lease, Write_Not_Allowed
destroy sum
```

The 401 path takes a second lease and checks the scopes of its record the same way. `require_write` does the same
once, before a write command opens a file, and destroys both.

`outcome_of(code, delivery, status)`:

| code | delivery | status | Outcome |
| --- | --- | --- | --- |
| `None` | - | 2xx | `None` |
| `None` | - | 4xx | `Refused` |
| `None` | - | other | `Unknown` |
| other | `Not_Sent` | - | `Not_Sent` |
| other | other | 4xx | `Refused` |
| other | other | other | `Unknown` |

`call` sets `outcome` for writes only. A failure before the request (store, lease, permission, cancel) is `Not_Sent`; after a first 401 it is `Refused`. A 2xx answer that is not a JSON object, or that cannot be stored for lack of memory, is a failure with `Unknown`: the caller of `append_answer` or `parse_answer` sets it.

`retryable_of`: `Refused` with HTTP 429 or 409 or provider code `rate_limited` or `conflict_error`; `Not_Sent` with `Network`, `Timed_Out`, `Rate_Limited` or `Unavailable`; else false.

In a composite, a failed read before any change has `outcome` `None`: `run_write` turns it into `Not_Sent`. Once `Progress.changed` is set, every failure becomes `Partial`, `retryable` false, `retry_after` -1.

### Page path

`look_for_child(s, parent, title: string) -> (id: Id, found: bool, f: Fault)` is the loop of today's `find_child`; `scan_children` fills an `Id` instead of writing JSON, and `find_child` prints the result as now.

```
parent = plan.parent
for title in titles:
    if no page was created by this command yet:
        look_for_child(parent, title); found -> parent = id, next title
        // publishPage: not for the last title. The page itself is always new.
    createPage with
      {"parent":{"page_id":PARENT},"properties":{"title":{"title":[{"text":{"content":TITLE}}],"type":"title"}}}
    progress.changed = true as soon as the answer is 2xx
    the answer's id must be a Notion id, else Bad_Response
    remember id and title in createdPages; parent = id
```

Below a page that was just made nothing can exist, so the search is skipped there. `url` is the answer's `url` if it is a string, copied into the plan's arena.

### Blocks

All of `blocks.odin` works on compact text and never reads a number.

```odin
Block :: struct {
	kind:     string,  // raw text between the quotes
	head:     string,  // {OUTER,"KIND":{INNER up to the rich text list
	rich:     string,  // "rich_text":[...] or empty
	tail:     string,  // the rest of INNER; then }}  or  ,"children":[...]}}
	bare:     bool,    // INNER is empty, so no comma before "children"
	children: []Block, // slice of a finished list; its elements do not move any more
	up:       ^Block,  // lifetime: the tree's arena; nil for a root
	index:    int,     // place in up.children
	keep:     int,     // children sent together with this block
	nested:   int,     // blocks below it that are sent with it
	size:     int,     // bytes as sent
	id:       Id,      // Notion's id once known
}
Job        :: struct {parent: ^Block, list: []Block} // nil: the page
Attachment :: struct {path: string, done: bool, id: Id, fault: Fault}
Tree       :: struct {roots: []Block, jobs: [dynamic]Job, attachments: [dynamic]Attachment}
```

**Reading one block** (`tree_build`, recursive; `compact` limits JSON to 128 levels):

1. The value is an object. `type` is a string and names the kind. Without `type`, an object with exactly one member has that name as kind, and `"type":"KIND"` is added. Otherwise refuse.
2. The member named by the kind is an object, else refuse. OUTER is all other members.
3. In the body: `children` must be an array and is read recursively; `rich_text` must be an array and is normalized; `local_file` is an attachment; all other members go to INNER unchanged.
4. `type`, the kind, `children`, `rich_text` or `local_file` twice in one object: refuse.

**Rich text.** For each element that is an object with an object `text` and a string `content`: cut the raw content with `cut_units(…, 2000)` until nothing is left and write the element once per part, with only the content replaced. The offsets of the content in the element come from the borrowed slices (`uintptr` difference of `raw_data`). An empty content stays one part. Other elements are copied. More than 100 parts: the first 100 stay; each further 100 become a block of the same kind with the same other members and without children, right after it. An empty array stays empty.

**Planning memory.** The blocks cut from one input block share OUTER and INNER: `Block` holds `head` (up to the list), `rich` (its own list) and `tail`. A part is measured before it is built: with the other parts of its block, their commas and everything around the list it must fit 399,486 bytes (`part_fits`, which subtracts from what is left), else the block is refused as too large. So the copies of a large element cannot outgrow what can be sent.

`cut_units` counts UTF-16 units in raw JSON text: an escape is 1 and is never split; an escaped high surrogate followed by an escaped low one is 2 and is never split; a 4-byte character is 2; every other character is 1.

```odin
cut_units :: proc "contextless" (raw: string, limit: int) -> int {
	i, units := 0, 0
	for i < len(raw) {
		c := raw[i]
		width, unit := 1, 1
		switch {
		case c == '\\' && raw[i + 1] == 'u':
			width = 6
			v := hex4(raw[i + 2:])
			if v >= 0xd800 && v < 0xdc00 && i + 12 <= len(raw) && raw[i + 6] == '\\' && raw[i + 7] == 'u' {
				low := hex4(raw[i + 8:])
				if low >= 0xdc00 && low < 0xe000 {width, unit = 12, 2}
			}
		case c == '\\': width = 2
		case c >= 0xf0: width, unit = 4, 2
		case c >= 0xe0: width = 3
		case c >= 0xc0: width = 2
		}
		if units + unit > limit {return i}
		units += unit
		i += width
	}
	return len(raw)
}
```

**Attachments.** `local_file` is an object whose `path` is a string of at least one byte; other members of it are ignored, as in Rust. Paths are decoded with `json.parse` of the one string. Each different path is one `Attachment`, at most 1,000 in order of first use, found by linear search. INNER leaves out `local_file`, `type` and `file_upload` and gets `"type":"file_upload","file_upload":{"id":"ID"}`. With `final = false` the id is 36 zeros, so sizes are right before any upload. With `final = true` a failed attachment turns the whole block, children included, into

```
{"type":"paragraph","paragraph":{"rich_text":[{"text":{"content":"local file upload failed"},"type":"text"}]}}
```

or with the text `local file attachments are disabled`. The page never shows a path. After the walk, count `"local_file":` in the compact children text; if it is not the number of attachment blocks read, one stands where Notion has no file, and the input is refused as in Rust. The text can only occur as a member name: inside a string the quotes are escaped. A walk that skipped a duplicate or replaced block would miscount, so count while reading, before any replacement, and count `local_file` blocks inside a replaced block's children too.

**Cutting.** After all lists are finished, set `up` and `index` once. Then:

```odin
least :: proc(kind: string, count: int) -> int { // children that Notion wants at once
	switch kind {
	case "table", "column": return min(count, 1)
	case "column_list":     return min(count, 2)
	}
	return 0
}

// Decides how many children go with b. False: b cannot be sent at this place.
fit :: proc(b: ^Block, depth, room_nested, room_bytes: int) -> bool {
	b.keep, b.nested, b.size = 0, 0, len(b.head) + 2
	if b.size > room_bytes {return false}
	if depth < MAX_DEPTH && len(b.children) > 0 {
		size := b.size + len(`"children":[]`) + (b.bare ? 0 : 1)
		nested := 0
		for &c, i in b.children {
			if i == MAX_LIST || nested + 1 > room_nested {break}
			comma := i > 0 ? 1 : 0
			if !fit(&c, depth + 1, room_nested - nested - 1, room_bytes - size - comma) {break}
			size += comma + c.size
			nested += 1 + c.nested
			b.keep += 1
		}
		if b.keep > 0 {b.nested, b.size = nested, size}
	}
	return b.keep >= least(b.kind, len(b.children))
}
```

Jobs: the first is `{nil, roots}` if there are roots. For job `i` in order, copy `list := t.jobs[i].list` (the array grows), and for each block of it run `fit(&b, 1, MAX_NESTED, MAX_BYTES - 2)`. False is a refusal of the input. Then add a job `{b, b.children[b.keep:]}` for `b` and for every kept block below it that has children left. Each block is sent exactly once: with its parent, or as part of the one job of its parent. A `fit` call goes at most two levels down and a parent stops at its first child that does not fit, so each block is visited a small fixed number of times and the work is linear.

`append_fits(count, nested, bytes, more_nested, more_bytes)` is `count < 100 && nested + more_nested <= 900 && bytes + (count > 0 ? 1 : 0) + more_bytes <= 399_488`, with `bytes` starting at 2 for the brackets. `take` adds blocks while it holds. A single fitted block always fits.

`put_append` reserves the exact size first. Its text is `{"children":[` + blocks + `]}`; a block is `head`, then with `keep > 0` a comma unless `bare`, `"children":[`, the first `keep` children, `]`, then `}}`.

Refusal details for `children`: `a block must be an object with a type`; `a block has no content under its type`; `children and rich_text must be arrays`; `a name occurs twice in a block`; `local_file needs a path and stands in a file block`; `more than 1000 different files`; `a block is larger than Notion accepts` (`len(head) + 2 > MAX_BYTES - 2`); `a table or columns are nested too deeply`.

### Publish

`write_open` builds the tree with `final = false`; so every refusal happens in `cli_check`.

1. If there are attachments: with `--allow-files`, `files_open(dirs)` (a folder that cannot be opened is `Invalid_Argument` `allow-files`), then `upload_file` for each. Without it each gets `Files_Not_Allowed` and no file is touched. `Cancelled`, `Memory`, `Not_Signed_In`, `Token_Refused`, `Write_Not_Allowed`, `Store_Failed` and `Unsupported` end the command; other failures stay in `Attachment.fault`. An uploaded file that no page uses is not a change of the user's content (Notion drops it), so it does not set `Progress.changed`.
2. Build the tree again with `final = true` from `p.children`, into the same arena. The attachments keep their order. A refusal here is still before the first page change.
3. Page path and page, or the given `pageId`. The parent, every page found or made below it and the given `pageId` are kept in the index of ids before they are used. A lookup or a create that gives one of them again is `Bad_Response`: no write follows and a refused new page is not listed in `createdPages`.
4. For each job: the parent's id (`resolve`), then while blocks are left: `n = take(rest)`, render into one reused `Sink`, `PATCH blocks/PARENT/children`. On 2xx: `changed = true`, `requests += 1`, `blocks += n`. If a block of these `n`, or a kept block below one, has children left, the answer's `results` must be an array of exactly `n` objects with a Notion id and, if `type` is present, the kind of the block, and an id that the publish does not have yet; store the ids. An entry for such a block that also holds its content under the kind must hold the sent text, as in `resolve`; an entry of an id alone is enough. Otherwise the answer is only checked to be a JSON object, and the valid ids among its first `n` entries, if it has any, are kept so that no later answer can give one of them to another block.

`resolve(b)`: return if the id is known. Resolve `b.up` first (at most two steps up). Then read `blocks/UP/children?page_size=100` with a `transport.Pager` and store the ids of the `up.keep` children. The list must be exactly those: each entry has a Notion id that the publish does not have yet and a text `type` equal to the kind of our child at that place, the list is not short, and after the last one there is no further entry and `has_more` is false. An entry on the way to a later append must also hold the text sent in its `rich_text`: the decoded text runs are equal, however the reply cuts them into elements, and each other element stands at the same place; what Notion adds to an element is not looked at. So siblings of one kind that changed places are refused when their texts differ. Anything else is `Bad_Response`: somebody changed the page meanwhile, and later blocks must not go to a stranger's block. The ids of one publish are kept as their 128 bits in one index, which holds the pages above and on the path too, so no spelling of an id is taken twice. Siblings with equal text cannot be told apart. Parse each answer in an arena of its own.

So that the list is still exactly those blocks, a job resolves the kept children of its parent that have blocks left below them before it appends to that parent. A parent's children are listed once.

### Upload

1. Check the names (pure, in `write_open` for `uploadLocalFile`; for an attachment here).
2. `files_read(files, path, 1024, 64)`: one buffer with room for the multipart head before the file and the end after it, so 20 MiB are held once.
3. Content type and kind (section 5). A violation is `File_Refused` with nothing sent.
4. `POST file_uploads` with `{"content_type":C,"filename":F,"mode":"single_part"}`. The answer needs a Notion id and `status` `pending`, else `Bad_Response`.
5. `POST file_uploads/ID/send` with `Content-Type: multipart/form-data; boundary=B`; `B` is `noko` and 32 hex digits from `crypto.rand_bytes`:

```
--B\r\nContent-Disposition: form-data; name="file"; filename="F"\r\nContent-Type: C\r\n\r\n FILE \r\n--B--\r\n
```

The head is at most 40 + 60 + 200 + 20 + 200 + 10 bytes, below 1,024. Write it right-aligned in front of the file; assert the length before copying.

6. The answer has the same id (`uuid_same`) and `status` `uploaded`, else `Bad_Response`. `Uploaded` keeps the id, name, type and size, and for `uploadLocalFile` the compact answer.

For `uploadLocalFile` alone the `Progress` rule does not apply: a failure in step 5 reports its own outcome. A new command starts a new upload, so `Not_Sent` and `Refused` keep their `retryable`.

### Files on macOS

`files_open`: at most 8 folders. `posix.open(dir, {.DIRECTORY, .CLOEXEC})`, then the real path with `F_GETPATH` (as `auth/fs_darwin.odin`, `spelled`). `files_other.odin`: open fails, read is `Unsupported`.

`files_read`: refuse a path that is empty, holds a zero byte or has 1,024 bytes or more. `posix.realpath` into a 1,025-byte buffer resolves links; a relative path counts from the working directory. Take the first folder whose real path is `/`, or a prefix followed by `/`. Walk the rest from its descriptor with `openat({.DIRECTORY, .NOFOLLOW, .CLOEXEC})` for each folder and `openat({.NOFOLLOW, .CLOEXEC, .NONBLOCK})` for the file, closing each descriptor when the next one is open. `fstat`: a regular file of 1 to `MAX_FILE` bytes. Read until the end with one byte of room more than the size and with EINTR handled; the count must equal the size. Every failure is `File_Refused`, except `Memory`.

Without `--allow-files`, `uploadLocalFile` opens the one folder `.`.

### Sign-in and command

`sign_in` stores `WRITE_SCOPE` with `write`, else `READ_SCOPE`. A new login replaces the permission in both directions. The login output and each row of `accounts` gain `"access"`: `read-write`, `read`, or `""` for an unreadable record. Notion cannot be asked what a token may do, so the output says what noko allows.

```
usage:
  noko notion [--account NAME] [--allow-files DIR]... OPERATION [JSON | -]
  noko notion auth login    [--account NAME] [--allow-write]
  noko notion auth accounts
  noko notion auth logout   [--account NAME]
```

- Options stand before the operation, in any order, `--account` once. `--allow-files DIR` or `--allow-files=DIR`, 1 to 8 times, not empty, only with `uploadLocalFile` and `publishPage`; with another operation it is `USAGE`. `--allow-write` at most once, only with `login`.
- `cli_parse` sets `Verb.Write` if `write_find` knows the name, else `Read`; the unknown-name and `send*` refusals of `cli_refuse` stay.
- `USAGE` lists reads and writes in two groups and says in one line each: writing needs `--allow-write` at login; without `--allow-files` uploadLocalFile reads below the working directory and publishPage uploads nothing; `local_file` as in `{"image":{"local_file":{"path":"a.png"}}}`.
- `cli_check` opens and closes the write plan. `cli_run` opens it again.
- `write_failure` gets the fault and the `incomplete` object text (`""` if none). The object is built in `Session.partial`, an owned `Sink`. The redaction of the finished text covers it, and it covers every token the command sent (`Session.tokens`). The page address and the ids that the output keeps are cleaned when the answer arrives (`receive_page`, `quote_clean`); later requests use the ids as Notion gave them. Without memory for a clean copy the command reports a memory fault and keeps no unclean one.

`notion_darwin.odin`: the JSON buffer is `input_limit(&request) + 1`, and the client is opened for `Write` too. Nothing else changes; `main.odin` does not change.

## 7. Ownership and failure paths

- `Write_Plan` owns its arena; `write_open` closes it on every failure. The tree, its texts, the jobs and the attachments live there until `write_close`. The first tree stays in the arena after the second is built: at most twice the input, freed once.
- `Block.up` and `Job.parent` point into finished lists. Build a list in a `[dynamic]Block`, take `list[:]` when it is complete, and only then set `up`. Never append to it later.
- `jobs` grows while it is read: copy the `Job` before appending.
- `files_read` returns one owned buffer. The multipart body is a slice of it; free the buffer, not the slice, after the response is destroyed.
- `Session` owns the token copy and the `partial` sink; `session_destroy` releases both and stays safe for a zero value.
- Each response is destroyed by the procedure that called `call`, before the next request. Ids are copied into `Id` values first.
- No descriptor survives `files_close`. `files_open` closes the folders it opened when a later one fails.
- Failed appends are `Memory`. After a 2xx answer `Memory` has outcome `Unknown` or `Partial`, never success.
- A `Fault` holds fixed arrays and static text only. `detail` and `argument` never hold user text.
- One thread. Two noko processes that ensure the same path at the same time can both create it; Notion has no lock for that (section 13).

## 8. Lean and Quint

**Lean**, `odin/connectors/notion/proofs/Publish.lean`, no imports, for the arithmetic of W6 and W7:

- `fits count nested bytes n b : Bool`, the same expression as `append_fits`.
- `chunks : List B → Option (List (List B))`, greedy with `fits`, `none` if a single block does not fit. `structure B where nested : Nat; bytes : Nat`.
- `chunks_keep_everything`: the parts joined are the input.
- `chunks_within_limits`: each part is not empty, has at most 100 blocks and 900 nested, and `2 + sum of bytes + (length - 1) ≤ 399488`.
- `cut_keeps_order (k) (l : List α) : l.take k ++ l.drop k = l`.
- `guardFits used comma more room`, the same expression as `part_fits`; `guard_agrees`: applied to the parts in turn after `fixed` bytes, it admits them exactly when `fixed` plus their length joined by commas is within `room`, and then holds that length.
- `main` prints `fits COUNT NESTED BYTES N B RESULT` for count in 0, 1, 99, 100; nested in 0, 899, 900; bytes in 2, 399486, 399487, 399488; n in 0, 1; b in 0, 1: 192 rows, the last value changing fastest, result 1 or 0. `tests/notion_write/vectors/main.odin` prints the same from `append_fits`. `cases.py` computes those 192 rows itself, and both printouts must equal them byte for byte, so two tables that agree and are both wrong fail.
- The gate type-checks each of the four theorems applied to all its arguments and requires exactly their four axiom reports with standard axioms only. Private copies with a declaration left as a comment, weakened to `True` or resting on an added axiom are refused.

Start from `chunkGo` and `chunkGo_sound` in `git show 3c7ee38:formal/NokoSpec/Plugins/Productivity/NotionOps.lean`, which prove the same for the Rust splitter. No `sorry`, `admit`, `axiom`, `native_decide`, `unsafe` or `partial`. The comment states the scope: not the tree walk, not JSON, not the network.

**Quint: none.** The state of a command is one flag and a position in a fixed list of requests. The case `stops` fails every request of a publish in three ways and compares with the server's own tree, which covers that whole state space on the real code. The credential record is already modelled in `auth/refresh.qnt`.

## 9. Acceptance tests

Python is the independent authority. Expected requests and results are written by hand or computed by a separate normalizer in Python, never copied from output.

### Unit tests, 12 procedures in `write_test.odin`

1. `write_plans`: path and body for the ten direct operations. `updatePage` with `{"a":100000000000000000000,"pageId":ID,"b":[]}` gives `pages/ID` and `{"a":100000000000000000000,"b":[]}`. `deleteBlock` has no body. `createPage` with no input gives `{}`.
2. `write_refusals`: missing, wrong and doubled ids; extra arguments of `archivePage` and `deleteBlock`; `position`, `title` beside `pageId`; no title; 10 path titles for `publishPage`, 0 and 11 for `ensurePagePath` (9, 1 and 10 accepted); a title of 2,000 units accepted, 2,001 refused, 1,000 emoji accepted, 1,001 refused; `kind` `video`; `contentType` with a space; file names `a/b`, `a"b`, 201 bytes; input of 500,001 bytes, for `publishPage` 4 MiB + 1.
3. `text_cuts`: `cut_units` with limit 2 on `abc` (2), `😀x` (4 bytes), `a😀` (1), `\ud83d\ude00x` (12), `a\ud83d\ude00` (1), `\n\nx` (4), `\ud83dab` (7), `\u00e9日x` (9), the empty text (0).
4. `normalized_blocks`: 200,001 letters `x` in one text give two blocks with 100 and 1 parts, the children on the first only (the Rust case). A block with one member gets its type. A link beside the content stays in every part. An empty rich text stays. The rendered text of each block is parsed with `core:encoding/json`.
5. `refused_blocks`: one row for each detail of section 6, with the exact detail text; `local_file` in a rich text; `"local_file"` inside a text is accepted.
6. `cut_lists`: 101 paragraphs in a paragraph: keep 100, one job with 1. A table with 250 rows: 100 kept, 150 in the job, taken as 100 and 50. 10 blocks with 100 children each: `take` gives 9, then 1. A paragraph with 9 children of 100 children each: the first 8 children take 8 x 101 = 808 nested, the ninth takes 1 and 91 of its children, 900 in all. So the paragraph keeps 9, the ninth child keeps 91, and one job holds its last 9.
7. `cut_depth`: paragraph, paragraph, paragraph, paragraph: the third keeps 0 and the fourth is a job. A list with a toggle with `[p, table, p]`: the toggle keeps 1 and the job holds the table and the last paragraph. Two columns that each start with a table are refused with the nesting detail; with a paragraph before the table each column keeps 1 and the table is a job. A toggle that holds two columns with one paragraph each keeps 0, and the column list is a job.
8. `append_sizes`: for a tree of every shape the length of `put_append`'s text is 13 more than `2 + sizes + commas`, counted as section 6 says; a head that makes the block exactly 399,486 bytes passes, 399,487 is refused.
9. `outcomes`: the table of section 6, and `retryable_of` for 429, 409, 400, `rate_limited`, `Network` not sent, `Network` unknown.
10. `write_words`: parsing of both new options in every place, eight and nine folders, `--allow-files` with `page`, `--allow-write` with `logout`; `scope_held` with `read`, `read write`, `write read`, `rewrite`, `readwrite`, the empty text; `sendFileUpload` denied.
11. `multipart_text`: head and end around three bytes for a fixed boundary, byte for byte; the longest allowed names fit the 1,024 bytes.
12. `write_memory_fails`: `write_open` for `publishPage` with nested blocks, a long text and an attachment, and `cli_check` for it, with an allocator that fails from the n-th allocation on, until a run succeeds. No failed run reports success, nothing leaks.

Changed in `notion_test.odin`: `command_words` (`createPage` and `uploadLocalFile` are `Write` now; the denied rows use `sendFileUpload` and `sendAttachmentUpload`) and `catalog_matches_registry` (29 rows: 16 reads, then `WRITES` in order with effect and scope). The count stays 11, so the package has 23 tests.

### Cases with the driver

The driver of the reading part is used: `put ACCOUNT` gets an optional third word `write`, which stores `WRITE_SCOPE`. New files: `tests/notion_write/fake_notion.py` and `tests/notion_write/cases.py`, which imports `tests/notion_read/check.py` as `base` for servers, cases and results. `base.run_cases` gets two optional arguments, the list of cases and the case class. The file is not called `check.py`, because both folders are on the import path.

`fake_notion.py` is a small model of Notion behind `Server(script=...)`: pages and blocks with ids that it makes, `POST pages`, `PATCH blocks/ID/children`, `GET blocks/ID/children` with cursors and a page size it may lower, `file_uploads`. It answers 400 with a reason, and remembers it, when a request breaks a limit: a list above 100, more than 1,000 blocks, more than two levels below the first, a body above 500,000 bytes, a text above 2,000 UTF-16 units, more than 100 rich texts, a table without a row, columns without content, an unknown parent. So a wrong cut fails there and not in a comparison with our own rule.

| Case | Shows |
| --- | --- |
| `direct` | The ten direct operations: method, path, body, headers, one request; the envelope with Notion's answer |
| `permission` | A record with `read`: exit 4, `WRITE_NOT_ALLOWED`, no request, for a direct write, `publishPage` and `uploadLocalFile`; reading still works. Login with `--allow-write` stores `scopes read write`; login without it takes the permission away. A 401 while the record is replaced by a read-only one: one request |
| `outcomes` | 400, 404, 409: `refused`, only 409 `retryable`. 500, 503, 302, a closed connection, HTML with 200, an array with 200, 16 MiB + 1: `unknown`, one request. No server on the port: `not_sent`, `retryable` |
| `limited` | 429 with `Retry-After: 2`, then 200: two requests, wait 2000, success. 429 three times: three requests, `refused`, `retryable`, `retryAfterSeconds`. 3600: one request. 429, then a closed connection: two requests, `unknown`, no `httpStatus` |
| `paths` | `ensurePagePath`: all found; the last missing; the first missing (then no search below it). `createdPages` and the server's tree. An answer without an id after a page was made: `partial` |
| `publish` | New page, page below a path, existing page, no blocks: value field by field, server tree equal to the Python normalizer's tree |
| `large` | 250 first-level paragraphs, a text of 200,001 letters, blocks of 5,000 bytes that reach the byte limit first: all blocks in order, request count written by hand |
| `nesting` | Lists of 5 levels, 150 children, a table of 250 rows, a table in a list in a list, columns in a toggle, with a server page size of 40: the tree is equal; children of one parent are listed once |
| `changed_siblings` | The listing that names two kept blocks has a further entry in front, an entry without or with a wrong `type`, one id twice, one entry only, or a further page: `BAD_RESPONSE`, `partial`, no append after the first. A parent that keeps a block with a deferred child and also gets blocks later is listed before it grows: the tree is equal. Two bullets that changed places are refused before the next listing, and the same text in other segments is accepted. The id of a sibling branch's paragraph, of the page or of an ancestor, in any spelling, is refused before it is used; two appends to one parent succeed. A found or created page that is the parent or an earlier path page, and a block that is given the id of a path page, are refused. Two appended blocks that change places in an answer which shows them are refused before any tail; an id that an earlier chunk gave is refused for a later block |
| `unreadable_children` | A child list with an entry that could be the wanted page: `BAD_RESPONSE`, nothing created |
| `two_tokens` | A sign-in between two requests of a publish: neither token is printed |
| `stops` | A publish with a found and a new path page, 101 blocks and one deferred list. Count the N requests of a clean run. Then for each k: 400, 503 and a closed connection at request k. No write after the failure, no write twice (a read may be sent three times), outcome `refused`, `unknown`, `not_sent` or `partial` as W4 says, and `incomplete` equal to what the server really holds. `SIGINT` while request k has no answer: exit 130 with the same fields |
| `attachments` | Two blocks with one path and one with another: two uploads. A failing upload, a file outside, no `--allow-files`: exit 0, the text in the page, `failedUploads`, no path in any request body. Uploads come before the page. 401 during the upload: no page |
| `upload` | The multipart body byte for byte with a file of all 256 byte values; the create body; image types; a wrong `contentType` for an image; created status `uploaded`: one request; sent status `pending`; send 503: `unknown`; file name in Japanese |
| `files` | Below the working directory, below `--allow-files`, a link inside to the inside are read. `..`, an absolute path outside, a link to the outside, a folder link to the outside, a folder, a FIFO, an empty file, a file without read permission, 20 MiB + 1: `FILE_REFUSED`, no request. 20 MiB passes |
| `echo` | The token in a write's answer, in an error message and in a page address of `incomplete` is replaced |
| `shipped` | The real `noko` in an empty HOME: usage, a bad tree, `sendFileUpload` denied, `createPage` without an account exits 4 and creates no folder, `publishPage -` with 1 MiB is read |

`no_token` of the reading part runs after each case.

Changes in `tests/notion_read/check.py`: the `access` field in the expected login and accounts rows; `shipped` uses `sendFileUpload` for the denied rows.

### Mutation controls, `tests/notion_write/mutants.py`

A clean run before and after. Each defect must fail exactly the cases named here, each by the one check that tells that defect (`tests/mutation_reasons.py`). Another assertion, a timeout, a leak, a failed cleanup, a missing or extra case is not a detection. A label needs the defect's observed effect, such as the write sent twice or the outside file fully uploaded; `cases.py` runs the real cases against doubles to hold that.

The observations are:

- `rest_lost`: the page was made where it belongs, its roots were appended and accepted, nothing followed and it holds exactly the initial tree, written out by hand.
- `list_long`: the one refused request is a `PATCH` of 101 first-level blocks to the expected block.
- `partial_hidden`: the writes before the failed request were accepted, the failing request was sent, and the answer admits no change.

The Lean reader takes the axiom reports whole: a cut off or further report, text after one, an empty list or a stray comma is refused.

| `NOTION_MUTANT` | Defect | Fails |
| --- | --- | --- |
| `write_repeated` | writes set `repeatable = true` | `outcomes`, `limited`, `stops`, `upload` |
| `grant_unchecked` | the scope word is not looked at | `permission` |
| `rest_lost` | jobs after the first are not made | `changed_siblings`, `nesting`, `stops` |
| `list_long` | `append_fits` and `take` allow 101 first-level blocks | `large`, `nesting`, `stops` |
| `folder_open` | the real path is not compared with the folders | `files`, `attachments` |
| `partial_hidden` | `Progress.changed` is never set | `paths`, `stops`, `echo`, `two_tokens`, `changed_siblings` |

The failing upload in `attachments` answers 400, so that `write_repeated` does not change it. Trace each row by hand against the final cases before writing it down; if a case changes, the table changes with it. For `folder_open` use the folder of the real path itself as the walk's start.

## 10. The mise task

Add after `verify:notion-read`, and `"verify:notion-write"` right after `"verify:notion-read"` in `[tasks.test]` `depends`. In `verify:notion-read` change `notion:11` to `notion:23`.

```toml
[tasks."verify:notion-write"]
description = "Verify noko notion writes: package boundaries, Lean request limits with production vectors, unit tests, loopback writes, publishing and uploads against a model of Notion, the real command without network, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/connectors/notion --require odin/connectors/auth --require odin/connectors/transport --require odin/connectors/secret --forbid odin/connectors/google --forbid odin/connectors/gmail --forbid odin/connectors/web --forbid odin/approot --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
.raven/raven lean prove odin/connectors/notion/proofs/Publish.lean
odin build tests/notion_write/vectors $check_plain -vet -out:"$d/vectors"
python -B tests/notion_write/cases.py proofs "$d/vectors"
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in notion:23 registry:2 transport:6; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$d/$mode/$package-fixture.XXXXXXXX")
    out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  odin build tests/notion_read/driver -vet -o:"$mode" -out:"$d/$mode/driver"
  python -B tests/notion_write/cases.py run "$d/$mode/driver" "$root/$check_noko" "$d/$mode/run"
done
python -B tests/notion_write/mutants.py "$d/mutants"
'''
```

## 11. Files

| New | Changed |
| --- | --- |
| `odin/connectors/notion/{write,blocks,upload,publish,files_darwin,files_other,write_test}.odin` | `odin/connectors/notion/{notion,text,client,resolve,sign_in,cli,notion_test}.odin` |
| `odin/connectors/notion/proofs/Publish.lean` | `odin/connectors/transport/transport.odin`: two fields, three places |
| `tests/notion_write/{cases,mutants,fake_notion}.py`, `tests/notion_write/vectors/main.odin` | `odin/connectors/registry/family_notion.odin`: 13 rows |
| | `odin/cmd/noko/notion_darwin.odin`: buffer size, one condition |
| | `tests/notion_read/check.py`, `tests/notion_read/driver/main.odin` |
| | `mise.toml`, `ODIN-PACKAGES.md`, the notion row of `docs/migration/connectors.md`, one line in `noko-notion-read.md` |

## 12. Implementation instructions

Allowed now: `odin check PACKAGE -vet [-no-entry-point]` and the type check script of the brief. Do not build, test, prove or run anything. Do not touch `flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `vendor/` or other connectors.

1. Read the safety skill and guide sections 2 to 6 and 9, all of `odin/connectors/notion`, and `tests/notion_read`.
2. `transport.odin`: the change of section 4, nothing else.
3. `notion.odin`: statuses, `Outcome`, `Id`, the new `Fault` fields, exits and messages with complete switches. `fault_of` keeps `outcome` `None`. `write_name` keeps `sendAttachmentUpload` and `sendFileUpload`.
4. `text.odin`: `members_next` and `elements_next` on `string_end` and `value_end`; rewrite `member` with the first. `member_values` must stay valid.
5. `client.odin`: replace `post: bool, path, body` in `send` and `call` with `Ask` at all callers, including `sign_in` and `resolve.odin`. The mutant `read_once` stays with `Query`. Add the permission turn, `outcome_of`, `retryable_of`, and `write_repeated`, `grant_unchecked`.
6. `resolve.odin`: `look_for_child` with an `Id`; `find_child` prints as before.
7. `sign_in.odin`: argument `write`, `access`, `scope_held`.
8. `blocks.odin` in the order of section 6. `tree_build` first resets `roots` and `jobs` and, with `final = false`, `attachments`. Put `rest_lost` and `list_long` in.
9. `write.odin`: table in the order of section 5. Read arguments with `compact` and `members_next`; decode single strings with `json.parse` in the arena (`.Out_Of_Memory` is `Memory`). Do not `json.parse` the whole publish input.
10. `files_darwin.odin` (`#+build darwin`), `files_other.odin` (`#+build !darwin`), `upload.odin`.
11. `publish.odin`: `Progress {changed: bool, page: Id, url: string, created, uploaded, failed: Sink, requests, blocks: int}`, owned by `run_write`, released in one `defer`. One procedure prints the object of section 5 for both success and `incomplete`. One procedure turns any failure into the final outcome, so that no path forgets it.
12. `cli.odin`, `notion_darwin.odin`, `family_notion.odin`.
13. `odin check` the changed packages, `odin/cmd/noko` included.
14. Unit tests, tracing each by hand. Then the changes in `tests/notion_read`, the driver word, `fake_notion.py`, `cases.py`, `vectors`, `Publish.lean`, `mutants.py`.
15. `mise.toml` and the documents. In `ODIN-PACKAGES.md` replace "It never writes to Notion" with the permission rule and link this page.
16. The whole type check. Repair or explain each safety finding.
17. `implementation.md` in the notes directory: every test, case, mutant and proof as NOT RUN, differences from this design, what to look at first.

Keep each source file below 1,000 lines. Most likely to need attention in the build phase: the Lean proof, the hand-computed counts of `cut_lists`, `large` and `stops`, which cases each mutant fails, `realpath` and `F_GETPATH` spelling below `/private`, and the time of the `stops` case (three failures times every request).

## 13. Left open

- **Only a real account can show:** that `in_trash` is right for `2026-03-11`; that `position` replaced `after`; the paths and bodies of `markdown`, `file_uploads` and `send`; the limits of 100, 1,000, two levels and 500,000 bytes; that rows and columns can be appended to an existing table or column list; that the append answer lists the first-level blocks in order; which file types Notion takes, and whether `application/octet-stream` is refused for PDF files in `publishPage`; which capability each operation needs; real rate limits; how long an unused upload lives.
- **Continuing a broken publish.** The output says what arrived. A command that goes on from there would need a stored journal, and this item has no stored format.
- **Two runs that ensure the same path at once** can create a page twice.
- **Comments, databases and data sources** as own write operations. Rust had none. A row can be made with `createPage` and a data source as parent.
- **Files above 20 MiB**, upload in parts, and a content type per attachment.
- **Markdown to blocks.** `updateMarkdown` lets Notion convert; noko does not.
- **Old workflow events** and the loopback GraphQL server, as in the reading part.
- **Linux and Windows**: the base reports `Unsupported`.

## 14. Gekko gaps

None. This slice has no window, drawing or input code.
