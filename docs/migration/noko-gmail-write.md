# Noko Gmail drafts and sending

Design for slice `noko-gmail-write` (audit item N35), base commit `e0a407a`. Rust reference: `3c7ee38`, read with `git show`.

Status: implemented and type checked only (`odin check`, macOS). Nothing has been built, tested or proved: `verify:gmail-write`, its unit tests, process cases, mutation controls and `proofs/Upload.lean` are all NOT RUN, and nothing was checked against Google.

## 1. Outcome

`noko gmail` creates, changes, lists and deletes Gmail drafts of a signed-in account. It can also send mail, but only when two separate permissions are present:

1. The account was signed in with `--service gmail:sender`, and Google granted the `gmail.send` scope by name.
2. The command carries `--allow-send`.

A draft command never sends.

### User journeys

1. **Draft for review.** An agent writes `mail.json` and runs `noko gmail draft create --mail mail.json --attach report.pdf`. The user opens Drafts in Gmail, checks the mail and sends it there.
2. **Answer in the thread.** `noko gmail draft reply --message M --mail answer.json` sets subject, `In-Reply-To`, `References` and the thread from the original.
3. **Sending is not permitted yet.** `noko gmail send message --mail mail.json` exits 3 and says to add `--allow-send`. With the flag but a sign-in for drafts only, it exits 3 and names `noko google auth login --account A --service gmail:sender`. Nothing goes to Gmail in either case.
4. **The answer is lost.** The connection breaks after the mail left. The command says that the mail may have been sent and to look in Sent. It does not repeat the request.
5. **A bad mail file.** The command names the field and stops before it opens the credential store.

## 2. Verified current gap

| Fact | Where |
| --- | --- |
| `send`, `draft` and `drafts` are refused as `denied` | `odin/connectors/gmail/gmail.odin`, `FORBIDDEN` and `parse` |
| The engine package may contain no write verb. Its gate refuses `.POST`, `.PUT`, `.DELETE`, `/drafts` and `/messages/send` there | `tests/gmail/check.py`, "Source rules" |
| The host signs in for `gmail:reader` only | `odin/connectors/gmailcli/gmailcli.odin`, `NEED` and `renew` |
| `gmail:draft` and `gmail:sender` exist as sign-in roles | `odin/connectors/google/services.odin`, `gmail_draft`, `gmail_sender` |
| `google.lease` accepts wider scopes: `gmail.modify` or `mail.google.com` counts as `gmail.send` | `services.odin`, `scope_held` |
| `transport.perform` takes a body, sends a POST once, and reports `Not_Sent`, `Answered` or `Unknown` | `odin/connectors/transport/transport.odin`, `Failure`, `fail` |
| A 3xx with `redirects = 0` is an ordinary response, and `header` reads its fields | `transport.odin`, `decide`, `header` |
| There is no MIME writer | no match for `multipart/mixed` below `odin/connectors` |

The audit note names `connectors/gmail` as the package. The writes go into a new package instead, so that the read engine stays provably read-only.

**Google's scopes do not separate drafts from sending.** `gmail.compose`, which drafts need, also lets a token send. The separation is therefore noko's own check (W1, W2), not Google's.

## 3. Rust and this design

| Rust operation | Command | Request |
| --- | --- | --- |
| `drafts` | `drafts list [--first N] [--after T] [--q Q]` | GET `drafts` |
| `draft` | `draft get --id D` | GET `drafts/D` |
| `createDraft` | `draft create --mail F [--thread T] [--attach P]...` | POST `drafts` |
| `updateDraft` | `draft update --id D --mail F [--thread T] [--attach P]...` | PUT `drafts/D` |
| `deleteDraft` | `draft delete --id D` | DELETE `drafts/D` |
| `createReplyDraft` | `draft reply --message M --mail F [--attach P]...` | GET `messages/M`, POST `drafts` |
| `createForwardDraft` | `draft forward --message M --mail F [--as-attachment] [--attach P]...` | GET `messages/M`, POST `drafts` |
| `sendMessage` | `send message --mail F [--thread T] [--attach P]... --allow-send` | POST `messages/send` |
| `replyMessage` | `send reply --message M --mail F [--attach P]... --allow-send` | GET, POST `messages/send` |
| `forwardMessage` | `send forward --message M --mail F [--as-attachment] [--attach P]... --allow-send` | GET, POST `messages/send` |
| `sendDraft` | `send draft --id D --allow-send` | POST `drafts/send` |

Every command takes `--account NAME`, default `google-personal`.

**Same as Rust:** the mail fields; 25 MiB (26,214,400 bytes) for the finished message; resumable upload above 5 MiB (5,242,880 bytes); base64 bodies in lines of 76; subjects in encoded words of 45 bytes; the `Re:` and `Fwd:` rules; the reference chain; the quoted text of a forward; no automatic repetition after 429 (the Rust command sets `max_retries` to 0); an answer of 500 or more means the outcome is unknown.

**Deliberate differences:**

| Topic | Rust | Here | Why |
| --- | --- | --- | --- |
| Permission to send | A separate binary | Scope by name and `--allow-send` | One binary now holds everything |
| Unknown field in the mail | Ignored | Refused, with its name | A `bcc` or `html` would vanish silently |
| Field of the wrong type | Partly ignored | Refused | Same |
| Request file | 256 KiB | 36 MiB, or `-` for stdin | The Rust limit makes real attachments impossible |
| `--attach PATH` | None | Reads the file | Same |
| Attachment data | base64url without padding | Both alphabets, padding optional | Most tools write the other form |
| Names outside ASCII | Refused | Encoded: RFC 2047 for people, RFC 2231 for files | `"山田 <y@example.jp>"` and `請求書.pdf` are ordinary |
| Long headers | One line of any length | Folded below 998 bytes | RFC 5322 limit |
| `message/rfc822` part | base64 | `7bit` or `8bit` when the bytes allow it, else base64 | RFC 2046 forbids base64 there |
| Quoting a text in another charset | Garbled or refused | Refused, with the way out | ISO-2022-JP passes as UTF-8 and becomes unreadable |
| Finding the text to quote | Splits at the boundary anywhere; takes a text attachment too | Boundary at line start only; skips attachments | Wrong text would be quoted |
| Draft above 5 MiB | One JSON request | Resumable upload, as for sending | Google documents 5 MB for the simple form |
| Upload pieces | 256 KiB | The whole rest in one request | Each request here opens a new TLS connection |
| Lost answer in an upload | Asks once | Asks again; 16 requests in all, at most three copies of the message | The session can finish only one message |
| 401 | Fails | Renews once and repeats | Google did nothing. Same as the reads |
| `drafts` page size | Any number, no default | 1 to 100, default 25 | Same as the other lists |
| `draft` output | Whole answer, `format` chosen | Ids, labels, snippet and eight headers | Bodies are not printed by any `noko gmail` read |
| Success with an unreadable answer | `Gmail API returned invalid JSON` | Says that Gmail accepted the request | Otherwise the user sends twice |

