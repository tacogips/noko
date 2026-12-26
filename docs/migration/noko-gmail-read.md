# Noko Gmail reads

Design for slice `noko-gmail-read` (audit item N34), base commit `a7b0d28`. Rust reference: `3c7ee38`, read with `git show`.

Status: implemented and type checked (`odin check`). Nothing has been built, tested or run, and nothing was checked against Google. The gate `mise run verify:gmail-read` is open. Section 2 describes the base commit.

## 1. Outcome

`noko gmail` reads the real mailbox of an account that was signed in with `noko google auth login`. It can also collect the mail of one search into a local database, continue after an interruption, and summarize the collected mail offline.

It never sends, changes or deletes mail.

### User journeys

1. **First read.** After the sign-in, `noko gmail messages search --q "from:bank"` prints ids. `noko gmail message get --id ID` prints one message. `--account` is optional and defaults to `google-personal`, as in Rust.
2. **Not signed in.** The command exits 3 and stderr says `There is no Google sign-in for "work". Run: noko google auth login --account work --service gmail:reader`. Nothing is sent.
3. **A long collection.** `noko gmail collect --q "after:2026/12/01"` runs for several minutes. The token expires in the middle and is renewed without the user noticing. Ctrl-C keeps the finished pages, and `noko gmail resume --q ...` continues.
4. **Another mailbox under the same name.** The user signs in again as `work` but picks a different Google user. `collect` and `resume` refuse, so mail of two people never mixes in one collection.
5. **Save an attachment.** `noko gmail attachment get --message M --id A --save ./invoice.pdf` writes a private file and never replaces an existing one.
6. **Offline.** `noko gmail digest --q ...` needs neither a network nor a sign-in.

## 2. Verified current gap

| Fact | Where |
| --- | --- |
| The shipped command has no context and no transport, so every route is refused | `odin/cmd/noko/main.odin:667-671`; `odin/connectors/gmail/run_darwin.odin:414-418` |
| The engine is there: parser, admission, masks, projections, attachment decoder, page transition, SQLite store, durable budget | `gmail.odin`, `routes.odin`, `project.odin`, `attach.odin`, `collection.odin`, `store_darwin.odin` |
| `Env` already takes a client and a bearer; two test drivers use it | `run_darwin.odin:23-35`; `tests/google_auth/driver/main.odin:205`; `tests/connector_base/driver/main.odin:448` |
| `google.lease` returns a token and renews it. The guide says what to do on 401 | `odin/connectors/google/google.odin`; `docs/migration/noko-connector-guide.md:120-131` |
| `gmail` may not import `auth`, and the shipped tree may not name `Test_Setup` | `verify:connector-base`; `tests/connector_base/check.py`, `source_rules` |
| The bearer is fixed for a whole run, and a 401 ends the run | `run_darwin.odin:49`, `:107`, `:123` |
| A run stops after 30 s and a request after 5 s without data. A page is committed only when all of its messages were read, so a slow page can never finish | `run_darwin.odin:19-20`, `:94`, `:309`, `:343`, `:368` |
| Cancellation exists only as a fixture counter | `run_darwin.odin:271` |

### What only real mail shows

The engine was tested with short synthetic ids. These defects would stop real use and belong to this slice:

| Defect | Where | Repair |
| --- | --- | --- |
| An attachment id may have 128 characters at most. Real ones are several hundred long, and Rust sets no limit | `attach.odin`, `read_part`; `routes.odin`, `attachment_target`; `gmail.odin:250` | Own limit of 2,048 |
| A mail that consists of one file has the root part id `""`. It is refused, and so is every collection that contains it | `attach.odin`, `read_part`; `collection.odin:305` | Accept `""` for the root |
| One odd filename or MIME type refuses the whole page forever | `attach.odin`, `read_part` | Shorten or drop the value |
| A message without `snippet` is refused | `project.odin`, `message_fields` | Read it as `""` |

### The audit note, corrected

The note names Rust `read`, `ingest` and `mailbox`. In Rust, `ingest` is `messages.import` and `messages.insert`, and `mailbox` changes labels, trash and deletion. **All of those are writes.** The reads are in `crates/plugins/gmail/cli/src/{lib,catalog}.rs`; Rust `read` only inspects attachments. This slice does the reads and the local collection. The writes need other scopes and a permission of their own; section 12 lists them.

## 3. Rust and this design

