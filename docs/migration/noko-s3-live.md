# Noko storage on a real S3 bucket

Design for slice `noko-s3-live` (audit item N19), base commit `a7b0d28`. Rust reference: `3c7ee38`, read with `git show`.

Status: implemented; type checked only. The unit tests, loopback cases, mutation controls and `verify:s3-live` have NOT RUN (section 15). The gate is `verify:s3-live`. N19 is not closed until a person has used a real bucket (section 13).

## 1. Outcome

`noko storage s3` stores, reads, inspects, lists and deletes objects in one bucket on an S3 service. The user saves an access key once, together with the bucket, the prefix and the rights it may use. Every later command names that account.

`noko storage put|get|head|list|delete` with descriptors stays as it is: one local operation on a private directory.

### User journeys

1. **Connect.** The user puts the key pair in a private file, in the format the Rust version used, and runs
   `noko storage s3 login --account reports --endpoint https://s3.eu-west-1.amazonaws.com --region eu-west-1 --bucket acme-data --prefix reports/ --allow read,write < key.json`, then
   `noko storage s3 check --account reports`. The answer is `{"status":"ok","account":"reports","bucket":"acme-data"}`.
2. **Work.** `put --account reports --key reports/a.pdf < a.pdf`, `get ... > a.pdf`, `head`, `list`. A long listing ends with `nextCursor`; the user passes it back with `--cursor`.
3. **A lost answer.** The connection breaks after a `put` was sent. The command says that the object may have been stored, exits 6 and does not repeat the write. The user checks with `head`.
4. **A limit the user set.** An agent tries `--key private/x`, or `delete` without that right. The command names the limit and sends nothing.
5. **A new key pair.** `login ... --replace` stores it. Without `--replace` an existing account is not touched.

## 2. Verified current gap

| Fact | Where |
| --- | --- |
| `noko storage` works on one inherited private directory through a worker. Its help says "Live S3 is not reachable" | `odin/storagecli/parse.odin:75-88`, `odin/cmd/noko-storage/main.odin:14-16`, route `odin/cmd/noko/main.odin:657-661` |
| No package under `odin/` signs an S3 request | `vendor/soko/odin/sigv4` has no importer under `odin/` |
| Soko has a signer (`sigv4`) and a bounded XML reader (`s3xml`). Neither does IO nor imports HTTP | import lists of `vendor/soko/odin/sigv4/*.odin`, `s3xml/*.odin` |
| Soko's `s3` package brings its own nested HTTP and TLS client | `vendor/soko/odin/s3/client.odin:7`, `multipart.odin:11`, `multipart_wire.odin:5` |
| Soko's `s3` client is exercised by a test program only | `tests/storage_soko/s3/main.odin` |
| `transport` accepts `https`, port 443, a DNS name and a public address. Loopback needs a `Test_Setup`, which no file in `odin/connectors` or `odin/cmd` may name | `odin/connectors/transport/transport.odin:434-444`, `address.odin`; `tests/connector_base/check.py:596-610` |
| `transport` refuses a caller's `Authorization` header and accepts it only as a `Credential`, whose value may not contain a space | `transport.odin:447-453`, `:497-503`; `odin/connectors/secret/secret.odin:58` |
| `auth.Lease` has the access secret but not `subject` and `scopes`; `auth.acquire_with_summary` returns those from the record of the lease | `odin/connectors/auth/decide.odin`, `store_darwin.odin:268` |
| The local name grammar allows lower-case ASCII only, because it names files on macOS | `odin/storage/storage.odin:71-87` |

The audit note is correct. Its package list (`storage`, `storagecli`, `cmd/noko-storage`) is not followed, see section 4.

### Rust behavior and what changes

Rust had no direct object commands. `noko-s3 serve` was an S3 server with an `S3` backend that forwarded to a real bucket (`backend-upstream/src/lib.rs`); `noko-s3 check` probed it. The seven backend operations are the reference.

| Topic | Rust | Here |
| --- | --- | --- |
| Operations | `probe_ready`, `head_bucket`, `list_objects_v2`, `head_object`, `get_object`, `put_object`, `delete_object` | All but `probe_ready` as commands; `check` is `head_bucket` |
| Conditions, range | `If-Match`, `If-None-Match` on get and put; one closed range on get | Same |
| Listing | prefix, delimiter, max keys, continuation token; result keys, common prefixes, next token | Same fields |
| Object fields | key, size, ETag as sent, or none | Same |
| Addressing | path style, explicit endpoint and region | Same, including a base path |
| Grants | principal, operation, bucket, optional key prefix; no grant means refusal | One bucket, one optional prefix and read, write, delete per account |
| Credential file | `{"version":1,"active":{"accessKeyId","secretAccessKey"}}`, secret of 16 bytes or more, unknown fields refused, `principalId` refused | Same text on standard input at `login`, then kept in the shared store |

Deliberate differences:

1. **No server.** `docs/migration/connectors.md:61` limits the server to a file system adapter.
2. **A listing is one request.** Rust sent one HEAD per listed object. Size and ETag are already in the listing. Services that omit `Name`, `MaxKeys`, `IsTruncated`, `LastModified`, `ETag` or `Size` are refused as a bad answer.
3. **`.` and `..` in a key.** Rust's key rule refused them (its `url` crate would drop such segments; from memory). They stay refused. Empty segments (`a//b`, `folder/`) are legal in S3 and accepted; in Rust one such object made the whole listing fail.
4. **Rows are checked.** A row outside the asked prefix, more rows than asked, or a next token equal to the one just sent is a bad answer.
5. **A lost write is named.** Rust returned `Unavailable` for a refused connection and for a broken one after sending. Here the second is `UNKNOWN_RESULT`.
6. **Reads are repeated** up to three times on 429, 502, 503, 504 and connection failures. Writes and deletes are sent once. Rust sent everything once.
7. **Object limit.** At most 64 MiB, and less if the account says so. Rust took the limit from its configuration and also held the object in memory. `head` has no limit.
8. **No staging file.** Rust wrote each upload to a private file it never read. The body stays in memory.
9. **Cursor.** Rust encrypted it with a key ring for foreign clients. Here the caller owns the account, so a cursor is only bound to its listing by a digest (I6).
10. **`http` and private endpoints are refused.** Rust allowed `http` to a loopback address, any port and a private CA file. The shared transport refuses all three. This is a loss for MinIO users and is recorded in section 13.