`subject` is required for a new mail. For a reply or forward it may be present and is replaced, as in Rust. A quoted forward does not include the original's attachments, as in Rust. The help says both.

## 4. Invariants

- **W1.** A request whose path ends in `/send` leaves only if `Permit.asked` and `Permit.granted` are both true. One procedure sends every write, and it checks this again.
- **W2.** `granted` is true only if the stored scopes contain `https://www.googleapis.com/auth/gmail.send` as a word. A wider scope does not count.
- **W3.** Draft operations use only the methods and paths of section 3. None ends in `/send`.
- **W4.** One command makes at most one message or one draft change. A write is repeated only after a 401, once, with a renewed token, or within one upload session.
- **W5.** If a write may have happened, the status is `outcome_unknown`. It is never reported as an ordinary failure.
- **W6.** If Gmail answered 2xx, the output never says that nothing happened.
- **W7.** The finished message has at most 26,214,400 bytes. A larger one is refused before its buffer is allocated and before any write.
- **W8.** No header value contains a control character. No header line exceeds 998 bytes without its line end.
- **W9.** The mail file, the attachments and the flags are checked before the credential store opens.
- **W10.** The bearer goes only to `gmail.googleapis.com`. The upload address must start with exactly `https://gmail.googleapis.com/`. Neither the token nor the upload address is ever printed.
- **W11.** Nothing is stored on disk. There is no new format.

## 5. Packages and public API

```
odin/cmd/noko/gmail_darwin.odin      parses, prepares, then opens stores and clients
        |
odin/connectors/gmailcli             sign-in per role, scope check, messages
        |
odin/connectors/gmailwrite  (new)    mail, MIME, forward, upload, the one write procedure
        |
odin/connectors/gmail  (read-only)   fetch, ids, JSON helpers, Status, Reason
```

`gmailwrite` imports `gmail`, `registry`, `secret`, `transport` and `core`. It does not import `auth`, `google`, `approot` or `odin/cmd`.

### Changes to existing packages

- `gmail/project.odin`: remove `@(private)` from `parse_object`, `string_field`, `optional_string`. `gmail/routes.odin`: the same for `int_field`, `next_token`, `write_next`, `write_count_pair`. `gmail/gmail.odin`: the same for `valid_text`, `parse_first`. Nothing else changes in `gmail`; `FORBIDDEN` stays.
- `google/services.odin`: remove `@(private)` from `has_scope`. No other change in the connector base.

### `odin/connectors/gmailwrite` (package `connector_gmailwrite`)

Files without a build tag are pure.

```odin
MUTANT          :: #config(GMAIL_WRITE_MUTANT, "")
SEND_SCOPE      :: "https://www.googleapis.com/auth/gmail.send"
MAX_MESSAGE     :: 25 * 1024 * 1024
MAX_JSON_MIME   :: 5 * 1024 * 1024   // more goes through an upload
MAX_MAIL_FILE   :: 36 * 1024 * 1024
MAX_RAW_ANSWER  :: 32 * 1024 * 1024  // Rust's response limit
MAX_ANSWER      :: 1 << 20
MAX_HEADERS     :: 256 * 1024        // answer of the reply read
MAX_LINE        :: 900               // one unfolded piece of a header
MAX_RECIPIENTS  :: 500               // to and cc together, Gmail's own limit
MAX_ATTACHMENTS :: 100               // file and JSON together
MAX_ATTACH_ARGS :: 20

// request.odin
Operation :: enum u8 {None, Drafts_List, Draft_Get, Draft_Create, Draft_Update, Draft_Delete,
                      Draft_Reply, Draft_Forward, Send_Message, Send_Reply, Send_Forward, Send_Draft}
Request :: struct {              // strings borrow from the arguments
	op: Operation,
	account, id, message, thread, mail, q, after: string,
	attach: [MAX_ATTACH_ARGS]string, attach_n: int,
	first: int, has_q, as_attachment, allow_send: bool,
}
names :: proc(args: []string) -> bool                       // args[0] is draft, drafts or send
parse :: proc(args: []string, default_account: string) -> (Request, gmail.Status)
sends :: proc(op: Operation) -> bool                        // the four Send_ values
operation_id :: proc(op: Operation) -> string               // the id in the registry row

// problem.odin
Problem :: enum u8 {None, No_Permission, Mail_File, Mail_Json, Mail_Field, Attachment_File, Attachment_Name,
                    Attachment_Type, Too_Large, Original_Id, Original_Text, Original_Raw, Accepted_Unread, Memory}
Trouble :: struct {problem: Problem, detail: string}        // detail: a field name or a borrowed path

// mail.odin
Attachment :: struct {name, content_type: string, bytes: []u8}
Mail :: struct {from: string, to, cc: []string, subject, text: string, attachments: []Attachment,
                in_reply_to: string, references: []string}  // in_reply_to "" when absent
mail_parse :: proc(data: []u8, needs_subject: bool, a: mem.Allocator) -> (Mail, Trouble)
decode_base64 :: proc(s: string, spaces: bool, a: mem.Allocator) -> (data: []u8, ok: bool)

// mime.odin
mime_build :: proc(m: ^Mail, boundary: string, a: mem.Allocator) -> (data: []u8, t: Trouble)
payload_build :: proc(mime: []u8, thread: string, draft: bool, a: mem.Allocator) -> (data: []u8, t: Trouble)
reply_apply :: proc(m: ^Mail, subject, message_id, references: string, a: mem.Allocator) -> Trouble

// forward.odin
forward_apply :: proc(m: ^Mail, raw: []u8, as_attachment: bool, a: mem.Allocator) -> Trouble

// upload.odin: section 6.5
Upload :: struct {total, offset, requests: int, asking, unsure: bool}
Upload_Kind :: enum u8 {Done, Incomplete, Refused, Lost, Unsent}
Upload_Event :: struct {kind: Upload_Kind, have: int}
Upload_Step :: enum u8 {Send, Ask, Accepted, Refused, Unknown}
MAX_UPLOAD_REQUESTS :: 16
upload_next :: proc "contextless" (u: Upload, e: Upload_Event) -> (Upload, Upload_Step)

// answer.odin
Outcome :: enum u8 {Refused, Accepted, Unknown}
outcome_of :: proc(code: transport.Code, status: int, d: transport.Delivery) -> Outcome
project_drafts :: proc(body: []u8, max_items: int, out: ^strings.Builder) -> gmail.Status
project_draft  :: proc(body: []u8, want_id: string, out: ^strings.Builder) -> gmail.Status
project_change :: proc(body: []u8, draft: bool, out: ^strings.Builder) -> gmail.Status

// run_darwin.odin
Permit   :: struct {asked, granted: bool}
Prepared :: struct {req: Request, mail: Mail, arena: virtual.Arena, open: bool} // do not move it
Result   :: struct {st: gmail.Status, unknown: bool, trouble: Trouble}
prepare  :: proc(req: Request, p: ^Prepared) -> (gmail.Status, Trouble)
prepared_destroy :: proc(p: ^Prepared)
execute  :: proc(env: ^gmail.Env, p: ^Prepared, permit: Permit, out: ^strings.Builder) -> Result
```