| Topic | Rust at `3c7ee38` | Here |
| --- | --- | --- |
| Message | `id`, `threadId`, `snippet` | Same |
| Profile | Whole answer | `emailAddress`, `messagesTotal`, `threadsTotal`, `historyId` |
| Labels | Whole answer | `id`, `name`, `type`, `messageListVisibility`, `labelListVisibility`, `color` |
| Thread | `id`, `historyId`, `snippet`, messages with `id`, `threadId`, `snippet` | Same |
| Threads | Whole answer | `threads` with `id`, `snippet`, `historyId`; `nextPageToken`, `resultSizeEstimate` |
| Page size, query | 1 to 100; 4,096 bytes | Same. Today the query limit is 1,024 |
| Request timeout | 30 s in all | 30 s for connect, head and idle; 120 s in all, because an attachment may have 20 MB |
| Sign-in missing | Exit 3 | Exit 3 |

Deliberate differences:

1. **Masks.** Each request names its fields, so headers and bodies are never downloaded.
2. **Absent fields are left out.** Rust prints `null`.
3. **Attachment bytes never go to stdout.** Rust prints base64. Here `--save` writes the decoded file; without it the command prints identity and size.
4. **One retry after 401** with a renewed token. Rust fails.
5. **403 because of a rate limit is `http`, not `auth`.** Signing in again would not help.
6. **An attachment above 15,000,000 bytes is refused.** That is Rust's inspection limit; Rust's raw answer allowed 32 MiB of base64.
7. **`collect`, `resume` and `digest`** have no working Rust counterpart. Their format is the existing one.

## 4. Invariants

- **M1.** Only GET requests, only to `gmail.googleapis.com`, and the bearer goes to no other host.
- **M2.** Without a usable sign-in for `gmail:reader`, no request goes to Gmail and no folder or database is created.
- **M3.** A request is repeated at most once, only after a 401, and only with a renewed token. A 403 never renews and never repeats.
- **M4.** In a collection, each request, including a repeat and the profile read, has its own committed reservation before it leaves.
- **M5.** A bearer is read from `Env` after the renewal and before each attempt. No copy outlives a renewal.
- **M6.** A page is committed only if every response in it was served by a token whose mailbox is the one bound to the account name. When the mailbox check itself renews the token, the earlier response was never proved: it is dropped and the run stops as `stale`.
- **M7.** Ctrl-C and SIGTERM stop the current request. Committed pages stay.
- **M8.** `--save` creates a new 0600 file with exactly the stated number of bytes, or leaves nothing under that name. It never replaces or removes another writer's file. A kill during the write can leave a private `.part` folder beside the target.
- **M9.** No token appears in stdout, stderr, arguments or the database. An answer that echoes the token of its own request, as written or with JSON escapes, or inside decoded attachment text, is refused.
- **M10.** `digest` opens neither the credential store nor a connection.
- **M11.** The fixture configuration behaves as before when the new `Env` fields are zero.

## 5. Packages and public API

```
odin/cmd/noko/gmail_darwin.odin    HOME, signals, stores, two HTTPS clients
        |
odin/connectors/gmailcli           sign-in, renewal, grants, messages
        |                    |
odin/connectors/gmail    odin/connectors/google -> auth, transport, secret
```

`gmailcli` is a new package because `gmail` may not import `auth` and `google` may not import `gmail`. It imports `gmail`, `google`, `auth`, `transport` and `core`. It does not import `approot`, `registry` or `odin/cmd`. The connector base needs **no change**, and `registry/family_gmail.odin` already lists the 11 operations.

### `odin/connectors/gmail`

```odin
MAX_TEXT          :: 4096     // was 1024
MAX_ATTACHMENT_ID :: 2048
MAX_ERROR_BODY    :: 16 * 1024
MAX_SAVE_PATH     :: 1023

// gmail.odin
Request :: struct { /* existing fields */ save: string } // borrowed; only attachment get
Reason  :: enum u8 {None, Rate, Api_Disabled, Scope, Other_Mailbox, Already_Collected, Not_Collected, File_Exists, File_Failed}
valid_attachment_id :: proc(s: string) -> bool                  // alphabet of valid_id, 1 to 2,048
write_failure       :: proc(b: ^strings.Builder, st: Status) -> int // {"ok":false,"status":"..."}\n and the exit code
reason_of_body      :: proc(status: int, body: []u8) -> Reason  // pure

// run_darwin.odin, added at the end of Env
renew:        proc(env: ^Env, rejected: bool) -> Status, // nil: the bearer is fixed
user:         rawptr,            // for renew, owned by the host
renewals:     int,               // counts new bearers; written by renew
cancel:       ^transport.Cancel, // owned by the host, may be nil
invocation:   time.Duration,     // 0: INVOCATION_LIMIT
request:      time.Duration,     // 0: REQUEST_LIMIT
bind_mailbox: bool,              // a collection checks the mailbox
http:         int,               // status of the last answer, 0 if none
reason:       Reason,            // why the last failure happened, if known

// project.odin / routes.odin
Profile :: struct {address: string, messages, threads: int, history: string, has_address, has_history: bool} // borrowed from the parsed value
profile_fields :: proc(o: json.Object) -> (Profile, Status)

// store_darwin.odin
store_bind_mailbox :: proc(s: ^Store, account, address: string) -> Status // Ok, Denied (another address), Storage

// save_darwin.odin, new
save_absent :: proc(path: string) -> bool
save_new    :: proc(path: string, data: []u8) -> (st: Status, reason: Reason)
```