## 3. Invariants

- **I1 Account limits.** Before anything is sent, the verb's right is in the account, and the key or list prefix starts with the account prefix. The bucket and endpoint come only from the account.
- **I2 One path.** A key is encoded once, byte by byte, with only `/` and unreserved bytes literal. The signed URL is the sent URL.
- **I3 Secret.** The secret access key is only in the store record, the lease and the signer. It never reaches output, an error, an argument, the environment or a header. No text from the service is shown.
- **I4 One write.** `put` and `delete` make at most one request. If the request may have been acted on and no definite answer came, the result is `UNKNOWN_RESULT`.
- **I5 Whole results.** `get` writes nothing to standard output unless the whole body arrived with the expected length. A range answer must be 206 with a matching `Content-Range`.
- **I6 Cursor.** A cursor is accepted only for the same endpoint, region, bucket, account prefix, list prefix, delimiter and limit. It carries no authority: the request still has the prefix, and every row is checked.
- **I7 Bounds.** Object 64 MiB, key and prefix 1024 bytes, delimiter 16 bytes, list 1000 rows, listing body 8 MiB, error body 64 KiB, token 2048 bytes, request target 8000 bytes, credential input 4096 bytes.
- **I8 One record.** The secret and the limits used by one command have the same store generation.

## 4. Packages

New package `odin/connectors/s3` (`connector_s3`). `odin/cmd/noko` routes to it.

| Import | Use |
| --- | --- |
| `connectors/transport` | the only network access |
| `connectors/auth`, `connectors/secret` | the account record |
| `vendor/soko/odin/sigv4`, `vendor/soko/odin/s3xml` | signature and XML, both pure |
| `vendor/odin-http-client/odin/http` | the types `http.Field` and `http.Method` only |

Forbidden: `vendor/soko/odin/s3`, `vendor/soko/odin/objectfs`, `odin/cmd`, `odin/storagecli`, `odin/connectors/registry`, `connectors/google`, `connectors/gmail`, `vendor/miko`, `vendor/raven`.

- **Why not the worker.** `noko-storage` has no environment, no TLS and no way to receive a secret, and it exists to confine file effects. Putting HTTPS there would link a second program with the client and pass the secret through a pipe.
- **Why `storage` does not change.** Its grammar, wire format and Lean proof describe names on disk. A bucket holds names such as `Reports/2026 Q1.csv`.
- **Why no registry family.** A family row needs fixed hosts (`registry.odin`, `table_validate`), and an `any_host` client refuses credentials. The S3 host belongs to the account. The transport gets exactly that one host. The store service name is `s3`.

## 5. Public API

```odin
package connector_s3

MUTANT :: #config(S3_MUTANT, "") // empty in every shipped build
SERVICE :: "s3"

MAX_OBJECT :: 64 << 20
MAX_NAME :: 1024
MAX_DELIMITER :: 16
MAX_LIST :: 1000
DEFAULT_LIST :: 100
MAX_XML :: 8 << 20
MAX_ERROR :: 64 << 10
MAX_TOKEN :: 2048
MAX_TARGET :: 8000
MAX_ETAG :: 256
MAX_ENDPOINT :: 512
MAX_CREDENTIAL :: 4096

Right :: enum u8 {Read, Write, Delete}
Rights :: bit_set[Right;u8]

// Strings are borrowed. endpoint is "https://host" plus an optional base path without a final slash.
Account :: struct {
	endpoint, region, key_id, bucket, prefix: string,
	rights:                                   Rights,
	max_bytes:                                int,
}

Verb :: enum u8 {Help, Login, Accounts, Logout, Check, Put, Get, Head, List, Delete}

Range :: struct {first, last: u64} // inclusive

// Strings borrow the arguments.
Request :: struct {
	verb:                                             Verb,
	name:                                             string, // account name
	account:                                          Account, // Login only; key_id is empty
	replace:                                          bool,
	key, if_match, if_none_match:                     string,
	range:                                            Maybe(Range),
	prefix:                                           Maybe(string), // absent: the account prefix
	delimiter, cursor:                                string,
	limit:                                            int,
}

Status :: enum u8 {
	Ok, Usage, Bad_Cursor, Bad_Credential, Unsafe_Input, No_Account, Account_Exists, Not_Allowed,
	Too_Large, Not_Found, No_Bucket, Access_Denied, Key_Refused, Precondition, Not_Modified, Bad_Range,
	Wrong_Place, Untrusted, Address_Refused, Rejected, Unavailable, Unknown_Result, Bad_Response,
	Encoding, Cancelled, Store_Busy, Store_Failed, Output_Failed, Unsupported, Memory,
}

Input :: enum u8 {Ok, Too_Large, Unsafe, Failed, Memory}
Stream :: enum u8 {Out, Err}

// lifetime: the caller owns everything here for the whole call of run.
Env :: struct {
	store:   ^auth.Store,
	cancel:  ^transport.Cancel,
	ctx:     rawptr,
	now:     proc(ctx: rawptr) -> i64, // Unix seconds
	connect: proc(ctx: rawptr, client: ^transport.Client, hosts: []string) -> transport.Code,
	input:   proc(ctx: rawptr, credential: bool, limit: int, out: ^[dynamic]u8) -> Input,
	armed:   proc(ctx: rawptr), // input is complete, a signal may now be a cancel; may be nil
	write:   proc(ctx: rawptr, to: Stream, data: []u8) -> bool,
}

parse :: proc(args: []string) -> (Request, bool) // the words after "noko storage s3"
run :: proc(env: ^Env, r: ^Request) -> int // writes the result or one error line, returns the exit code
write_error :: proc(env: ^Env, st: Status) -> int // the same error line, for the command
exit_of :: proc(st: Status) -> (int, string)
USAGE :: `...`
```

Everything else is `@(private)`. The tests are in the package. `connect` exists so that the driver under `tests/` can pass a loopback setup without any file here naming it.