### `odin/connectors/gmailcli`

```odin
// gmailcli.odin
Session :: struct { /* existing */ need: google.Need, send_scope: bool }  // need: NEED for the reads
is_help :: proc(args: []string) -> bool    // also "draft --help", "drafts --help", "send --help"

// write.odin, new
write_need :: proc(op: gmailwrite.Operation) -> google.Need  // Draft; Sender for the four sends
write_refused :: proc(req: gmailwrite.Request, st: gmail.Status, t: gmailwrite.Trouble, out, err: ^strings.Builder) -> int
run_write :: proc(h: ^Host, p: ^gmailwrite.Prepared, out, err: ^strings.Builder) -> int

// write_messages.odin, new
explain_write :: proc(b: ^strings.Builder, r: gmailwrite.Result, signin: google.Status, req: gmailwrite.Request, http: int, reason: gmail.Reason)
```

### Registration

`odin/connectors/registry/family_gmail_write.odin`: id `gmail-write`, title `Gmail drafts and sending`, host and credential fields as in `family_gmail.odin`. The credentials stay under the service `google`.

| Ids | Effect | Scope |
| --- | --- | --- |
| `drafts_list`, `draft_get` | `.Read` | `gmail.readonly` |
| `draft_create`, `draft_update`, `draft_reply`, `draft_forward` | `.Write` | `gmail.compose` |
| `draft_delete` | `.Delete` | `gmail.compose` |
| `send_message`, `send_reply`, `send_forward`, `send_draft` | `.Send` | `gmail.send` |

`family_gmail.odin` keeps its 11 rows; `registry_test.odin` counts them.

## 6. Behaviour

### 6.1 Arguments

- One word pair, then flags in any order. A flag given twice is `invalid`, except `--attach`. An unknown flag is `invalid`. `--as-attachment` and `--allow-send` take no value.
- Each operation accepts exactly the flags of section 3. All shown without brackets are required, except `--allow-send`, whose absence is `denied` (6.2). `--allow-send` with a draft command is `invalid`.
- `--id`, `--message`, `--thread`: `gmail.valid_id`. The id `send` is `invalid`, so no draft path can end in `/send`.
- `--first`, `--after`, `--q`: `gmail.parse_first` and `gmail.valid_text`. `first` is 25 when absent.
- `--mail`, `--attach`: 1 to 1,023 bytes, valid UTF-8, no control byte.
- The first word alone, or with an unknown second word, is `missing`, exit 2.
- The account must pass `auth.valid_name`. The shim's caller in `gmailcli` checks it, because `gmailwrite` may not import `auth`.

### 6.2 Preparing, before any sign-in

`prepare` does this in order:

1. If `sends(op)` and not `allow_send`: `.Denied`, `No_Permission`.
2. For operations with a mail, read the mail file: `open` with `O_RDONLY|O_CLOEXEC|O_NONBLOCK`, `fstat`, require a regular file, read at most `MAX_MAIL_FILE + 1` bytes, handle `EINTR` and short reads. `-` reads descriptor 0 with the same limit and without the file check. A failure is `.Invalid`, `Mail_File`, detail = the path.
3. `mail_parse`.
4. Read each `--attach` file the same way, with the limit `MAX_MESSAGE`. The sum of all attachment bytes and the text may not exceed `MAX_MESSAGE`; stop reading at the first excess. The name is the part after the last `/`. The type comes from the ending, without regard to case: `pdf`, `txt`, `csv`, `html`, `json`, `png`, `jpg`, `jpeg`, `gif`, `zip`, `ics`, `docx`, `xlsx`, `pptx`; anything else is `application/octet-stream`.
5. Build the message once with a boundary of the right length and discard it, as Rust does before it fetches an original. For a reply or forward, use the subject `""` here.

All bytes live in `Prepared.arena`, a growing virtual arena.

### 6.3 The mail file

A JSON object, read with `gmail.parse_object`, which refuses duplicate keys. Allowed keys:

| Key | Rule |
| --- | --- |
| `from` | Required. An address, see below |
| `to` | Required, 1 or more addresses |
| `cc` | Optional list of addresses |
| `subject` | Required for a new mail. Valid UTF-8, no control character |
| `text` | Required, valid UTF-8. May be empty |
| `attachments` | Optional list of `{filename, contentType, data}`, all required, no other key |
| `inReplyTo` | Optional, 1 to 900 bytes of 0x21 to 0x7e |
| `references` | Optional list of the same |

Any other key gives `Mail_Field` with the key as detail. The detail of a bad value is its key.

- **Control character** means U+0000 to U+001F and U+007F to U+009F, as in Rust.
- **Address, all ASCII:** 1 to 900 bytes, no control character. It is written as it is, as in Rust.
- **Address with other characters:** `NAME <ADDR>`, with one `<`, `>` as the last byte, `ADDR` of 3 to 254 bytes of 0x21 to 0x7e with exactly one `@`, and `NAME` not empty after removing outer spaces and one pair of quotes. It is written as encoded words, a space and `<ADDR>`.
- **File name:** 1 to 255 bytes, valid UTF-8, no control character, no `/`.
- **Content type:** 3 to 255 bytes of 0x20 to 0x7e. It starts with `token/token` (RFC 2045), followed by the end or `;`. `multipart/` is refused, without regard to case.

### 6.4 Building the message

`mime_build` runs one private `emit` twice over a small `Writer {buf: []u8, n: int}`. With `buf == nil` it only counts. The second run fills a buffer of exactly that size. This gives W7 and makes a silent loss through a failed `append` impossible. In the counting run base64 is computed, not encoded: `c = (n + 2) / 3 * 4`, plus `2 * ((c + 75) / 76)`. After the second run `n` must equal the size, else `.Memory`.

Order of the output, each line with CRLF:

```
From: ...
To: ...
Cc: ...                    only if present
Subject: ...
In-Reply-To: ...           only if present
References: ...            only if present
MIME-Version: 1.0
```

Without attachments follow `Content-Type: text/plain; charset=UTF-8`, `Content-Transfer-Encoding: base64`, an empty line and the text. With attachments the layout is that of Rust: `multipart/mixed; boundary="B"`, the text part, one part per attachment, `--B--`. `B` is `noko-` and 32 lower-case hexadecimal digits from `crypto.rand_bytes`; the caller passes it in.