`execute` keeps its signature. `process_main` is removed from `run_darwin.odin` and `run_other.odin`, because nothing calls it any more. `run` stays for the test drivers.

### `odin/connectors/gmailcli` (package `connector_gmailcli`)

All files are `#+build darwin`, like the engine's `Env`.

```odin
NEED      :: google.Need{.Gmail, .Reader}
PRINCIPAL :: "google"
USAGE     :: "..."

Host :: struct {
	google:     ^google.Env,       // store, client for oauth2.googleapis.com, clock, cancel
	client:     ^transport.Client, // for gmail.googleapis.com
	folder:     proc(ctx: rawptr, create: bool) -> (path: string, found, ok: bool), // private folder of gmail.db
	ctx:        rawptr,
	invocation: time.Duration, // 10 min in the shipped host
	request:    time.Duration, // 30 s
}

request_of  :: proc(args: []string) -> (gmail.Request, gmail.Status) // adds the default account
status_of   :: proc(st: google.Status) -> gmail.Status
explain     :: proc(b: ^strings.Builder, st: gmail.Status, signin: google.Status, req: gmail.Request, http: int, reason: gmail.Reason)
run         :: proc(h: ^Host, req: gmail.Request, out, err: ^strings.Builder) -> int
```

The shim calls `request_of` first, so help and bad arguments touch nothing.

`request_of` calls `gmail.parse(args)`. Only if that gives `.Invalid`, it parses again with `--account google-personal` appended and keeps the second result if it is `.Ok`. An `--account` that is present makes the second attempt a duplicate, so it can never be overridden. A final account must also pass `auth.valid_name`.

## 6. Behaviour

### 6.1 Sign-in and renewal

```odin
@(private)
Session :: struct {
	host:    ^Host,        // lifetime: borrowed from run's caller
	account: string,       // lifetime: borrowed from the arguments
	lease:   auth.Lease,   // owned; destroyed at the end of run
	signin:  google.Status, // last failure
}
```

`renew(env, rejected)`:

1. If `rejected` is false, a lease is held, and `expires_at` is 0 or more than `auth.EXPIRY_MARGIN` seconds away: return `.Ok`. This is the usual path and reads no file.
2. Call `google.lease(host.google, account, NEED, held generation if rejected else 0)`.
3. On failure destroy the returned lease, store the status in `signin` and return `status_of`. The old lease stays valid memory.
4. On success destroy the old lease, store the new one, set `env.bearer = lease.access` and add 1 to `env.renewals`.

`run` calls it once before `gmail.execute`. That is the sign-in check, so **M2** holds before the folder is created. `google.Env`, the clients and `Session` outlive `execute`.

| `google.Status` | `gmail.Status` | Exit |
| --- | --- | --- |
| `Not_Signed_In`, `Sign_In_Again`, `Revoked`, `Scope_Missing` | `denied` | 3 |
| `Network`, `Service_Failed`, `Bad_Response`, `Busy`, `Timed_Out` | `transport` | 5 |
| `Client_Refused` | `auth` | 5 |
| `Cancelled` | `cancelled` | 6 |
| everything else | `storage` | 5 |

Grants are built per request in a fixed array: the requested operation, plus `Messages_List` and `Message_Get` for `Collect` and `Resume`. All have `readonly = true` and `expires = max(i64)`; the token's own expiry is handled by `renew`. Only `Digest` has `store_read`, only `Collect` and `Resume` have `store_write`.

### 6.2 `fetch`

The present body becomes `fetch_once`. `fetch` keeps its signature and is `fetch_with` with a consumer that copies the body. `fetch_with` gives the body of a 200 to its consumer while the response is alive, without a copy; `draft forward` and `send forward` project the raw original that way, parsing it in an arena of its own that is gone before the message is built. The hosts of a family are looked up once per `Env`, that is once per command (`endpoint`); a missing family or one without a host for the token sends nothing and is not remembered. The loop:

```odin
for attempt in 0 ..< 2 {
	if env.renew != nil {
		if rst := env.renew(env, attempt == 1); rst != .Ok {return nil, rst}
	}
	body, st = fetch_once(env, target, cap, allocator, exact, ledger)
	if st != .Auth || env.http != 401 || env.renew == nil {return}
}
return
```