### Command line

```
noko storage s3 login    --account NAME --endpoint URL --region REGION --bucket BUCKET
                         [--prefix PREFIX/] [--allow read,write,delete] [--max-bytes N] [--replace] < KEY.json
noko storage s3 accounts
noko storage s3 logout   --account NAME
noko storage s3 check    --account NAME
noko storage s3 put      --account NAME --key KEY [--if-match ETAG] [--if-none-match ETAG] < BODY
noko storage s3 get      --account NAME --key KEY [--range FIRST-LAST] [--if-match ETAG] [--if-none-match ETAG]
noko storage s3 head     --account NAME --key KEY
noko storage s3 list     --account NAME [--prefix PREFIX] [--delimiter TEXT] [--limit N] [--cursor CURSOR]
noko storage s3 delete   --account NAME --key KEY
```

- `--name value` and `--name=value` are equal. A separate value may not start with `--`; the `=` form may. Unknown, repeated, missing or misplaced options are a usage error, and so is an empty value except in `--prefix=`.
- `--account` is always required, because a write to the wrong bucket cannot be undone. `--allow` defaults to `read`. `--max-bytes` is 1 to 67108864 and defaults to 67108864. `--limit` is 1 to 1000 and defaults to 100.
- Numbers are plain decimal without sign or leading zero, checked before each multiplication.
- No arguments, `--help` and `-h` print `USAGE`, exit 0 and touch nothing. `USAGE` also shows the JSON of the key file, says `chmod 600`, and lists the exit codes.

### Output

One JSON line on standard output, except `get`, which writes only the object bytes. JSON instead of the tab format of `noko storage list`, because an S3 key may contain a tab or a line break.

| Command | Line |
| --- | --- |
| `put`, `head` | `{"key":"reports/a","size":4,"etag":"\"abc\""}`; `"etag":null` if none was sent |
| `list` | `{"objects":[{"key":...,"size":...,"etag":...}],"commonPrefixes":["..."],"nextCursor":null}` |
| `delete` | `{"status":"ok","key":"reports/a"}` |
| `check` | `{"status":"ok","account":"reports","bucket":"acme-data"}` |
| `login` | `{"status":"ok","account":"reports"}` |
| `logout` | `{"status":"ok","account":"reports"}` |
| `accounts` | `{"accounts":[{"account":"reports","state":"ready","endpoint":"...","region":"...","bucket":"...","prefix":"...","allow":["read","write"],"maxBytes":67108864}]}`; an unreadable record is `{"account":"x","state":"unreadable"}` and does not hide the others |

A failure is one line on standard error: `{"error":{"code":"NOT_FOUND","message":"There is no such object."}}`.

| Exit | Code: statuses |
| --- | --- |
| 1 | `NOT_FOUND`: Not_Found. `NO_BUCKET`: No_Bucket. `PRECONDITION`: Precondition. `NOT_MODIFIED`: Not_Modified. `RANGE`: Bad_Range. `LIMIT`: Too_Large. `REJECTED`: Rejected. `BAD_RESPONSE`: Bad_Response, Encoding. `STORE`: Store_Failed, Unsupported, Memory. `OUTPUT`: Output_Failed, Saved_Unreported |
| 2 | `USAGE`: Usage, Bad_Cursor |
| 3 | `CONFIG`: Bad_Credential, Unsafe_Input, No_Account, Account_Exists, Wrong_Place, Untrusted, Address_Refused |
| 4 | `ACCESS`: Not_Allowed, Access_Denied, Key_Refused |
| 5 | `TEMPORARY`: Unavailable, Store_Busy |
| 6 | `UNKNOWN_RESULT`: Unknown_Result, Store_Uncertain |
| 130 | `CANCELLED`: Cancelled |

Messages are fixed sentences chosen by `Status`. They name the next step where there is one: No_Account → `This account is not saved. Run: noko storage s3 login --help`; Not_Allowed → `This account may not do that. Its rights and prefix are set at login: noko storage s3 accounts`; Wrong_Place → `The bucket is not at this endpoint or region. Check both and log in again with --replace.`; Unknown_Result → `The answer was lost. The change may have happened. Check with: noko storage s3 head`.

`login` and `logout` build their success line before they change the store, so no allocation follows a change. The key file text and the parsed key are wiped before that line is written, and the key of a stored account is wiped once the request is signed, before a connection. Store_Uncertain is a change that was made but whose durability the store cannot confirm: look with `accounts`, do not repeat it. Saved_Unreported is a change whose line could not be written.

The command writes standard output and error nonblocking, under one deadline each (10 s for a diagnostic; 30 s plus one second per 128 KiB for a result), and restores the descriptor flags and the signal handlers on every exit. A signal before the input is complete still ends the process.

A listing publishes `nextCursor` only when the request that follows it is within the 8,000 byte target. Otherwise it is `LIMIT` and no page is shown.

## 6. Data formats

**Store record.** The existing record version 1 of `connectors/auth`; no format change there. Fields are separated by one space.

- `subject`: `noko-s3 1 <endpoint> <region> <access key id>`
- `scopes`: `<rights> <max bytes> <bucket> <prefix>`. Rights are `read`, `write`, `delete` in this order, joined by commas. The prefix is the rest of the text and may contain spaces or be empty, so the third space is always there.
- `access`: the secret access key. `expires_at` 0. Everything else is empty.

`account_decode` accepts only what `account_encode` writes: it decodes, validates every field and compares the re-encoded text with the input. A version above 1 or any other deviation is Store_Failed.

**Field rules**