- **Lists:** `To` and `Cc` are joined with `", "` while the line stays within 900 bytes, else with `",\r\n "`. `References` uses `" "` or `"\r\n "` in the same way.
- **Subject:** ASCII up to 900 bytes is written as it is, so that encoded words of a forwarded subject survive. Longer ASCII is folded before a space; a piece above 900 bytes without a space is `Mail_Field`, `subject`. Other text becomes words of at most 45 source bytes, cut at a character, joined with `"\r\n "`.
- **File name:** if every byte is 0x20 to 0x7e and none is `"` or `\`, `filename="NAME"`. Otherwise `filename="FALLBACK"` and `filename*=UTF-8''PERCENT`. The fallback has `_` for each other character. `PERCENT` encodes every byte except `A-Z a-z 0-9 - . _ ~`. `filename*` always starts on a folded line (`;\r\n filename*=`). 255 bytes give at most 765, so both lines stay within the limit.
- **`message/rfc822`** (type without parameters, without regard to case): if every line ends with CRLF or is the last one, no CR or LF stands alone, no NUL exists and no line exceeds 998 bytes, the bytes are written as they are with `7bit`, or `8bit` if a byte is above 0x7f. CRLF follows. Otherwise base64.

`payload_build` writes `{"raw":"...","threadId":"T"}`, or for a draft `{"message":{...}}`. `raw` is base64url without padding. It uses the same two runs.

### 6.5 Sending a write

`execute` first reads the original if needed, applies it, builds the message, and calls one of these.

**`mutate`** is the only procedure that performs a write:

```odin
@(private)
Verb :: enum u8 {Post, Put, Delete}
@(private)
Call :: struct {verb: Verb, url: string, body: []u8, headers: []Field, sending: bool} // url is complete
@(private)
mutate :: proc(env: ^gmail.Env, permit: Permit, c: Call) -> (resp: transport.Response, o: Outcome, st: gmail.Status, unsent: bool)
```

1. If `c.sending`, or the part of `c.url` before `?` ends in `/send`, and the permit is not complete: `.Refused`, `.Denied`. No request. Because an upload session address also ends in `/send`, each piece is checked too.
2. For at most two attempts: `env.renew(env, attempt == 1)`, then `transport.perform` with `attempts = 1`, `redirects = 0`, `env.cancel`, `env.bearer`, `body = MAX_ANSWER`, `error_body = gmail.MAX_ERROR_BODY`. Repeat only if the answer is 401 and this was the first attempt.
3. Set `env.http` and, for an answer of 400 or more, `env.reason = gmail.reason_of_body(...)`.

`transport` does not re-export the client's method and field types, and a connector may not import the client. Set `r.method = .POST` and so on from a private `Verb`. For the headers use this alias, which was type checked:

```odin
@(private)
Field :: intrinsics.type_elem_type(type_of(transport.Request{}.headers)) // import "base:intrinsics"
```

`head` and `total` are both 60 s plus 1 s for each started 64 KiB of the body. The head limit covers the upload of the body. `connect` is 30 s and `idle` 30 s.

`outcome_of` decides:

| Case | Outcome |
| --- | --- |
| Delivery `Not_Sent` | `Refused` |
| Delivery `Unknown` | `Unknown` |
| Answered with 200 to 299, also when reading the body failed | `Accepted` |
| Answered with 500 or more | `Unknown` |
| Any other answer | `Refused` |

The status of a refusal: `Cancelled`, `Timeout` or `Transport` when nothing was sent; `Auth` for 401 and for 403 without reason `Rate`; `Http` otherwise.

**Upload**, for a message above `MAX_JSON_MIME`:

1. `POST` (or `PUT` for an update) to `/upload/gmail/v1/users/me/messages/send`, `.../drafts` or `.../drafts/D`, each with `?uploadType=resumable`. Body: the payload without `raw`, so `{}`, `{"threadId":"T"}`, or `{"message":{"threadId":"T"}}`. Headers: `Content-Type: application/json; charset=UTF-8`, `X-Upload-Content-Type: message/rfc822`, `X-Upload-Content-Length: N`.
2. This opens a session and sends no mail. If its outcome is `Unknown` or its answer has no usable `Location`, the result is a refusal with `Transport` or `Bad_Response`, not an unknown outcome.
3. Exactly one `Location` is accepted. It must start with `https://gmail.googleapis.com/`, have at most 4,096 bytes of 0x21 to 0x7e and no `#`. Copy it before the response is destroyed. The copy is a `secret.Secret`, so that it is zeroed when released.
4. Run the machine below, starting with `{total = N, requests = 1}` and the step `Send`.

`Send` is a `PUT` of `mime[offset:]` with `Content-Type: message/rfc822` and `Content-Range: bytes OFFSET-(N-1)/N`. `Ask` waits one second, in slices of 50 ms that check the cancel flag, then sends an empty `PUT` with `Content-Range: bytes */N`.

| Answer | Event |
| --- | --- |
| 200 to 299 | `Done` |
| 308 that was not read to its end | `Lost` |
| 308 with two `Range` fields | `Lost` |
| 308 without `Range` | `Incomplete`, 0 |
| 308 with `Range: bytes=0-K` | `Incomplete`, K + 1 |
| 308 with another `Range` | `Lost` |
| Delivery `Unknown`, or 500 or more | `Lost` |
| Delivery `Not_Sent` | `Unsent` |
| Anything else | `Refused` |

```
upload_next(u, e):
  again = u.requests < 16
  stop  = Unknown if u.unsure else Refused
  Done        -> Accepted
  Refused     -> stop
  Incomplete  -> Unknown if have < offset or have >= total
                 stalls = stalls + 1 if have = offset else 0
                 offset = have, asking = false; stop if not again or stalls = 3; requests + 1, Send
  Lost        -> unsure = true, asking = true; Unknown if not again; requests + 1, Ask
  Unsent      -> stop if not again; requests + 1, Ask if asking else Send
```

`unsure` is never cleared. If the user cancels, stop at once: `Unknown` if `unsure` is set or the last delivery was `Unknown`, else `Cancelled`. A `Refused` that comes from the request or stall limit has the status `Transport`.

`budget_admit` bounds what is dispatched: 16 requests in all, the opening one, every piece, every question and every repeat after a 401 included (OAuth requests are not counted), and 3 · N bytes of the message. `mutate` charges it before each dispatch. With the budget spent nothing is waited for, renewed or sent: the result is that of the last answer, unknown if `unsure` is set.

### 6.6 Reading the original

Both reads use `gmail.fetch`, so renewal, 401, limits and reasons are those of the reads.