Changes in `fetch_once`:

- Set `env.http = 0` and `env.reason = .None` first. Return `.Cancelled` before the reservation if the flag is set.
- Read `env.bearer` here and nowhere else (**M5**).
- Pass `env.cancel`. Use `env.request` for connect, head and idle if it is not 0.
- `error_body = MAX_ERROR_BODY`. An error body is charged as received, as today, so one failed request can exceed its reservation by at most 16 KiB.
- Store the status in `env.http` on both paths. On an answer that is not 200, call `reason_of_body`.
- Failure order after settling: `Cancelled`, `Timeout`, 401 or 403 as `.Auth`, any other status of 400 or more as `.Http`, then the existing cases. `Rate_Limited` or 429 also sets `.Rate`.
- An answered 403 with reason `.Rate` is `.Http`.

`reason_of_body` searches the body for fixed words: `rateLimitExceeded`, `userRateLimitExceeded`, `dailyLimitExceeded`, `quotaExceeded` give `Rate`; `accessNotConfigured`, `SERVICE_DISABLED` give `Api_Disabled`; `insufficientPermissions`, `ACCESS_TOKEN_SCOPE_INSUFFICIENT` give `Scope`. Status 429 is always `Rate`. The body is never printed.

### 6.3 Collection

- `cancelled_at` is also true when `env.cancel` is set (`sync.atomic_load(&env.cancel.flag) != 0`).
- Both deadline checks use `env.invocation` if it is not 0.
- `store_create` returning `.Invalid` sets `Already_Collected`. A `resume` or `digest` that finds nothing sets `Not_Collected`.
- **Mailbox.** `run_collect` keeps `bound := -1`. `bind_current` returns `.Ok` at once if `!env.bind_mailbox || bound == env.renewals`. Otherwise it fetches the profile **with the ledger**, requires an address, calls `store_bind_mailbox`, and sets `bound = env.renewals` *after* the fetch, because the answer belongs to the token of the last attempt. It is called at the start of each page, after the cancel check, and after every list, detail and part response before its bytes are used (`fetch_bound`). `.Denied` sets `Other_Mailbox`.
- A finished collection does not enter the loop and needs no profile.
- **Scratch memory.** `execute` uses temporary memory of its own and never resets the caller's. A collection keeps what a page stages in one arena, released after that page's commit or reconciliation, and each profile, list, detail and part read in another, released with the read. The key, the ledger and the committed collection are outside both.

New table, created by the same `SCHEMA` string:

```sql
CREATE TABLE IF NOT EXISTS mailboxes(account TEXT PRIMARY KEY, address TEXT NOT NULL);
```

`store_bind_mailbox` runs `INSERT OR IGNORE`, then reads the row and compares. The first writer wins, also between two processes. The address is stored in lower case. `SCHEMA_VERSION` stays 1: the change only adds a table, and no shipped build could create a database before.

A refused `collect` leaves an empty head, as any failed first page does today. After signing in with the right mailbox, `resume` continues it. The message says so.

### 6.4 Real mail

- `parse`: `--id` uses `valid_attachment_id` for `attachment get` and `valid_id` otherwise. `attachment_target` and `read_part` use it too.
- `read_part` gets a parameter `root: bool` (true at depth 0). For the root, a `partId` that is absent or `""` is accepted. For children the rule is unchanged. The key of a root file without an id is `"p."`.
- `attachments_valid` no longer refuses an empty `part`.
- New private `clean_name(s) -> string` returns a slice: cut at the first NUL, then at 255 bytes on a rune boundary. It runs before the test for an empty name. Invalid UTF-8 stays refused.
- A MIME type that is too long or has a byte outside `0x21..0x7e` becomes `""`, so the part is recorded and not downloaded. A value that is not a string stays refused.
- `message_fields`: an absent `snippet` is `""`. A `snippet` that is not a string stays refused.
- `scan_envelope` accepts up to two `\u003d` (either case of `d`) at the very end of `data` and drops them. Any other escape stays refused. Some Google services write `=` this way; whether Gmail does is not known.

### 6.5 Masks and output

| Read | Mask |
| --- | --- |
| Profile | `emailAddress,messagesTotal,threadsTotal,historyId` |
| Labels | `labels(id,name,type,messageListVisibility,labelListVisibility,color(textColor,backgroundColor))` |
| Thread | `id,historyId,snippet,messages(id,threadId,snippet)` with `format=minimal` |
| Threads | `threads(id,snippet,historyId),nextPageToken,resultSizeEstimate` |

Fields are printed in mask order. A new field that is absent is left out; the fields required today stay required. A present value must be valid, else `bad_response`:

- `historyId`: a string of 1 to 20 digits.
- `emailAddress`: 3 to 254 bytes, 0x21 to 0x7e, exactly one `@`.
- `type` and both visibilities: 1 to 64 ASCII letters or `_`.
- Colours: `#` and 6 hexadecimal digits. `color` without either value is left out.
- `snippet`: valid UTF-8 within the body limit.
- `resultSizeEstimate`: 0 to `MAX_COUNT`.

The rule "the address is never selected" ends here. It is the user's own address, Rust prints it, and M6 needs it.

### 6.6 `--save`

`--save` is slot 6 of the parser (`seen` becomes `[7]bool`) and belongs to `attachment get` only. The value has 1 to 1,023 bytes, is valid UTF-8 and has no control byte.

1. `save_absent` uses `lstat`; if something is there, return `.Invalid` with `File_Exists` before any request.
2. Fetch as today, then `decode_envelope`. It gets two more parameters: `want_size = -1` skips the comparison with the message detail, and `keep := MAX_TEXT_PREFIX` is raised to `MAX_ATTACHMENT`. Check the result of its `make`.
3. `save_new` calls `transport.save_exclusive`. It writes a file (mode 0600) in a new private staging folder (mode 0700) inside the pinned parent folder, in a loop that handles `EINTR` and short writes, calls `fsync` and `close`, and only then renames it with `RENAME_EXCL`. An existing name gives `File_Exists`. The file is published or removed only while its name still leads to the created inode, so a substitute is neither published nor removed. After any failure only that file and its empty folder are removed and the result is `.Storage` with `File_Failed`. A folder that cannot be synced after the rename keeps the file and reports `File_Unsynced`.
4. Output: the usual fields plus `"path"` as given.

A file system without exclusive rename, such as exFAT, refuses the save. Writing in place under the final name could leave a short file there, and removing it after a failure could remove another writer's file.

### 6.7 Messages

stdout keeps one JSON line. A failure that needs an explanation adds exactly one line on stderr, starting with `noko gmail: `. Refusals of the parser (`invalid`, `missing`, `denied` for `send` and the like) print nothing there, as today.

| Case | Text |
| --- | --- |
| A sign-in status | The text of `google.message` with `NEED` |
| 401 after the renewal | `Gmail refused the sign-in of "A". Run: noko google auth login --account A --service gmail:reader` |
| `Scope` | `The sign-in of "A" does not allow reading mail. Run: ` and the same command |
| `Api_Disabled` | `The Gmail API is not enabled in your Google Cloud project. Enable it in the console, then try again.` |
| `Rate` | `Gmail limits the requests right now. Try again later.` and for `collect`/`resume` ` Use resume to continue.` |
| `Other_Mailbox` | `"A" now signs in to another mailbox than the one collected before. Sign in to the earlier one, then use resume, or use another --account.` |
| `Already_Collected` | `This search was collected before. Use resume or digest, or change --q, for example with after:2026/12/01.` |
| `Not_Collected` | `This search was not collected yet. Use collect.` |
| `File_Exists`, `File_Failed` | `PATH exists already. Nothing was changed.` / `PATH could not be written.` |
| `cancelled`, `timeout`, `transport`, `limit` in `collect`/`resume` | One fixed sentence that finished pages are kept, and `Use resume to continue.` For `limit`: `Use a narrower --q.` |

The path in a message is written as a JSON string, so control bytes cannot reach the terminal.

## 7. Ownership and failure paths

| Object | Owner | Released |
| --- | --- | --- |
| Credential store, both clients, signal flag | `gmail_main` (the flag is a file-level variable) | `defer` in `gmail_main`; the flag lives as long as the process |
| Lease and its secret | `Session` in `run` | On each successful renewal and at the end of `run` |
| `env.bearer` | Borrowed from `Session.lease` | Never freed by `gmail` |
| Folder path | The host, not in the temporary allocator | After `run` |
| Decoded attachment | `run_route`, `context.allocator` | After `save_new` |

`gmail.execute` ends with `free_all(context.temp_allocator)`. Nothing that `run` uses afterwards may come from that allocator. The slice of arguments with the default account is only needed inside `request_of`; the strings themselves are static or belong to `os.args`.

There is no new thread. The signal handler calls only `transport.cancel`, which is an atomic store.

`gmail_main` in order: parse; help; `native_ignore_sigpipe`; `approot.open_explained(home, .App, false)`; `auth.open(<app>/credentials, false)`, where `Absent` leaves the store closed so that `google.lease` answers `Not_Signed_In`; signals; two `transport.client_open` calls with the hosts of `registry.find("google")` and `registry.find("gmail")`; `gmailcli.run`; print. An unusable folder gives `storage`, exit 5 and one line naming the folder. For `digest` it skips the credential store, the signals and the clients.