| Field | Rule |
| --- | --- |
| endpoint | `https://` in lower case, then a lower-case DNS name with at least two labels and a letter in the last one, no port, no `@`, `?`, `#`, `%`. Optional base path of nonempty segments of `A-Za-z0-9._~-`, none `.` or `..`. One final slash is removed. At most 512 bytes |
| region | 1 to 64 of `A-Za-z0-9_-` |
| access key id | 1 to 128 bytes, printable ASCII without space, `/`, `,`, `=` (`sigv4` rule) |
| secret | 16 to 1024 printable ASCII bytes without a space |
| bucket | `sigv4.valid_bucket`. Unlike Rust it allows dots, which path style can address |
| account prefix | empty, or `sigv4.valid_object_key`, ends in `/`, no `.` or `..` segment, no character below U+0020 or U+007F to U+009F |
| key | `sigv4.valid_object_key`, no `.` or `..` segment, longer than the account prefix and starting with it |
| list prefix | empty or `sigv4.valid_object_key`, starts with the account prefix |
| delimiter | `sigv4.valid_object_key`, at most 16 bytes |
| ETag, sent or received | 1 to 256 printable ASCII bytes without a space |

**Cursor.** `s3.1.` + 64 lower-case hex digits + `.` + the service's token in lower-case hex. The digits are SHA-256 over `noko-storage-s3-cursor-1`, endpoint, region, bucket, account prefix, list prefix and delimiter, each as an 8 byte big-endian length and its bytes, then the limit as 8 big-endian bytes. A local cursor starts with 64 hex digits, so neither kind is accepted by the other command.

## 7. One request

1. URL: `endpoint "/" bucket ["/" encoded key] ["?" query]`. Encoding is `sigv4.encode_into(.., true)` for a key and `(.., false)` for query values. A listing has `list-type=2&prefix=P&max-keys=N`, then `&delimiter=D` and `&continuation-token=T` if set. A path plus query above 8000 bytes is Too_Large.
2. `sigv4.sign_request` gets the method, that URL, the extra headers (`range`, `if-match`, `if-none-match`), the payload and `env.now`. It returns `host`, `x-amz-date`, `x-amz-content-sha256`, the extra headers and `authorization`, all signed.
3. `host` is dropped: the transport sends the authority of the same URL. `authorization` must start with `AWS4-HMAC-SHA256 `. The rest, with its spaces removed, becomes the `Credential` value. That S3 accepts the fields separated by a comma alone is from memory of its documentation and was not looked up; the loopback server cannot settle it, so it is the first thing `check` on a real bucket shows.
4. `transport.perform` with the limits below, `gzip = true` for `get` and `head`, redirects 0.

`gzip = true` makes the transport accept an object stored with `Content-Encoding: gzip` and return its stored bytes. Other stored encodings are refused by the transport and reported as Encoding.

| | attempts | body | head | total | idle |
| --- | --- | --- | --- | --- | --- |
| check, head | 3 | error limit | 30 s | 2 min | 30 s |
| list | 3 | 8 MiB | 30 s | 2 min | 30 s |
| get | 3 | account limit | 30 s | 10 min | 30 s |
| put | 1 | error limit | 60 s + 1 s per 128 KiB | head + 30 s | 30 s |
| delete | 1 | error limit | 60 s | 90 s | 30 s |

The transport's head limit covers the upload, so it grows with the body: 64 MiB gives 572 s.

### Result of a request

```odin
Reason :: enum u8 {None, No_Bucket, Bad_Key, Wrong_Region}
Answer :: struct {code: transport.Code, delivery: transport.Delivery, status: int, reason: Reason}
classify :: proc "contextless" (v: Verb, a: Answer) -> Status
```

`reason` comes from `s3xml.parse_error` on a complete error body, and only from this list: `NoSuchBucket`; `InvalidAccessKeyId`, `SignatureDoesNotMatch`, `ExpiredToken`, `InvalidToken`, `RequestTimeTooSkewed`; `AuthorizationHeaderMalformed`, `PermanentRedirect`, `TemporaryRedirect`. A body that cannot be read gives `None`.

`classify`, first match wins. "Uncertain" is a status of 0, 408, 2xx or 500 and above.

1. Verb `Put` or `Delete`:
   - code not `None`, delivery `Unknown`: Unknown_Result.
   - code not `None`, delivery `Answered`, uncertain status: Unknown_Result.
   - code `None`, status 408 or 500 and above: Unknown_Result.
2. Code not `None`:
   - `Cancelled`, `Stopped`: Cancelled.
   - status 300 or above and code `Too_Large`, `Encoding`, `Protocol` or `Io`: continue with 3, because the status is known and only its text is not.
   - `Too_Large`: Too_Large. `Encoding`: Encoding. `Tls_Validation`: Untrusted. `Host_Refused`, `Address_Refused`: Address_Refused. `Resolution`, `Connect`, `Tls_Protocol`, `Timeout`, `Io`, `Rate_Limited`: Unavailable. `Unsupported`: Unsupported. `Memory`: Memory. The rest: Bad_Response.
3. By status: 200 to 299 Ok. 304 Not_Modified. Other 3xx Wrong_Place. Reason `Wrong_Region` Wrong_Place. 401 and 403 Key_Refused for reason `Bad_Key`, otherwise Access_Denied. 400 with `Bad_Key` Key_Refused. 404 No_Bucket for reason `No_Bucket` or verb `List` or `Check`, otherwise Not_Found. 412 Precondition. 416 Bad_Range. 408, 409, 429 and 5xx Unavailable. The rest Rejected.

A service that refuses a large upload early and closes the connection can look like a lost answer. That is reported as unknown, which is safe.

### After success

- `put`: size is the sent length, ETag from the header or null.
- `head`: `Content-Length` must be there and decimal, otherwise Bad_Response.
- `get` without a range: status 200 only, otherwise Bad_Response. With a range: a status other than 206 is Bad_Range, as in Rust. `Content-Range` must be `bytes S-E/T` and satisfy

```odin
range_ok :: proc "contextless" (want: Range, first, last, total, length: u64) -> bool {
	return first == want.first && first <= last && last <= want.last && last < total &&
	       (last == want.last || last == total - 1) && length != 0 && length - 1 == last - first
}
```

  No term can overflow: `total - 1` follows `last < total`, `last - first` follows `first <= last`, and `length - 1` follows `length != 0`.
- `list`: `s3xml.parse_list_objects_v2`; a service error inside a 200 body is Bad_Response. Rows plus common prefixes are at most the limit. Each starts with the list prefix, is nonempty and at most 1024 bytes. An empty ETag becomes null, and a nonempty one follows the ETag rule. If truncated, the next token has 1 to 2048 bytes and differs from the sent one. If not truncated, a token is ignored. The order is not checked, because directory buckets do not sort.