- **Reply:** `messages/M?format=metadata&metadataHeaders=Message-ID&metadataHeaders=References&metadataHeaders=Subject&fields=` and the encoded mask `threadId,payload(headers)`. The first header with the name counts, without regard to case. `threadId` must be a valid id.
- `reply_apply`: `Message-ID` must have 1 to 900 bytes of 0x21 to 0x7e after trimming, else `Original_Id`. `References` is split at white space, and entries that break the same rule are dropped. The id is appended unless it is already the last entry. In the subject each control character becomes a space. `Re: ` is added unless the subject starts with `re:` without regard to case.
- **Forward:** `messages/M?format=raw&fields=raw`, limit `MAX_RAW_ANSWER`. `raw` is decoded with `decode_base64(raw, false)`.
- `forward_apply` splits the original at the first empty line (`\r\n\r\n`, else `\n\n`). `Fwd: ` is added unless the subject starts with `fwd:`.
  - **Attachment:** name `forwarded.eml`, type `message/rfc822`, the raw bytes.
  - **Quoted:** the text of the mail, then `\n\n---------- Forwarded message ----------\n`, the lines `From: `, `Date: ` and `Subject: `, an empty line, and each line of the original's text after `> `.
- **Header values** are unfolded with one space. In the three quoted lines, encoded words in UTF-8 or US-ASCII are decoded (`B` and `Q`); white space between two decoded words is dropped. A word in another charset or with an error stays as it is.
- **Text part:** depth-first, at most 16 levels and 200 parts. A `multipart/*` needs a boundary of 1 to 70 bytes. A delimiter is a line that starts with `--BOUNDARY` and holds only spaces or tabs after it, or after a further `--`. A part counts if it is `text/plain` or has no type, is not `Content-Disposition: attachment`, and its charset is absent, `utf-8` or `us-ascii`. Encodings: none, `7bit`, `8bit`, `binary`, `base64`, `quoted-printable`. The result must be valid UTF-8. No part found gives `Original_Text`.

### 6.7 Output

stdout is one JSON line. Fields that Gmail left out are left out.

| Command | `data` |
| --- | --- |
| `drafts list` | `{"drafts":[{"id","message":{"id","threadId"}}],"nextPageToken","resultSizeEstimate"}` |
| `draft get` | `{"id","message":{"id","threadId","labelIds","snippet","payload":{"headers":[{"name","value"}]}}}` |
| `draft create`, `update`, `reply`, `forward` | `{"id","message":{"id","threadId","labelIds"}}` |
| `draft delete` | `null` |
| all four sends | `{"id","threadId","labelIds"}` |

- Masks: `drafts(id,message(id,threadId)),nextPageToken,resultSizeEstimate` and, with `format=metadata`, `id,message(id,threadId,labelIds,snippet,payload(headers))`. Writes carry no mask.
- `draft get` prints the headers From, To, Cc, Bcc, Subject, Date, In-Reply-To and References, in the order Gmail sent them.
- `id` is required everywhere and must be valid; a label is a valid id. A `draft update` is accepted only with a receipt for the draft it named. If a write was accepted and its answer does not fit, the status is `bad_response` with `Accepted_Unread`.
- An unknown outcome prints `{"ok":false,"status":"outcome_unknown"}`, exit 5. All other statuses and exit codes are those of the reads.

stderr has one line that starts with `noko gmail: `. Refusals of the parser print none, as today.

| Case | Text |
| --- | --- |
| Sign-in status | `google.message` with `write_need(op)`. A missing literal `gmail.send` is `Scope_Missing` |
| `No_Permission` | `Sending needs your permission. Add --allow-send, or make a draft with: noko gmail draft create.` |
| Unknown, sending | `The answer of Gmail was lost, so the mail may have been sent. Look in Sent before you try again.` |
| Unknown, draft | `The answer of Gmail was lost, so the draft may have been changed. Look in Drafts before you try again.` |
| `Accepted_Unread` | `Gmail accepted the request, but its answer could not be read. Do not repeat it.` |
| `Mail_File`, `Attachment_File` | `PATH could not be read.` |
| `Mail_Json` | `The mail file is not one JSON object.` |
| `Mail_Field` | `The mail field FIELD is missing, unknown or not usable.` |
| `Attachment_Name`, `Attachment_Type` | `The attachment name (or type) VALUE is not usable.` |
| `Too_Large` | `The mail is larger than 25 MiB.` |
| `Original_Id` | `The message has no usable Message-ID, so it cannot be answered in its thread.` |
| `Original_Text` | `The message has no plain text that can be quoted. Use --as-attachment.` |
| `Original_Raw` | `The original message could not be read.` |
| `Rate` | `Gmail limits the requests right now. Nothing was changed. Try again later.` |
| `Scope`, `Api_Disabled`, 401 twice | The texts of `explain`, with the role of the operation and `does not allow this` |

`PATH`, `FIELD` and `VALUE` are written with `gmail.write_json_string`.

## 7. Ownership and failure paths

| Object | Owner | Released |
| --- | --- | --- |
| Mail, file bytes, attachments | `Prepared.arena` | `prepared_destroy` in the shim, after `run_write` |
| Changed subject, references, quoted text, the original | The same arena | Same |
| Boundary | An array in `execute` | End of `execute` |
| Message and payload | `execute`, `context.allocator` | `defer delete`. The message is released right after the payload is built |
| Upload address | `execute`, `context.allocator` | `defer delete` |
| Response | The caller of `mutate` | `transport.response_destroy` on every path |
| Lease | `Session` in `run_write` | Each renewal and the end of `run_write` |
| `env.bearer` | Borrowed from the lease | Never freed by `gmailwrite`; read again in each attempt |

- `Prepared` is filled in place and not moved: the arena's allocator points into it.
- Each `make`, `clone`, `append` and `new` is checked. Memory failure before a write is `.Storage`, `Memory`. After an accepted write it is `Accepted_Unread`.
- The output buffer is built only after the outcome is known. A failed projection cannot change the outcome.
- `context.temp_allocator` holds targets and parsed answers. Nothing resets it during a run.
- There is no new thread. The signal handler stays as it is.

The largest mail needs its input file, the decoded attachments, the message and possibly the payload in memory at once, a little over 100 MiB. This is one short command.

## 8. Shim

`gmail_main` in this order:

1. `is_help`.
2. `writing := gmailwrite.names(args)`. If true: `gmailcli.write_request_of(args)`, then `gmailwrite.prepare`. A failure goes through `write_refused` and ends the command. This is before the signal handlers, so Ctrl-C ends a wait on stdin.
3. The existing setup. `offline` is false for writes.
4. `run_write` or `run`, then `print`.

`write_request_of :: proc(args: []string) -> (gmailwrite.Request, gmail.Status)` lives in `gmailcli/write.odin`. It passes `google.DEFAULT_ACCOUNT` and checks `auth.valid_name`.