The folder is `<HOME>/.noko/nokoapp/gmail`. The callback opens the app folder through `approot`, then uses `mkdirat` (0700, only with `create`), `openat` with `O_NOFOLLOW|O_DIRECTORY`, and `fstat`: this user's, exactly mode 0700. It is written in the shim, so `approot` does not change. SQLite may create `gmail.db` as 0644; the folder keeps others out.

## 8. Files

| File | Change |
| --- | --- |
| `odin/connectors/gmailcli/{gmailcli,messages}.odin`, `gmailcli_test.odin` | New |
| `odin/cmd/noko/gmail_darwin.odin` | New, `gmail_main` |
| `odin/cmd/noko/main.odin` | Remove the `gmail` import, call `gmail_main`, correct the comment |
| `odin/connectors/gmail/save_darwin.odin`, `real_mail_test.odin` | New |
| `odin/connectors/gmail/{gmail,project,routes,attach,collection,store_darwin,run_darwin,run_other}.odin` | Section 6 |
| `odin/connectors/gmail/{gmail,routes,attach,collect}_test.odin` | Expectations named in section 10 |
| `tests/gmail/{check,cli_check}.py` | Route rule, counts, masks, outputs |
| `tests/gmail_read/{driver/main.odin,check.py,mutants.py}` | New |
| `mise.toml` | The new task and one name in `[tasks.test]` |
| `docs/migration/noko-connector-guide.md` | "Not there yet": Gmail reads work now |