## 8. Flow, ownership and failure

`run` for an object command:

1. For `put` only: `auth.inspect`, decode, `admit`. A command that would be refused never reads standard input. Then `env.input(credential = false, limit = max_bytes)`. More than the limit is Too_Large.
2. `env.armed`.
3. `account_open`: `auth.acquire_with_summary`, then decode. The secret, the destination and the limits come from one read of one record; equal generations of two reads would not show that, since a logout and a login reuse generation 1. For `put`, the record of step 1 is compared with this one (generation, subject, scopes); a difference is Store_Busy.
4. `admit` on this account, also for `put`, whose length is checked against its limit again. For `list` the cursor is opened here.
5. Build the URL, sign, connect to exactly the endpoint host, perform, classify, check, write.

| Owned thing | Owner and release |
| --- | --- |
| Lease, summary | `Opened` in `run`; `opened_destroy` releases both. `Account` borrows the summary |
| Request body | `[dynamic]u8` in `run`, released after the response |
| Signed headers, credential | `Signed`; `signed_destroy` frees the `sigv4.Signed_Head` and the `Secret`. `http.Field`s borrow the head |
| Response | the `Call` struct holds client and response in place; `call_close` destroys the response, then closes the client. It is never copied, because the client's allocator points into it |
| Output text | `Text{buf: [dynamic]u8, bad: bool}`; a failed append sets `bad`, and `bad` is Memory before anything is written |

- `get` passes `resp.body` to `env.write` directly, so the object is held once.
- A failed `env.write` is Output_Failed for a read. For `put` and `delete` it is Unknown_Result, because the caller cannot see that it succeeded.
- `Env.input` gets an empty array. For a credential the callback first reserves `limit + 1` bytes and never grows it, so no copy stays in freed memory. `run` zeroes the whole capacity before `delete`.
- `login`: parse, `input(credential = true)`, `credential_parse`, `account_encode`, `auth.put` with `expect = 0`, or without it for `--replace`. `.Conflict` is Account_Exists. No network.
- `credential_parse`: `core:encoding/json` with `.JSON` in a 64 KiB arena that is zeroed on every path. It has a depth limit and refuses duplicate keys. The object has exactly `version` (integer 1) and `active`; `active` has exactly the two strings.
- `logout`: `auth.delete_account`. `.Absent` is No_Account.
- `auth` statuses: `Absent`, `Revoked`, `Login_Required` → No_Account; `Busy`, `Conflict` → Store_Busy; `Cancelled` → Cancelled; `Unsupported` → Unsupported; `Memory` → Memory; the rest → Store_Failed. A store that is not open is No_Account, and for `accounts` an empty list.
- `Acquire.refresh` must not be nil. It returns `.Rejected` and is never called, because the record has no refresh key.
- There are no threads here. The cancel flag is atomic and set by the signal handler.

`odin/cmd/noko/storage_s3_darwin.odin` follows `google_darwin.odin`: usage first, `approot.open_explained(home, .App, create = login)`, `auth.open(HOME/.noko/nokoapp/credentials, login)`, then `run`. It has these callbacks:

- `connect`: `transport.client_open(client, {hosts = hosts})`. The hosts are borrowed until `client_close`, and `Call` keeps them.
- `input`: reads descriptor 0 with EINTR handling and one byte beyond the limit. For a credential a terminal is Unsafe, because the secret would be shown. So is a regular file that belongs to another user or has group or other bits (Rust refused the same).
- `armed`: installs the SIGINT and SIGTERM handlers. Before that a signal ends the process as usual; `posix.signal` restarts a blocked read, so an earlier handler would make Ctrl-C useless while the command waits for input.
- `write`: all bytes with EINTR handling. SIGPIPE is ignored with `flowrun.native_ignore_sigpipe()`.

## 9. Files

| File | Change |
| --- | --- |
| `odin/connectors/s3/s3.odin` | types, limits, `classify`, `admit`, name and range rules, `exit_of`, messages |
| `odin/connectors/s3/account.odin` | endpoint, account text, credential file, `account_open` |
| `odin/connectors/s3/wire.odin` | URL, signature, error reason, `Content-Range`, page check, cursor |
| `odin/connectors/s3/ops.odin` | `Call`, the requests, `run` |
| `odin/connectors/s3/cli.odin` | `USAGE`, `parse`, JSON text, `write_error` |
| `odin/connectors/s3/s3_test.odin` | 12 tests, starts with `#+test` |
| `odin/cmd/noko/storage_s3_darwin.odin` | `storage_s3_main` |
| `odin/cmd/noko/main.odin` | the route, 3 lines before the `storage` route |
| `odin/storagecli/parse.odin:77` | help line, see step 8 |
| `odin/operator/tests/check.py:1916` | the same help line |
| `tests/storage_s3/driver/main.odin`, `check.py`, `mutants.py` | loopback cases and controls |
| `mise.toml` | the task and one entry in `[tasks.test]` |
| `ODIN-PACKAGES.md`, `docs/migration/noko-connector-guide.md` | one paragraph each |

`odin/operator` source does not change: "live S3 stays off" stands in the entries of the five local commands and stays true for them. `noko web` and `noko google` are not in that index either; the help slice owns it.

## 10. Lean and Quint

None. The reasons:

- **State.** One command sends one request. The retry decision is proved in `transport/proofs/Hop.lean` and the store protocol is modelled in `auth/refresh.qnt`. This slice adds no transition: `classify` is a finite table that the tests cover row by row.
- **Arithmetic.** `range_ok` is the only rule with arithmetic. Test 6 compares it with a set-based definition for every combination of small values, and the text above shows why no term overflows.

## 11. Acceptance tests

### Unit tests (`s3_test.odin`, exactly 12)

Expected signatures come from a Python program that uses only `hmac` and `hashlib`. It was first checked against the published AWS example (`GET /test.txt` with `range: bytes=0-9`, signature `f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41`). Shared values: key id `AKIAIOSFODNN7EXAMPLE`, secret `wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY`, time `1369353600` (`20130524T000000Z`), endpoint `https://s3.us-east-1.amazonaws.com`, region `us-east-1`, bucket `examplebucket`, key `reports/a b+ü.txt`.