`main.odin` does not change. `renew` changes in two places. It uses `s.need` instead of `NEED`. When `s.send_scope` is set and a new lease is needed, it first calls `auth.inspect` on the open store:

- `.Ok`: continue only if `google.has_scope(summary.scopes, gmailwrite.SEND_SCOPE)`, else `Scope_Missing`. Destroy the summary on both paths.
- `.Absent`, or a store that is not open: `Not_Signed_In`.
- Anything else: `Store_Failed`.

No path reaches `google.lease` without the check. `run_write` sets `Permit{asked = req.allow_send, granted = true}` only after this first renewal succeeded with `send_scope` set.

## 9. Files

| File | Change |
| --- | --- |
| `odin/connectors/gmailwrite/{request,problem,mail,mime,forward,upload,answer}.odin`, `run_darwin.odin` | New |
| `odin/connectors/gmailwrite/{request,mail,mime,forward,upload,answer}_test.odin` | New |
| `odin/connectors/gmailwrite/proofs/Upload.lean` | New |
| `odin/connectors/gmailcli/{write,write_messages}.odin`, `write_test.odin` | New |
| `odin/connectors/gmailcli/gmailcli.odin` | `Session`, `renew`, `is_help`, `USAGE` |
| `odin/connectors/registry/family_gmail_write.odin` | New |
| `odin/connectors/gmail/{gmail,project,routes}.odin`, `odin/connectors/google/services.odin` | Remove `@(private)` from the names in section 5 |
| `odin/cmd/noko/gmail_darwin.odin` | Section 8 |
| `tests/gmail/cli_check.py` | Three rows, section 11 |
| `tests/gmail_read/driver/main.odin`, `tests/gmail_read/check.py` | An operation `write`; only `put` reads standard input; `run_cases` takes `cases` and `make` |
| `tests/connector_base/server.py` | A reply can be `unframed`: the client refuses a 204 that has a `Content-Length` |
| `tests/gmail_write/{check,mutants}.py`, `tests/gmail_write/vectors/main.odin` | New |
| `mise.toml` | The new task, one name in `[tasks.test]`, `gmailcli:3` becomes `gmailcli:7` in `verify:gmail-read` |
| `docs/migration/noko-connector-guide.md` | "Not there yet": one sentence |

Not touched: `main.odin`, `odin/operator`, `connectors/catalog`, `connectors/{transport,auth,secret}`, `flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `vendor`.

## 10. Lean

The upload machine decides whether the user is told "not sent" or "may have been sent", with arithmetic on offsets that Gmail supplies. It gets a proof. Nothing else does: the rest is one request with a table, which the tests cover in full. There is no Quint model, because one process runs the steps in order and nothing is shared or stored.

`proofs/Upload.lean` defines `State`, `Event`, `Step` and `next` exactly as in 6.5, with natural numbers, and proves:

| Theorem | Statement |
| --- | --- |
| `unsure_latched` | `s.unsure = true → (next s e).1.unsure = true` |
| `lost_is_unsure` | `(next s (.lost)).1.unsure = true` |
| `refused_is_certain` | `(next s e).2 = .refused → s.unsure = false ∧ (next s e).1.unsure = false` |
| `offset_grows` | `s.offset ≤ (next s e).1.offset` |
| `offset_inside` | `s.offset < s.total → (next s e).1.offset < s.total` |
| `requests_bounded` | `(next s e).2 = .send ∨ (next s e).2 = .ask → (next s e).1.requests = s.requests + 1 ∧ (next s e).1.requests ≤ 16` |
| `run_refused_certain` | By induction over a list of events from `unsure = false`: a run that ends in `refused` contains no `lost` |

`total` never changes, so the state after a step keeps `s.total`; state it as `total_fixed`. The step theorems follow from `cases e`, `simp only [next]`, `split` and `omega`. The proof uses no `sorry`, `admit`, `axiom`, `native_decide`, `partial` or `unsafe`.

`main` prints one line per row for `total = 3`, offset 0 to 2, asking and unsure 0 and 1, requests 1, 15 and 16, and nine events (`done`, `incomplete 0` to `incomplete 4`, `refused`, `lost`, `unsent`), nested in this order. That is 3 · 2 · 2 · 3 · 9 = 324 rows: `OFFSET ASKING UNSURE REQUESTS EVENT HAVE -> OFFSET ASKING UNSURE REQUESTS STEP`. `HAVE` is 0 for events without one. 16 rows of the stall rule and 12 of `budget_admit` follow, 352 in all. `vectors/main.odin` prints the same from the Odin code, and the gate compares the bytes.

## 11. Acceptance tests

Expected values below were computed by hand or with Python, not with the code under test.

### Unit tests, `gmailwrite`: exactly 31

| File | Tests and expectations |
| --- | --- |
| `request_test` (4) | `routes_take_their_own_flags`: one full command line per operation and one wrong flag for each. `repeats_and_bad_ids_are_refused`: every flag twice; ids `""`, `a/b`, `..`, `a?b`, `a#b`, `a%b`, `send`; 21 `--attach`. `only_four_operations_send`. `operations_match_the_registry`: each id has a row, `.Send` exactly for `sends(op)` |
| `mail_test` (4) | `fields_are_strict`: `bcc`, `html`, a missing `from`, `to: []`, `cc: "x"`, a duplicate key. `controls_never_reach_a_header`: `hello\r\nBcc: attacker`, U+0085, in each of from, to, cc, subject, inReplyTo, references, filename, contentType. `both_base64_alphabets`: `-_8` and `+/8=` give FB FF; `A`, `A===`, `AA=A` refused. `names_in_other_scripts`: `山田太郎 <y@example.jp>` gives `=?UTF-8?B?5bGx55Sw5aSq6YOO?= <y@example.jp>`; `山田` alone is refused |
| `mime_test` (6) | `plain_mail_is_exact`: from `sender@example.test`, to `recipient@example.test`, `Hello`, `Text` gives the 168 header bytes of 6.4 and `VGV4dA==\r\n`. `multipart_is_exact`: one attachment, fixed boundary, whole text. `size_limit_is_exact`: the same headers with a text of 19,156,554 bytes give exactly 26,214,400; one byte more is `Too_Large` (26,214,404). `subjects_wrap`: `郵便` 20 times gives three words of 60, 60 and 40 base64 characters. `long_headers_fold`: 60 recipients and 100 references, no line above 998. `file_names`: `請求書.pdf` gives `filename="___.pdf";`, a fold, and `filename*=UTF-8''%E8%AB%8B%E6%B1%82%E6%9B%B8.pdf` |
| `forward_test` (5) | `reply_headers`: the Rust case with `<old@example.test>` and `<new@example.test>`; an id already last is not repeated; `re: x` stays; no id is `Original_Id`. `quoted_forward`: the Rust `ORIGINAL`, whole text compared. `text_part_is_found`: nested multipart, boundary `ab` inside `abc`, `--ab` in mid-line, attached text skipped, HTML only refused, ISO-2022-JP refused, quoted-printable with a soft line break. `forwarded_file`: clean CRLF gives `7bit`, a byte above 0x7f `8bit`, a lone LF base64. `encoded_words_in_quotes`: `=?UTF-8?B?5bGx55Sw?= =?utf-8?Q?_x?=` gives `山田 x`; `=?ISO-2022-JP?B?...?=` stays |
| `upload_test` and `upload_darwin_test` (8) | `one_loss_then_done`: Lost, Incomplete 2, Done. `requests_end`: from `requests = 1`, 15 Lost all ask again and the 16th gives `Unknown`; 15 Unsent all send again and the 16th gives `Refused`. `a_cancel_keeps_an_unknown_verdict`. `the_session_address_is_wiped_when_released`: accepted, refused, both cancels and no memory, with an allocator that records the release. `stalls_end_and_progress_resets_them`, `the_budget_counts_requests_and_bytes`, `an_unread_308_is_a_lost_answer`, `a_spent_budget_sends_nothing` |
| `read_darwin_test` (1) | `an_early_end_is_not_a_whole_attachment` |
| `answer_test` (3) | `outcomes`: every row of the table in 6.5. `answers_are_projected`: full and smallest answers of each command. `bad_answers_are_refused`: wrong id, duplicate key, label with a slash |