Not touched: `flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `pkgstore`, `odin/operator`, `connectors/catalog`, `connectors/{transport,auth,secret,registry,google}`, `approot`, `vendor`.

## 9. Lean and Quint

**No new model or proof.** The page transition does not change, so `proofs/Gmail.lean` and `model.qnt` stay as they are and `verify:mail-collection` keeps checking them. Who renews a token among several processes is covered by `odin/connectors/auth/refresh.qnt`. What is new is a loop with a fixed bound of two and one comparison with a stored string. The tests below cover every path of both, so a model would only repeat the code.

## 10. Acceptance tests

### Unit tests

`gmail/real_mail_test.odin`, exactly 6 tests:

| Test | Expectation, derived by hand |
| --- | --- |
| `attachment_ids_have_their_own_limit` | 2,048 accepted and 2,049 refused for `attachment get`; 129 still refused for a message |
| `root_file_is_an_attachment` | Root `partId ""` with a file gives one part with part `""`. A child with `""` is `bad_response` |
| `odd_names_do_not_block` | 254 `a` plus `é` gives 254 bytes; `a\u0000b` gives `a`; `text/ plain` gives `""` and no download |
| `reasons_come_from_fixed_words` | One body per word; 429 with an empty body; unknown words give `None` |
| `mailbox_binds_once` | First address `Ok`; same in capitals `Ok`; another `Denied`; the row is unchanged |
| `save_never_replaces` | New file has exactly the bytes and 0600; an existing file and a link are refused and unchanged; a missing folder leaves nothing |

`gmailcli/gmailcli_test.odin`, exactly 3 tests: the status table of 6.1 for every value of `google.Status`; the default account (absent, present, given twice, `--q --account`, invalid name); one line per message of 6.7, with a path that holds a newline.

Changed expectations: `routes_test` (masks, outputs); `attach_test` lines 149, 167, 169, 170, 171 now succeed with the values of 6.4; `collect_test` "empty part" is now accepted and moves out of the refusal test. Check `detail_projection_survives_allocation_failure` by reading: `clean_name` must not allocate.

`tests/gmail/check.py`: `TEST_FILES` gains `real_mail_test.odin: 6`, `UNIT_COUNT` becomes 56 and 57, the route rule requires one `gmail_main(args[2:])` and one line that names `gmail`.

`tests/gmail/cli_check.py`: new masks and outputs; `missing` succeeds with an empty snippet; shipped `digest` without a store is `invalid`, exit 2. In the shipped section, stderr is one `noko gmail: ` line for a missing sign-in and for that `digest`, and empty for parser refusals. `HOME` is already the scratch directory there; keep it so.

### Process cases

`tests/gmail_read/check.py` follows `tests/google_auth/check.py`: `Pki`, the `Server` of `tests/connector_base/server.py`, one fake Google and one fake Gmail on 127.0.0.1, secrets that start with `canary-`, a scan of all output and files, at most two cases at once, every process waited for. The driver opens the clients with `Test_Setup` and calls `gmailcli.request_of` and `gmailcli.run`. Its clock reads a number from a file, so a server script can move time between two requests. Python decides what was sent.

| Case | Expectation |
| --- | --- |
| `not_signed_in` | No record, other scope, `rejected`, `revoked`: exit 3, the login command on stderr, 0 requests, no `gmail` folder |
| `reads` | Each of the 8 single reads: exact path, query pairs, host and bearer, and exact output, with all fields and with only the required ones |
| `default_account` | Without `--account` the bearer of `google-personal` is used |
| `rejected_token` | Gmail answers 401, then 200: 2 Gmail requests, 1 refresh, second bearer is the new one, exit 0 |
| `rejected_twice` | Always 401: exactly 2 Gmail requests and 1 refresh, `auth`, exit 5 |
| `forbidden_kinds` | 403 with each reason, 403 without a body, 429: 1 request and 0 refreshes each; status and message of 6.7 |
| `expiry_in_collection` | The clock passes the expiry after the first detail: 1 refresh, the collection completes, later requests carry the new bearer |
| `renewal_fails` | The refresh gives `invalid_grant` in page two: `denied`, page one is stored, a new sign-in and `resume` complete |
| `budget` | A collection with one 401: `budgets.requests` equals all Gmail requests, `bytes` all body bytes sent, nothing pending |
| `other_mailbox` | After `collect`, the profile returns another address: a second `collect` with a new `--q` is `denied`, no list request is sent, stored rows are unchanged |
| `mailbox_changes_in_page` | A renewal in page two leads to another address: `denied`, page two is not stored |
| `long_ids` | A 700-character attachment id is collected and can be read with `attachment get` |
| `root_file` | A text mail without parts is collected, and `digest` shows its preview |
| `save_file` | Bytes 0 to 255 three times arrive unchanged, mode 0600; the second run is `invalid`, sends nothing and leaves the file |
| `cancel` | SIGINT during a detail of page two: exit 6 within 10 s, page one stored; `resume` completes |
| `digest_offline` | After a collection, `digest` works with no credential store and both servers closed |
| `noko_cli` | The shipped binary with an empty private HOME: `--help` exit 0; a read exit 3; `digest` exit 2; nothing is created below HOME |

`long_ids` must be the only case with an attachment id above 128 characters, `save_file` the only one that saves onto an existing file, `rejected_token` and `budget` the only ones where a renewal after 401 must succeed.

### Mutation controls

`GMAIL_MUTANT` already exists (`collection.odin:16`). `mutants.py` builds the driver with each value, runs all cases except `noko_cli` with a clean run before and after, and requires that **exactly** these cases fail:

| Mutant | Seeded defect | Must fail |
| --- | --- | --- |
| `renew_never` | `fetch` returns after the first attempt | `budget`, `lease_moves_in_check`, `rejected_token`, `rejected_twice`, `renewal_during_list` |
| `renew_forbidden` | A 403 also renews and repeats | `forbidden_kinds` |
| `mailbox_unbound` | `store_bind_mailbox` returns `.Ok` without comparing | `mailbox_changes_in_page`, `other_mailbox` |
| `short_attachment_id` | `valid_attachment_id` uses `MAX_ID` | `long_ids` |
| `save_replaces` | No `save_absent`, and the rename replaces | `save_file` |
| `lease_unchecked` | A response stays usable after the mailbox check renewed the token | `lease_moves_in_check` |
| `echo_passed` | An echoed token is not refused | `echoed_token` |
| `depth_masked` | The mask does not ask for children below level six | `mime_depth` |

## 11. The mise task

Add `"verify:gmail-read"` after `"verify:web-fetch"` in `[tasks.test]`, and this block after `[tasks."verify:web-fetch"]`:

```toml
[tasks."verify:gmail-read"]
description = "Verify noko gmail reads: package boundaries, unit tests, loopback reads, renewal, collection and saving over TLS, the real CLI without a sign-in, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/connectors/gmailcli --require odin/connectors/gmail --require odin/connectors/google --require odin/connectors/auth --forbid odin/approot --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
python -B "$deps" odin/connectors/gmail --forbid odin/connectors/auth --forbid odin/connectors/google --forbid odin/cmd
python -B "$deps" odin/cmd/noko --require odin/connectors/gmailcli
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in gmail:56 gmailcli:3; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$d/$mode/$package-fixture.XXXXXXXX")
    out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  odin build tests/gmail_read/driver -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko -vet -vet-packages:main,connector_gmailcli,gmail -o:"$mode" -out:"$d/$mode/noko"
  python -B tests/gmail_read/check.py run "$d/$mode/driver" "$d/$mode/noko" "$d/$mode/run"