1. `parse_accepts_and_refuses`: every command in both option forms; one refusal for each rule in section 5.
2. `account_text`: encode gives exactly `noko-s3 1 https://s3.us-east-1.amazonaws.com us-east-1 AKIAIOSFODNN7EXAMPLE` and `read,write 67108864 examplebucket reports/`; decode returns it; an empty prefix and a prefix with a space survive; version 2, swapped rights, a leading zero, two spaces and a missing third space fail.
3. `endpoint_rules`: accepts the AWS host, `https://ref.supabase.co/storage/v1/s3`, a final slash; refuses `http://localhost:9000`, `http://storage.example.test`, `https://@h.test`, `https://u@h.test`, `https://h.test?x`, `https://h.test#f`, `https://h.test:9000`, `https://127.0.0.1`, `https://H.test`, `https://h.test/a/../b`, `https://h.test//a`, `https://localhost`.
4. `credential_file`: the Rust text is accepted; refused are an extra field at both levels, `principalId`, version 2, a 15 byte secret, a secret with a space, a repeated field, an array, truncation and an empty input.
5. `admission`: all verbs against all eight sets of rights; prefix `reports/` refuses `reports`, `reports/`, `reportsx/a`, `reports/../x`, `reports/./x` and accepts `reports//x` and `reports/a/`; list prefix `reports/20` is accepted and `report` refused.
6. `range_rule`: for all `first <= last` and answers in 0..5 and lengths in 0..7, `range_ok` equals "the answer's offsets are exactly the asked offsets that exist in an object of `total` bytes, they are not empty, and `length` counts them", computed with loops over offsets. Also `max(u64)` in each position without a trap.
7. `content_range_text`: `bytes 1-2/4` parses; `bytes */4`, `bytes 1-2/*`, `bytes=1-2/4`, a sign, a leading zero, 21 digits and trailing text fail.
8. `signatures`: URL path `/examplebucket/reports/a%20b%2B%C3%BC.txt`. GET without extra headers `19352dbeb8b9912b8811f827017d20c12b199758860013fbd68ed8d722ee6d15`. GET with `range: bytes=0-9` and `if-match: "abc"` `3fb71d14268d7b466321197105c5bdc880cfd5d43cebf80f91c34af404681611`. PUT of `data` with `if-none-match: *` `3422fc801151e4d3cf4e74f09017bc17e4259b61bf880fc1f8aa41cc60d16aa2`. Listing with prefix `reports/`, limit 2, delimiter `/`, token `page +/=` `ff38cb473599b6c46f92a4a078c3ae296aabd484bbf26d82070e2abfc4436a58`. The whole credential value of the first is `Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request,SignedHeaders=host;x-amz-content-sha256;x-amz-date,Signature=19352d…`, and no header field is named `host` or `authorization`.
9. `cursor_text`: endpoint, region and bucket as above, account and list prefix `reports/`, delimiter `/`, limit 2 and token `page +/=` give `s3.1.a363056af5ea1e1ab311ed0245eba4e89ca67529a4c5b43638bfc190ab4aa2e5.70616765202b2f3d`. Changing each of the seven bound values refuses it. So do upper-case hex, an odd digit count, an empty token, a 2049 byte token and a local cursor.
10. `classification`: one row per rule of section 7, for a read and for a write.
11. `page_rules`: a good page; a row outside the prefix, too many rows, a missing, repeated or 2049 byte token, a DOCTYPE, an error document and a missing `Size` fail.
12. `memory_failures`: `account_encode`, `credential_parse`, the URL, the signature and the page run with an allocator that fails at the first, second and every later allocation until one run succeeds. Every failure is Memory and leaves nothing allocated.

### Loopback cases (`tests/storage_s3/check.py`)

The driver is the shipped package with a `connect` that adds a `Test_Setup`. `S3` in `check.py` is a TLS server on `127.0.0.1` that holds objects in a dictionary and checks every signature with its own `hmac` code from the raw request line and headers. A bad signature is answered 403 and fails the case. Host: `s3.fixture.test`. All secrets start with `canary-`; `scan` fails if one is in any output or any file but the record.

| Case | Must hold |
| --- | --- |
| `round_trip` | put of all 256 byte values, of nothing and of exactly the limit; head and get return them; a delete, then get gives `NOT_FOUND`, exit 1; the ETag has its quotes |
| `odd_keys` | `reports/日本 a+b%&=.txt`, `reports//x`, `reports/a/`, a 1024 byte key and one with a line break reach the server decoded to the same bytes, and list returns them |
| `pages` | five objects with limit 2 give 2, 2 and 1 rows in three requests and no HEAD; `--delimiter /` gives common prefixes |
| `ranges` | `1-2` of `data` is `at`; `2-99` is `ta`; a 200 answer, `bytes 0-1/4`, and `bytes 1-2/2` give exit 1 and empty output |
| `conditions` | `--if-none-match '*'` on an existing key: `PRECONDITION`, object unchanged; get with the current ETag in `--if-none-match`: `NOT_MODIFIED` |
| `scope` | outside prefix, missing right, list above the prefix: `ACCESS`, exit 4, no connection; a refused put does not read its input |
| `cursor_binding` | the cursor of one listing with another limit, prefix, delimiter or account: exit 2, no connection |
| `service_errors` | table of status and S3 code from section 7 to exit and code; the message canary of the service is never shown; an error body of 70 KiB still gives its status |
| `lost_answer` | put and delete with: connection closed after the request, 500, a cut 200, a cancel once the server has the request: exit 6 and exactly one request each |
| `reads_repeat` | 503 then 200 on get gives the object after two requests; three 503 give exit 5 after three |
| `limits` | body of limit + 1: `LIMIT`, no connection; a larger object on get: `LIMIT`, no output; head of it works |
| `redirect` | 307 to a second server: `CONFIG`, and the second server sees no connection |
| `bad_pages` | DOCTYPE, foreign row, too many rows, truncated without a token, the same token again: `BAD_RESPONSE`, empty output |
| `stored_gzip` | an object with `Content-Encoding: gzip` returns its stored bytes; `br` gives `BAD_RESPONSE` |
| `accounts` | record mode 0600 and exact fields; second login exit 3 and unchanged record; `--replace` gives generation 2; `accounts` lists both, also beside a damaged record; logout, then `CONFIG` |
| `certificate` | `expired`, `wrong_san` and `unknown_ca` give `CONFIG` and no request |
| `shipped` | the real `noko` in a private HOME: help, usage exit 2, login from a 0600 file, 0644 and a terminal refused, `accounts`, `logout`, `noko storage --help` names the new command. No object command is run, so nothing resolves a name |