`gmailcli/write_test.odin`, exactly 4: the need of each operation; the default account and `Work` refused; one line per row of 6.7, with a newline in the path; `is_help` for the three words. With the 3 existing tests this makes 7.

### Process cases

`tests/gmail_write/check.py` loads `tests/gmail_read/check.py` with `importlib.util.spec_from_file_location` under the name `gmail_read_check`, because both are called `check`. It uses its `Run`, `Case`, `Server` and helpers. The driver is that of `tests/gmail_read`, with the operation `write` that calls `write_request_of`, `prepare` and `run_write`. Everything listens on 127.0.0.1. Python decodes each `raw` with its own `email` package.

| Case | Expectation |
| --- | --- |
| `needs_the_flag` | Each send without `--allow-send`, sign-in for sender: `denied`, 3, the line of 6.7, 0 requests |
| `needs_the_send_scope` | Sends with the flag and the scopes of `gmail:reader`, `gmail:draft`, `gmail.modify` alone, `mail.google.com` alone: `denied`, 3, `--service gmail:sender` in the line, 0 requests to either server |
| `draft_create` | Exact method, path, bearer and body keys; decoded headers and text; `--thread`; one attachment from JSON and one from `--attach` arrive byte for byte |
| `draft_change` | `update` is `PUT drafts/d1`, `delete` is `DELETE drafts/d1` with an empty body and prints `null` for an empty 204. After a JSON write and after an upload, only a receipt for `d1` is printed; a receipt without an id or for `r1` is `bad_response` with the no-repeat line |
| `draft_reads` | Exact targets and output for `drafts list` and `draft get`, full and smallest answers |
| `reply_and_forward` | For `draft` and `send`: one GET, one POST; thread, subject and references; quoted and attached original |
| `send_plain` | `send message` and `send draft`: exact path and body, one request each |
| `drafts_never_send` | Every draft command, with a sender sign-in: no path ends in `/send` |
| `bad_mail_sends_nothing` | A `bcc` field, a missing file, a folder, invalid JSON, an attachment above the limit: `invalid`, 2, 0 requests, also without a credential store |
| `rejected_token` | 401 then 200: two POSTs with the same body, the second with the new bearer, one refresh. Always 401: two requests, `auth` |
| `refusals_are_certain` | 400, 403 with `rateLimitExceeded`, 429, a refused connection: one request at most, an ordinary status |
| `lost_answer` | The server reads the whole send and closes; then a 503: one request each, `outcome_unknown`, 5. The same for `draft create`, with the text about drafts |
| `accepted_unread` | 200 with `not json`: `bad_response` and the line of 6.7 |
| `upload` | A 5,242,881-byte message of `send message` and of `draft create`: the opening request, then one `PUT` whose body equals the message built from the fields; a message of 5,242,880 bytes uses JSON; a draft whose session address ends in `/send` gets no `PUT`: `denied`, exit 3 |
| `upload_resumes` | The first `PUT` is cut, the question gets `308` with `Range: bytes=0-99999`, the rest starts at 100000: accepted, and the two parts join to the whole message |
| `upload_lost` | The first `PUT` is cut and the question gets 404: `outcome_unknown` |
| `upload_address` | `Location` with `http:`, another host, `https://gmail.googleapis.com.evil.test/`, absent: `bad_response`, no `PUT` |
| `upload_cut`, `upload_conflicts` | A cut 308 and two `Range` fields are asked about, not believed; two `Location` fields open no session |
| `upload_bounds`, `upload_doubt`, `upload_stalls` | 16 requests counted on the wire, three stalls, three copies; certain and uncertain ends |
| `cancel` | SIGINT while the server holds the answer of a send: exit 5, `outcome_unknown`, within 10 s |
| `noko_cli` | The shipped binary, empty HOME: `send message` without the flag 3; with it and a good mail 3 with the login command; `draft create` with a missing file 2; nothing created below HOME |

The text for the 5,242,880-byte message is found in Python from the size formula and the 168 header bytes. Because base64 grows in steps, the case pads the subject to reach the exact size.

`tests/gmail/cli_check.py`: `["send", "--account", "acct1"]` and `["draft"]` become 2, `missing`. New: `["send", "draft", "--id", "d1"]` is 3, `denied`. The exclusion of `send` and `draft` in `explained` goes away. The rows of the fixture driver stay, because the engine still refuses these words.

### Mutation controls

`mutants.py` builds the driver with each value of `GMAIL_WRITE_MUTANT`, runs all cases except `noko_cli`, with a clean run before and after. Exactly these cases must fail:

| Mutant | Seeded defect | Must fail |
| --- | --- | --- |
| `flag_ignored` | `prepare` skips step 1 and `Permit.asked` is always true | `needs_the_flag` |
| `wide_scope` | The literal check in `renew` is skipped | `needs_the_send_scope` |
| `repeat_unknown` | `mutate` repeats a JSON request once after `Unknown`, unless the user cancelled | `lost_answer` |
| `update_sends` | The target of `Draft_Update` is `POST drafts/send`, and the check in `mutate` is off | `draft_change`, `drafts_never_send`, `upload` |
| `loss_forgotten` | `upload_next` leaves `unsure` false on `Lost` | `upload_lost`, `upload_cut`, `upload_conflicts`, `upload_doubt` |