done
python -B tests/gmail_read/mutants.py "$d/mutants"
'''
```

## 12. Left open

- **Mailbox changes** (labels, trash, delete, batch forms) and **`import`/`insert`**. They need `gmail.modify` or `mail.google.com` and an explicit permission for each kind of change. Proposal: with or directly after N35.
- **Drafts and sending** (N35).
- **Collecting a finished search again.** The workaround is a date in `--q`.
- **A mail with more than 200 parts or a part list above 1 MiB** stops a collection with `limit`. The workaround is a narrower `--q`.
- **An attachment whose envelope contradicts the message** still refuses its page. `verify:mail-collection` requires that today.
- Limits per collection stay: 1,000 references, 100 pages, 4,096 requests, 64 MiB.
- Reading PDF text, use from workflow steps, Linux and Windows.
- **Very long searches.** The HTTP client allows a request line of 8 KiB. A `--q` or `--after` near 4,096 bytes that needs much percent encoding ends with `limit`.
- **Large digests.** The output cap of 1 MiB stays. A large collection with many previews ends `digest` with `limit`.
- `noko gmail` is not in the root help, like `noko google`; two existing gates check the root help.

### Only a real account can show

- Consent, and that a lease of `gmail:reader` is accepted by every route.
- Real lengths of ids and page tokens, and whether an attachment id from a listing still works later.
- That Google accepts masks nested six levels deep.
- That `body.size` equals the decoded size, how `data` is padded, and whether `snippet` or `partId` can be absent.
- The real 403 and 429 bodies, quotas, and the time a page of 100 needs.

## 13. Gekko gaps

None. This slice has no GUI and no native drawing code.

## 14. Implementation instructions

Allowed checks in this phase: `odin check PACKAGE -vet [-no-entry-point]` and `typecheck.py`. Everything else is written and recorded as NOT RUN in `notes/implementation.md`.

1. **`gmail.odin`.** Add the constants, `Reason`, `Request.save`, `valid_attachment_id` with the mutant `short_attachment_id`, `write_failure` and slot 6. Refuse `--save` for every other operation. Let `report` use `write_failure`.
2. **`project.odin`, `routes.odin`.** Allow an absent `snippet`. Add `profile_fields`, the masks, validation and output of 6.5. Validate a whole list before writing any of it, as the code does now. Add `reason_of_body`.
3. **`attach.odin`, `collection.odin`.** Make the changes of 6.4, and give `decode_envelope` its two parameters. Existing callers keep their behaviour.
4. **`store_darwin.odin`.** Add the table and `store_bind_mailbox` with the mutant `mailbox_unbound`. Finalize each statement on every path.
5. **`save_darwin.odin`.** Write `save_absent` and `save_new` with the mutant `save_replaces`. Unlink only after this call created the file.
6. **`run_darwin.odin`.** Extend `Env`, split `fetch`, and add cancellation, durations, `bind_current` and the reasons. Put the mutants `renew_never` and `renew_forbidden` in the loop of `fetch`. Extend `run_route` for `--save`. Keep all loopback text after `when FIXTURE {`. Remove `process_main` here and in `run_other.odin`.
7. **Check** `odin/connectors/gmail` with and without `-define:GMAIL_FIXTURE=true`, then the drivers of `tests/gmail`, `tests/google_auth` and `tests/connector_base`. The last two must need no edit.
8. **`gmailcli`.** Write `request_of`, `status_of`, `renew`, `run` and `explain`. In `run`: for `Digest`, skip the sign-in and use `folder(false)`; not found is `.Invalid` with `Not_Collected`. For other operations, renew first, then call `folder(true)` only for `Collect` and `Resume`. Set `bind_mailbox = true`. If `Session.signin` is not `.Ok` after a failure, explain that first.
9. **`gmail_darwin.odin` and `main.odin`.** Follow section 7 and the shape of `google_darwin.odin`. Use file-private names, because the package is `main`. The route is one line: `if len(args) >= 2 && args[1] == "gmail" {os.exit(gmail_main(args[2:]))}`.
10. **Unit tests** of section 10, with the exact counts. Correct the changed expectations and nothing else in those files.
11. **`tests/gmail/check.py` and `cli_check.py`** as in section 10. Do not edit the task `verify:mail-collection`.
12. **`tests/gmail_read`.** Import helpers from `tests/connector_base/server.py` and the `Pki` module. Write every expected value by hand; do not compute it with the code under test. For each mutant, read all cases and confirm that only the named ones can fail.
13. **`mise.toml`** exactly as in section 11, and the paragraph in the connector guide.
14. **Safety.** Add a `// lifetime:` comment to `Session`, `Env.bearer`, `Env.user` and `Env.cancel`. Run `shared/odin-safety/check.py --base a7b0d28bbd318f084929d665c3460d527815c80e` and repair or explain each finding.
15. **`typecheck.py`** last. Record in the notes what needs attention first when tests may run: the renewal loop, `bind_current` before the commit, and the exact sets of failing cases per mutant.