### Mutation controls (`mutants.py`)

Each defect is compiled with `-define:S3_MUTANT=name` and must fail exactly its case, by the one check that tells it (`tests/mutation_reasons.py`): a close error alone, another assertion, a leak or an extra fault of the service is not a detection. For `prefix_open` the check is exactly one `GET` of the outside key, answered `NoSuchKey`, and exit 1 with `NOT_FOUND`; for `loss_hidden` exactly one `PUT` with the body, the connection closed on it, and exit 1 with `BAD_RESPONSE` or 5 with `TEMPORARY`. For `range_unchecked` it is one `GET` with `Range: bytes=1-2`, the 206 for bytes 0-1 and its two bytes as a success; for `cursor_unbound` one listing that continues the token under the other limit and prints exactly the second key. The service keeps each request and a digest of its reply, never the reply. A clean run comes before and after.

| Mutant | Defect | Case |
| --- | --- | --- |
| `prefix_open` | `admit` skips the account prefix | `scope` |
| `loss_hidden` | `classify` skips rule 1 | `lost_answer` |
| `cursor_unbound` | the digest is not compared | `cursor_binding` |
| `range_unchecked` | `range_ok` is not asked | `ranges` |

To keep each control in one case, `service_errors` uses 5xx on reads only, `bad_pages` checks rows against the list prefix and not the account prefix, and `ranges` is the only case with a wrong `Content-Range`.

## 12. The task

Add after `verify:web-fetch`, and add `"verify:s3-live"` at the end of the `[tasks.test]` depends list.

```toml
[tasks."verify:s3-live"]
description = "Verify noko storage s3: package boundaries, unit tests with published and independent signatures, a loopback TLS S3 server that checks every signature, the real command without network, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
suite=tests/storage_s3
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/connectors/s3 --require odin/connectors/transport --require odin/connectors/auth --require odin/connectors/secret --require vendor/soko/odin/sigv4 --require vendor/soko/odin/s3xml --forbid vendor/soko/odin/s3 --forbid vendor/soko/odin/objectfs --forbid vendor/soko/vendor --forbid odin/connectors/registry --forbid odin/connectors/google --forbid odin/connectors/gmail --forbid odin/storagecli --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
python -B "$deps" odin/cmd/noko --require odin/connectors/s3 --forbid vendor/soko/odin/s3 --forbid vendor/soko/vendor
python -B "$suite/check.py" source
for mode in $check_modes; do
  mkdir "$d/$mode"
  fixture=$(mktemp -d "$d/$mode/s3-fixture.XXXXXXXX")
  out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/s3" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/s3-tests" 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished 12 tests"
  odin build "$suite/driver" -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko -vet -vet-packages:main,connector_s3 -o:"$mode" -out:"$d/$mode/noko"
  python -B "$suite/check.py" run "$d/$mode/driver" "$d/$mode/noko" "$d/$mode/run"
done
python -B "$suite/mutants.py" "$d/mutants"
'''
```

`check.py source` fails if a file in `odin/connectors/s3` uses anything of `http.` but `http.Field` and `http.Method`, or contains `core:net`, `core:os`, `get_env` or `S3_MUTANT` outside the one `#config` line.

## 13. Left open

- **A real service.** AWS, R2, MinIO and others are untried. `check` is the first thing to run.
- **`http`, other ports, private addresses and a private CA.** Needs a decision in the connector base: an explicit per-account grant in `transport.Options`. Until then a local MinIO works only behind a public name with a public certificate on port 443.
- **Any stored `Content-Encoding`.** `transport.Request` needs a way to return a body without looking at its coding.
- **Session tokens, instance roles and `~/.aws`.** Rust had none of them. `auth.Lease` returns one secret, so a session token needs a change there.
- **Objects above 64 MiB**, multipart uploads, and streaming to or from a file.
- **`probe_ready`** (`GET /`): it needs the right to list all buckets, and `check` is more exact.
- **A launcher grant on a descriptor** as the local commands have. The account's own limits are the authority here.
- **The operator index** has no entries for `noko storage s3`; the help slice owns it.
- **Linux and Windows**: the connector base reports Unsupported.

## Gekko gaps

None. This slice has no window, drawing or native input. Duplicated code between Emaki and Bukko was not looked at. In Noko, `write_json_string` now exists in `connectors/google/cli.odin` and in this package; a connector must not import another connector for it, and a shared home belongs to the later common pass.

## 14. Implementation steps

Work through them in order. Do not edit `vendor/`, `odin/storage`, `odin/cmd/noko-storage`, `odin/connectors/{transport,auth,secret,registry}`, `flowplan`, `flowrun`, `runhost`, `runstore` or `planhost`.