`update_sends` also fails `upload`: its last draft gets a session address ending in `/send`, and only the check in `mutate` keeps the piece back.

`repeat_unknown` leaves the upload requests and a cancelled request alone, so that `upload_resumes`, `upload_lost` and `cancel` still pass.

## 12. The mise task

Add `"verify:gmail-write"` after `"verify:gmail-read"` in `[tasks.test]`, and this block after `[tasks."verify:gmail-read"]`:

```toml
[tasks."verify:gmail-write"]
description = "Verify noko gmail drafts and sending: package boundaries, the upload proof and its table, unit tests, loopback drafts, sends and uploads over TLS, the send permission, the real CLI without a sign-in, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/connectors/gmailwrite --require odin/connectors/gmail --require odin/connectors/transport --require odin/connectors/registry --forbid odin/connectors/auth --forbid odin/connectors/google --forbid odin/approot --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
python -B "$deps" odin/connectors/gmail --forbid odin/connectors/gmailwrite --forbid odin/connectors/auth --forbid odin/cmd
python -B "$deps" odin/connectors/gmailcli --require odin/connectors/gmailwrite --forbid odin/approot --forbid odin/cmd
python -B "$deps" odin/cmd/noko --require odin/connectors/gmailwrite
lean=odin/connectors/gmailwrite/proofs/Upload.lean
.raven/raven lean prove "$lean"
if grep -Enw 'sorry|admit|axiom|native_decide|partial|unsafe' "$lean"; then exit 1; fi
for theorem in unsure_latched lost_is_unsure refused_is_certain offset_grows offset_inside requests_bounded run_refused_certain; do
  grep -q "^theorem $theorem" "$lean"
done
lean --run "$lean" >"$d/lean.txt"
for mode in $check_modes; do
  mkdir "$d/$mode"
  odin build tests/gmail_write/vectors -vet -o:"$mode" -out:"$d/$mode/vectors"
  "$d/$mode/vectors" >"$d/$mode/odin.txt"
  test "$(wc -l <"$d/$mode/odin.txt")" -eq 324
  cmp "$d/lean.txt" "$d/$mode/odin.txt"
  for row in gmailwrite:24 gmailcli:7; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$d/$mode/$package-fixture.XXXXXXXX")
    out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  odin build tests/gmail_read/driver -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko -vet -vet-packages:main,connector_gmailcli,connector_gmailwrite,gmail -o:"$mode" -out:"$d/$mode/noko"
  python -B tests/gmail_write/check.py run "$d/$mode/driver" "$d/$mode/noko" "$d/$mode/run"
done
python -B tests/gmail_write/mutants.py "$d/mutants"
'''
```

The proof comments must not contain the words that `grep` looks for.

## 13. Implementation instructions

1. Read `shared/odin-safety/SKILL.md` and the sections of `GUIDE.md` on returned values, failure, ownership and files. Read `gmail.odin`, `run_darwin.odin`, `gmailcli.odin`, `gmail_darwin.odin` and `transport.odin` (`Request`, `Failure`, `perform`, `fail`).
2. Remove the `@(private)` lines listed in section 5. Run `odin check odin/connectors/gmail -vet -no-entry-point`.
3. Add `family_gmail_write.odin`.
4. Write `problem.odin`, `request.odin` and its tests. One table maps each operation to its words, its allowed flags and its required flags. Use a `bit_set` of flags.
5. Write `mail.odin` and its tests. All results live in the allocator that is passed in. Tests use an arena and destroy it.
6. Write `mime.odin` with the two-run `Writer`. Encode base64 in steps of 57 bytes into a `[76]u8` with `base64.encode_into_buf`. Encode `raw` in steps of 3,072 bytes with `ENC_URL_TABLE` and `{.No_Padding}`; only the last step may be shorter.
7. Write `forward.odin`. Scan by index over the bytes. Do not copy the body to split it.
8. Write `upload.odin`, `Upload.lean` and `vectors/main.odin` side by side from the rules in 6.5. Write the rows in the same order.
9. Write `answer.odin`. Check the whole answer before writing any output, as `project_labels` does.
10. Write `run_darwin.odin`: file reading, `prepare`, targets, `mutate`, `upload_run`, `execute`. One `switch` maps each operation to its verb and path. Keep `transport.perform` in exactly one place.
11. Change `Session` and `renew` in `gmailcli`. `run` sets `need = NEED`. Add `write.odin` and `write_messages.odin`. Extend `USAGE` with the commands of section 3 and replace "Nothing is ever sent, changed or deleted." with: these commands need `gmail:draft` or `gmail:sender`; a draft is never sent; sending needs `--allow-send`; a reply or forward replaces the subject; a quoted forward leaves out attachments; `draft delete` is permanent.
12. Change `gmail_main` as in section 8. Destroy `Prepared` on every path after `prepare`.
13. Extend the driver and `run_cases` of `tests/gmail_read`. The existing calls must keep working without the new parameters.
14. Write `tests/gmail_write/check.py` and `mutants.py`. Each case compares whole values. Trace each mutant through all cases by hand and correct the table in section 11 if a case is missing.
15. Update `cli_check.py`, `mise.toml` and the guide.
16. Run the allowed type check. Repair or explain every safety finding on a changed line.
17. Write `notes/implementation.md`: every test, proof and case as NOT RUN, and what most likely needs attention in the build phase.

Keep every source file below 1,000 lines. Write no second HTTP, TLS or token code.

## 14. Left open

- **Mailbox changes** (labels, trash, delete) and **`import`/`insert`**, as in `noko-gmail-read.md`, section 12.
- **Bcc, HTML mail and inline pictures.** Rust has none of them. The strict fields refuse them.
- **Repeating after an unknown outcome.** noko could set its own `Message-ID` and look for it afterwards. Whether Gmail keeps such an id has to be checked first.
- **Text of a draft in `draft get`**, and Rust's `format` argument.
- **Quoting text in charsets other than UTF-8.** The charset code of `connectors/web` could be shared later.
- **Waiting and repeating after 429.**
- **The permission per account or per workflow.** Today the flag covers one command.
- **Use from workflow steps**, Linux and Windows.
- **Gekko gaps:** none. This slice has no user interface.

### Only a real account can show

- Whether Google lists `gmail.send` by name when a wider scope was granted before. If not, such an account cannot send with noko until it signs in again without the wider scope.
- Whether Gmail accepts resumable uploads for `drafts` with this metadata, and one `PUT` of 25 MiB.
- The exact `Location`, `Range` and 308 answers, and whether a question after a lost answer returns the finished message.
- Which `From` addresses Gmail accepts or rewrites.
- How Gmail and other programs show folded recipients, `filename*` and an `8bit` forwarded message.
- Whether a reply lands in its thread with these headers.
- The real limits, quotas and error bodies.