0. Read `shared/odin-safety/SKILL.md` and sections 2 to 6 and 8 of `GUIDE.md`. The type check and `deps.py` on any package that imports the transport need the prepared TLS source; without it both stop at `tls_gate.odin` with a missing path, as `deps.py odin/cmd/noko` did during the design. If `vendor/odin-http-client/.raven/tls` is missing, run `mise exec -- python3 -B vendor/odin-http-client/scripts/prepare_tls.py` once. It copies and patches text, compiles nothing, and writes only to the ignored Raven output.
1. **`s3.odin`.** Constants and types of section 5. `right_of(verb)`: Check, Get, Head and List need Read, Put needs Write, Delete needs Delete. `key_ok`, `prefix_ok`, `dot_free` (walk the segments between slashes), `etag_ok`, `admit(a: Account, r: ^Request, list_prefix: string) -> Status` returning Usage for a malformed name and Not_Allowed for a right or prefix, `range_ok`, `Reason`, `Answer`, `classify`, `exit_of`, `message(st) -> string`. Write each switch without a default so that a new value does not compile. Put `prefix_open`, `loss_hidden` and `range_unchecked` behind `when MUTANT == ...`; keep the shipped branch first to read.
2. **`account.odin`.** `endpoint_parse(text) -> (clean, host: string, ok: bool)` borrowing the text. `account_ok`. `account_encode(a, allocator) -> (subject, scopes: string, st: Status)`. `account_decode(subject, scopes) -> (Account, bool)` borrowing both and re-encoding into two stack buffers of 2048 bytes for the comparison; give both one bounded writer so that there is one formatter. `credential_parse(data) -> (key_id: string, private: secret.Secret, st: Status)` with both results owned by the caller and made before the arena is zeroed. `Opened`, `account_open`, `opened_destroy`, `status_of(auth.Status)`.
3. **`wire.odin`.** `url_build(a, key, query, allocator)`, `list_query`, `Signed`, `signed_make(out: ^Signed, ...) -> Status`, `signed_destroy`. Take the credential value from the `authorization` header into a 1024 byte stack buffer, dropping spaces after the algorithm word; the longest value is below 500 bytes, and a value that does not fit is Bad_Response. Fields: `[8]http.Field`, at most five used. `reason_of(status, body)`, `content_range`, `page_check`, `cursor_seal`, `cursor_open` with `cursor_unbound`. Release `sigv4.Buf`, `Signed_Head`, `s3xml` results and outcomes on every path. Map `sigv4.Error.Allocation` and `s3xml.Failure.Allocation` to Memory.
4. **`ops.odin`.** `Call`, `call_send(call: ^Call, env, ...) -> Answer`, `call_close`. `Call` holds `hosts: [1]string` for the client. One `send` for all verbs with the table of section 7. Then the six operations, `login`, `accounts`, `logout` and `run` in the order of section 8. Convert `len` to `u64` before comparing with `u64` values.
5. **`cli.odin`.** `USAGE`, `parse` with an option table and the allowed options per verb as in `odin/connectors/google/cli.odin`. `Text`, `text_put`, `text_json` (escape `"`, `\`, every byte below 0x20 and 0x7f; pass other UTF-8), `text_u64`. `write_error` builds its line in a stack buffer so that it also works without memory.
6. **`s3_test.odin`.** The twelve tests with the values of section 11. The failing allocator wraps `context.allocator`, counts requests, and returns `.Out_Of_Memory` from request N on. Resizes count too.
7. **`odin/cmd/noko/storage_s3_darwin.odin` and `main.odin`.** As section 8. The route goes directly before the `storage` route:
   ```odin
   	if len(args) >= 3 && args[1] == "storage" && args[2] == "s3" {
   		os.exit(storage_s3_main(args[3:]))
   	}
   ```
8. **Help line.** In `odin/storagecli/parse.odin:77` and `odin/operator/tests/check.py:1916` replace `Live S3 is not reachable. The caller must hand over two open descriptors.` with `For a bucket on an S3 service see noko storage s3 --help. The caller must hand over two open descriptors.`
9. **Driver.** Base it on `tests/google_auth/driver/main.odin`. Configuration file: `root`, `roots`, `grants`, `args`, `now` (0 means the real clock), `cancel_file`. Standard input goes to `Env.input` unchanged. `connect` opens the client with the given hosts and the setup, whose `sleep` returns at once. For a cancel, a thread waits until `cancel_file` exists and then calls `transport.cancel`; it reads globals only, its handle is checked, and `main` joins it unless the process exits first. It imports the package under test and nothing from `odin/cmd`.
10. **`check.py`.** Take `Run`, `Case`, `run_cases`, `require`, `equal`, `scan` and the `source` and `run` entry points from `tests/google_auth/check.py` as a pattern. Use `Pki` with `domain="s3.fixture.test"`. Subclass `Server` and replace `_answer`: call the script once, and send `raw` bytes when the answer has them. This is needed because `Server` adds `Content-Length` to every reply and the pinned client refuses it on 204. HEAD replies have the length of the object and no body. The signature check rebuilds the canonical request from the raw path and header list and compares the declared `x-amz-content-sha256` with the received body.
11. **`mutants.py`.** As `tests/google_auth/mutants.py`, with `S3_MUTANT` and the table of section 11. `shipped` is not in its cases.
12. **`mise.toml`.** The task of section 12 and the entry in `[tasks.test]`. Nothing else.
13. **Documents.** `ODIN-PACKAGES.md`: one paragraph after `connectors/web`. The guide: in "Not there yet", say that S3 has its own login and no family row, and why. Set the status at the top of this file, and add a section "Differences from this design" for whatever changed.
14. **Checks.** `mise exec -- odin check odin/connectors/s3 -vet -no-entry-point`, the same for the driver and `odin/cmd/noko` without the last flag, then the type check script and `odin-safety/check.py --base a7b0d28bbd318f084929d665c3460d527815c80e`. Trace each unit test and each case by hand once. Write `notes/noko-s3-live/implementation.md`: every test, case, mutant and the task is NOT RUN.

Most likely to need attention in the build phase: the test and case counts, whether each mutant fails only its case, the reply framing of the Python server, and the time of the 64 MiB case with `-o:none`.

## 15. Differences from this design

- `Status` has one more value, `Input_Failed` (exit 1, `INPUT`): a failed read of standard input had no truthful status.
- `list_prefix_ok`, `delimiter_ok`, `account_prefix_ok`, `number`, `limits_of` and `page_read` are named procedures of the package, not parts of the procedures sketched in section 14.
- `url_build` also takes the endpoint host, for the 8000 byte rule on path and query.
- The command reserves the size of a redirected body file once, and refuses a larger one before reading it.
- The mutation controls are constant conditions, so that a mutant build still passes `-vet`.
- The loopback case list has 17 cases, as section 11 names them.

Nothing was run: no unit test (12), no loopback case (17), no mutant (4) and not the task.
