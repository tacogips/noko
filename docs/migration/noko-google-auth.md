# Noko Google sign-in

Design for slice `noko-google-auth` (audit item N33), base commit `0b53aa4`. Rust reference: `3c7ee38`, read with `git show`.

Status: N33 implemented Google sign-in against loopback test servers. On
2027-01-02 one real-account sign-in, reader access and an explicit refresh
were observed manually (section 13). This addresses the real sign-in
prerequisite only. The gate remains `mise run verify:google-auth`. Section 16
lists implementation differences.

## 1. Outcome

The user signs in to Google once in the browser. Gmail, Docs and Calendar connectors then get tokens for that account through one call, `google.lease`. The user can list accounts, check one, refresh it, forget it locally or revoke it at Google.

At the N33 boundary, the shipped Gmail command still refused reads and
`verify:connector-base` checked that refusal. The later reader slices
connected Gmail (N34), Docs (N36) and Calendar (N38) to `google.lease`.

### User journeys

1. **First sign-in.** The user saves the client file from their own Google Cloud project as `~/.noko/nokoapp/google-client.json` with mode 0600 and runs `noko google auth login`. The browser opens, the user agrees, and the terminal prints the account and its services.
2. **One more service.** `noko google auth login --service calendar:writer` asks for the scopes the account already has plus the new ones.
3. **A missing scope.** A connector asks for Calendar on an account that has only Gmail. The message is: `The Google account "work" has not allowed calendar:reader. Run: noko google auth login --account work --service calendar:reader`.
4. **The grant ended.** The user removed noko in their Google settings. The next refresh reports `Google no longer accepts the sign-in of "work". Run: noko google auth login --account work`. Without a network the message says that Google was not reached, and the sign-in stays.
5. **Revoke.** `noko google auth revoke --account work --confirm-account work` first states what Google answered, then removes the local tokens. If Google was not reached, the tokens stay so that the user can try again.

## 2. Verified current gap

| Fact | Where |
| --- | --- |
| There is no OAuth code. The guide names the gap: no sign-in, no default store location, no command to list or revoke accounts | `docs/migration/noko-connector-guide.md`, "Not there yet" |
| The store keeps subject, scopes, client id, client secret and tokens per service and account, and refreshes under one lock with a second read | `odin/connectors/auth/decide.odin` (`Grant`), `store_darwin.odin` (`attempt_*`, `acquire`) |
| A `.Rejected` refresh becomes a stored state that needs a new sign-in. `.Failed` changes nothing. A revoked grant and a network failure are therefore already separate in the store | `store_darwin.odin`, `attempt_finish` |
| `auth.revoke` removes the tokens even when the remote call failed | `store_darwin.odin`, `revoke`; `tests/connector_base/check.py:405-427` |
| `Refresh_Proc` returns no reason for `.Failed` | `decide.odin`, `Refresh_Result` |
| `transport` sends a POST once unless it has an idempotency key, never puts data in a failure, and reaches loopback only through `Test_Setup` | `transport.odin`, `Request`, `Failure`, `Test_Setup` |
| No file under `odin/connectors` or `odin/cmd` may name `Test_Setup` or `Test_Grant` | `tests/connector_base/check.py`, `source_rules` |
| The shipped Gmail command has no client and no token | `odin/connectors/gmail/run_darwin.odin`, `process_main` |
| The default root is `HOME/.noko/nokoapp`, checked folder by folder | `odin/approot/open_darwin.odin` |

The audit note for N33 is correct. It says "medium: tokens" for the format risk. No format changes here: the existing record version 1 is enough.

### What Rust did

| Topic | Rust at `3c7ee38` | Here |
| --- | --- | --- |
| Flow | Authorization code, PKCE S256 from 32 random bytes, 32-byte state, `access_type=offline`, 300 s (`google-documents/cli/src/auth_flow.rs`, `noko-oauth/src/pkce.rs`) | Same |
| Commands | `auth login`, `status`, `refresh`, `logout`, `revoke` in each Google binary, `--no-browser` (`bins/noko-google-service-auth/src/auth.rs`) | `noko google auth` with the same words, plus `accounts` |
| Scopes | One table per product and role (`noko-google-auth/src/product.rs`) | The rows for Gmail, Docs, Sheets, Drive and Calendar, unchanged |
| Storage | One token per product, role and profile | One record per account with all its scopes. This is what makes one sign-in enough |
| Callback | Literal loopback address, 16 KiB head, 16 connections, 32 bad answers, `iss` checked if present (`callback.rs`, `listener.rs`) | Same |
| Revoke guard | Explicit profile plus exact `--confirm-credential` | Explicit `--account` plus exact `--confirm-account` |
| Default account | `google-personal` | Same |

### Deliberate differences, with the reason

1. **State comparison.** Rust compares with `!=`. Here `crypto.compare_constant_time` is used on 43 bytes.
2. **The URL is not an argument.** Rust runs `/usr/bin/open URL`, and other local users can read arguments. The URL holds the state and the challenge. With both, another user could prepare a code for their own account and deliver it. Here `/usr/bin/osascript` reads `open location "URL"` from standard input, as Python's `webbrowser` module does. The syntax was checked with `osacompile`; nothing was opened.
3. **The code leaves the address bar.** Rust answers in plain text, so `?code=` stays visible. Here a fixed page calls `history.replaceState`.
4. **Desktop client files as Google issues them.** Rust refuses `http://localhost` and needs a redirect with a port, so it refuses the usual Desktop download. Here a Desktop client may list `http://localhost`; noko then uses `http://127.0.0.1:<free port>/`.
5. **Client secret of a Desktop client.** Rust sends an empty value. Here the value from the file is sent when it is present.
6. **`prompt=consent select_account`.** Without it Google can omit the refresh token on a second sign-in, and Rust then fails. It also lets the user choose among several accounts.
7. **Unknown callback parameters are ignored**, as RFC 6749 section 4.1.2 requires. Rust refused the whole answer. A repeated `state`, `code`, `error` or `iss` is still refused.
8. **A partly allowed request is saved.** Rust discards it. Here the granted scopes are stored and the missing services are named.
9. **No secret in the environment.** `NOKO_GOOGLE_SERVICE_OAUTH_CLIENT_PATH` is kept. The `_JSON` and `ACCESS_TOKEN` variants are not.

## 3. Invariants

- **G1.** The listener is bound to `127.0.0.1` only. It accepts one valid answer, then it is closed before the code is exchanged. It is closed on every other exit too.
- **G2.** An answer is valid only with the exact path, one `state` equal to ours in constant time, `iss` absent or `https://accounts.google.com`, and exactly one of `code` and `error`.
- **G3.** State and verifier are 32 random bytes each, new for every sign-in. The verifier appears only in the body of the exchange.
- **G4.** Client id and secret come only from the user's file. No default is in the source.
- **G5.** The stored scopes are the ones Google granted, never the ones requested.
- **G6.** A sign-in never replaces scopes or a revoke that it did not see at its start.
- **G7.** Only `invalid_grant` from the token endpoint ends a sign-in. Every other failure leaves the record as it was.
- **G8.** One process refreshes an account at a time, and a token is refreshed 60 s before it expires (from the base).
- **G9.** Revoke states Google's answer before it changes the local record. It keeps the record unless Google confirmed or no longer knew the token.
- **G10.** Code, state, verifier, token and client secret never appear in standard output, an error, an argument list or a file other than the credential record. The one exception is the sign-in URL with its state, printed on the user's request with `--no-browser`.
- **G11.** After a successful exchange a cancel no longer stops the store step.

## 4. Packages and public API

```
odin/cmd/noko/google_darwin.odin   HOME, environment, signals, client, browser
        |
odin/connectors/google             flow, scopes, messages, command
        |            |
connectors/auth  connectors/transport  -> connectors/secret
```

`google` imports `auth`, `transport`, `secret` and `core` only. `transport.Request.headers` has the element type `http.Field`, which `transport` does not re-export. An untyped literal needs no name for it: `headers = {{"Content-Type", "..."}, {"Accept", "..."}}`. It does not import `registry`, `gmail`, `approot` or `odin/cmd`. The host opens the store and the client and passes both in. No package other than `transport` sees HTTP or TLS.

### `odin/connectors/registry/family_google.odin`

Id `google`, title `Google account`, hosts `oauth2.googleapis.com`, no credential host, header or prefix (secrets travel in the body). Operations: `sign_in`, `refresh` and `revoke`, all `.Write` with scope `oauth2`. The id is also the store's service name.

### `odin/connectors/google`

```odin
package connector_google

MUTANT  :: #config(GOOGLE_MUTANT, "") // empty in every shipped build
SERVICE :: "google"                   // store service name
DEFAULT_ACCOUNT :: "google-personal"
TOKEN_URL  :: "https://oauth2.googleapis.com/token"
REVOKE_URL :: "https://oauth2.googleapis.com/revoke"
AUTH_URL   :: "https://accounts.google.com/o/oauth2/v2/auth"

// services.odin, pure
Service :: enum u8 {Gmail, Docs, Sheets, Drive, Calendar}
Access  :: enum u8 {Reader, Writer, Draft, Sender, Threads, Message_Box}
Need    :: struct {service: Service, access: Access}
scopes_for :: proc(n: Need) -> ([]string, bool)            // static; false for a pair without a row
need_parse :: proc(text: string) -> (Need, bool)           // "calendar" or "gmail:sender"
need_text  :: proc(n: Need, buf: []u8) -> string
allows     :: proc(granted: string, n: Need) -> bool       // granted: scopes separated by spaces
union_scopes :: proc(held: string, needs: []Need, allocator := context.allocator) -> (string, bool) // sorted, no repeats

// client.odin, pure
Client_Config :: struct {
	client_id: string, client_private: secret.Secret, // owned
	port: u16,    // 0: any free port
	path: string, // owned, starts with "/"
}
Client_Error :: enum u8 {None, Malformed, Redirect, Memory}
client_parse   :: proc(data: []u8, out: ^Client_Config) -> Client_Error
client_destroy :: proc(c: ^Client_Config)

// flow.odin, pure
challenge_of   :: proc(verifier: string, out: ^[43]u8)
callback_parse :: proc(head: []u8, path, state: string) -> Callback // value borrowed from head, decoded in place
Callback :: struct {kind: enum u8 {Not_Ours, Invalid, Code, Refused}, value: string}
token_parse    :: proc(status: int, body: []u8, sign_in: bool, out: ^Tokens) -> Token_Result
Tokens :: struct {access, refresh_key: secret.Secret, expires_in: i64, scopes: string} // owned
Token_Result :: enum u8 {Ok, Grant_Refused, Client_Refused, Service_Failed, Bad_Response, Memory}
tokens_destroy :: proc(t: ^Tokens)
may_replace    :: proc(seen, now: Seen) -> bool
Seen :: struct {state: auth.State, generation: u64, scopes: string}

// google.odin
Post_Result :: struct {failed: transport.Code, sent_unknown: bool, status: int, body: []u8, inner: transport.Response}
Env :: struct {
	store:  ^auth.Store,
	client: ^transport.Client,
	cancel: ^transport.Cancel,
	now:    proc(ctx: rawptr) -> i64,                         // Unix seconds
	open:   proc(ctx: rawptr, url: string) -> bool,           // opens the browser; replaced by tests
	say:    proc(ctx: rawptr, line: string),                  // one line for the user, without secrets
	post:   proc(env: ^Env, url: string, form: []u8) -> Post_Result, // nil selects transport
	ctx:    rawptr,
	detail: Token_Result,                                     // why the last refresh failed
}
Sign_In_Options :: struct {account: string, needs: []Need, config: ^Client_Config, no_browser: bool, timeout: time.Duration}
Result :: struct {granted: string, expires_at: i64, missing: []Need} // owned; result_destroy

sign_in :: proc(env: ^Env, o: Sign_In_Options, out: ^Result) -> Status
// The same in steps, so that the replay can interleave two sign-ins.
// Sign_In.port (the bound port) and Sign_In.deadline (monotonic ns) are public; the rest is documented as private.
signin_begin    :: proc(s: ^Sign_In, env: ^Env, o: Sign_In_Options) -> Status
signin_poll     :: proc(s: ^Sign_In, wait: time.Duration) -> (done: bool, st: Status)
signin_exchange :: proc(s: ^Sign_In) -> Status
signin_store    :: proc(s: ^Sign_In, out: ^Result) -> Status
signin_end      :: proc(s: ^Sign_In) // closes and zeroes everything; safe at any step and twice

acquisition :: proc(env: ^Env, account: string, rejected: u64) -> auth.Acquire
lease   :: proc(env: ^Env, account: string, need: Need, rejected: u64 = 0) -> (auth.Lease, Status) // for connectors
refresh :: proc(env: ^Env, account: string) -> Status
logout  :: proc(env: ^Env, account: string) -> Status
revoke  :: proc(env: ^Env, account: string) -> Status
message :: proc(b: ^strings.Builder, st: Status, account: string, needs: []Need)

// cli.odin
Verb :: enum u8 {Help, Login, Accounts, Status, Refresh, Logout, Revoke}
Request :: struct {verb: Verb, account: string, needs: [8]Need, need_count: int, client_file: string, no_browser: bool, timeout: int}
cli_parse :: proc(args: []string) -> (Request, bool) // args after "google"
cli_run   :: proc(env: ^Env, r: ^Request, config: ^Client_Config, out, err: ^strings.Builder) -> int

// browser_darwin.odin
launch :: proc(program: string, url: string) -> bool
```

`Env.post` is the only seam besides the ones above. The replay fills it. The shipped command and the TLS tests leave it nil.

`callback_darwin.odin` holds the listener and `callback_other.odin` its refusing stubs. The same applies to `browser_other.odin`. Elsewhere `signin_begin` returns `.Unsupported`.

### The one change in the base

`auth.revoke` gets a last parameter `keep_on_failure := false`. When it is true and `remote` returned false, the record is left unchanged and the result is `.Remote_Revoke_Failed`. Existing callers and their tests are unaffected. Change `store_darwin.odin` and `auth_other.odin` only.

### Commands

```
noko google auth login    [--account NAME] [--service SERVICE[:ACCESS]]... [--client-file PATH] [--no-browser] [--timeout SECONDS]
noko google auth accounts
noko google auth status   [--account NAME]
noko google auth refresh  [--account NAME]
noko google auth logout   [--account NAME]
noko google auth revoke   --account NAME --confirm-account NAME
```

- `SERVICE`: `gmail`, `docs`, `sheets`, `drive`, `calendar`. `ACCESS` uses the Rust role words: `reader` (default), `writer`, `draft`, `sender`, `threads`, `message-box`.
- `--service` left out: `cli_run` passes no needs, and `signin_begin` asks for the stored scopes of an active or rejected account again. Without such an account, or when its scopes allow no service, `signin_begin` uses `gmail:reader`, `docs:reader` and `calendar:reader` as the needs.
- `--timeout`: 1 to 600, default 300.
- `--name value` and `--name=value` both work. Repeating anything but `--service` is a usage error. At most 8 services.
- Client file: `--client-file`, else `NOKO_GOOGLE_SERVICE_OAUTH_CLIENT_PATH` when not empty, else `HOME/.noko/nokoapp/google-client.json`.
- `accounts` reads the store and contacts nothing. `status` obtains a token as in Rust, so it refreshes when the token is due.
- `refresh` passes the current generation as `rejected`, so it forces one refresh.
- `logout` removes the local tokens only and says that Google still lists noko.

Success is one JSON line on standard output:

```
{"status":"ok","account":"work","services":["calendar:reader","docs:reader","gmail:reader"],"missing":[],"expiresAt":1766700000}
{"accounts":[{"account":"work","state":"ready","services":["gmail:reader"],"expiresAt":1766700000}]}
```

`services` lists every pair that `allows` accepts, sorted. Account states: `ready`, `expired`, `sign_in_again`, `revoked`, `unreadable`. One unreadable record does not hide the others. A record with `expiresAt` 0 never expires and is `ready`.

Failure is one JSON line on standard error, as in Rust: `{"error":{"code":"AUTH_REQUIRED","message":"..."}}`. `Env.say` lines also go to standard error.

| Exit | Code | Status values |
| --- | --- | --- |
| 0 | | `Ok` |
| 1 | `STORE` | `Store_Failed`, `Unsaved`, `Changed`, `Memory`, `Unsupported` |
| 2 | `USAGE` | bad arguments |
| 3 | `CONFIG` | `No_Client`, `Client_Unsafe`, `Client_Invalid`, `Client_Redirect`, `Client_Refused`, `Listen_Failed`, `Browser_Failed` |
| 4 | `AUTH_REQUIRED` | `Not_Signed_In`, `Sign_In_Again`, `Revoked`, `Scope_Missing`, `Denied`, `Consent_Failed`, `Nothing_Granted`, `Code_Refused` |
| 5 | `TEMPORARY` | `Network`, `Service_Failed`, `Bad_Response`, `Timed_Out`, `Busy`, `Too_Many_Answers`, `Revoke_Failed` |
| 6 | | `Partial`: saved, with `"status":"partial"` and `missing` filled on standard output |
| 130 | `CANCELLED` | `Cancelled` |

`Status` is the enum of all names in the last column.

## 5. The flow in detail

### Scope table

Prefix `https://www.googleapis.com/auth/` unless the entry is a full URL.

| Need | Requested | Also satisfied by |
| --- | --- | --- |
| `gmail:reader` | `gmail.readonly` | `gmail.modify`, `https://mail.google.com/` |
| `gmail:draft` | `gmail.readonly gmail.compose` | `gmail.modify`, `https://mail.google.com/` |
| `gmail:sender` | `gmail.readonly gmail.compose gmail.send` | `gmail.modify`, `https://mail.google.com/` |
| `gmail:threads` | `gmail.readonly gmail.modify gmail.insert` | `https://mail.google.com/` |
| `gmail:message-box` | `https://mail.google.com/` | |
| `docs:reader` / `docs:writer` | `documents.readonly` / `documents` | reader: `documents` |
| `sheets:reader` / `sheets:writer` | `spreadsheets.readonly` / `spreadsheets` | reader: `spreadsheets` |
| `drive:reader` / `drive:writer` | `drive.readonly` / `drive.file` | |
| `calendar:reader` | `calendar.events.readonly calendar.calendarlist.readonly calendar.freebusy` | `calendar.events` for the first |
| `calendar:writer` | `calendar.events calendar.calendarlist.readonly calendar.freebusy` | |

`allows` checks each requested scope on its own: it is present, or one of its listed supersets is. `gmail.modify` counts for `gmail.readonly`, `gmail.compose`, `gmail.send` and `gmail.insert`. `allows` says what the token can do. Whether an operation may write stays the connector's own permission check.

### Client file

The host opens it with `O_NOFOLLOW`. It must be an absolute path to a regular file of this user, no group or other mode bits, at most 64 KiB. Otherwise `Client_Unsafe`, with the path and `chmod 600`. A missing file is `No_Client`, with the path and where to get it (Google Cloud console, Credentials, OAuth client, type Desktop app).

`client_parse` accepts exactly one of `installed` and `web`. `auth_uri` must be `https://accounts.google.com/o/oauth2/auth` or `.../o/oauth2/v2/auth`. `token_uri` must be `TOKEN_URL`. `client_id` must be visible ASCII and not empty. `client_secret` is required for `web`. In `redirect_uris`, the first `http://127.0.0.1:PORT/PATH` with a port from 1 to 65535 and without `%`, `?`, `#` and `@` sets port and path. Without one, `installed` uses port 0 and `/`, provided that the list has `http://localhost` or `http://127.0.0.1` with an optional `/`. `web` returns `Redirect`, and the message names the form to register.

### Steps

1. `signin_begin` checks that the store is open, reads the record into `Seen`, and computes two things that `Sign_In` keeps:
   - the **requested scopes**: `union_scopes` of the held scopes and the needs. Held scopes count only for an active or rejected record.
   - the **expected needs**: `o.needs` (or the defaults, see Commands) plus every pair that `allows` accepts for the held scopes.

   It then binds the listener and sets close-on-exec on it. It creates state and verifier and builds the URL. Port in use: `Listen_Failed`. An unreadable record: `Store_Failed`, before the browser opens.
2. URL parameters in this order, percent-encoded by RFC 3986: `client_id`, `redirect_uri`, `response_type=code`, `scope`, `access_type=offline`, `prompt=consent select_account`, `state`, `code_challenge`, `code_challenge_method=S256`.
3. With `no_browser`, `say` prints the URL. Otherwise `env.open`. If that returns false: `Browser_Failed`, and the message suggests `--no-browser`.
4. `signin_poll` waits in slices of at most 50 ms and checks cancel and the monotonic deadline in every slice. At most 16 connections; a new one replaces the oldest. A head is at most 16 KiB and ends with an empty line.
   - A value over 8,192 bytes, or with a byte outside printable ASCII (`scope` may hold spaces), is `Invalid`.
   - Another path: 404, not counted. `Invalid`: 400, counted; the 32nd ends with `Too_Many_Answers`.
   - `Code`: copy the code into a secret, answer 200 with the page, close every connection and the listener.
   - `Refused`: the same page. `access_denied` is `Denied`, anything else `Consent_Failed`. The error name is shown only when it matches `[a-z_]{1,40}`.
5. `signin_exchange` checks cancel, then posts `grant_type=authorization_code`, `code`, `client_id`, `client_secret` when present, `redirect_uri` and `code_verifier`, with one attempt. The code and verifier are destroyed after the request, whatever the result.
6. `signin_exchange` compares the granted scopes with all requested scopes, held ones included, and not only with `o.needs`. A requested scope counts as granted when it is present or one of its supersets from the table is.
   - None granted, also when `scope` is empty: `Nothing_Granted`. Nothing is stored and the old record stays.
   - At least one granted: `Ok`, and the store step follows. This holds even when none of the new needs was granted. The tokens are valid for the scopes that Google named, and the record then holds exactly those (G5).
7. `signin_store` calls `auth.put` with the seen generation. On `.Conflict` it reads the record again. When `may_replace(seen, now)` holds, it tries again with the new generation, at most 8 times. Otherwise `Changed`. Any other store failure is `Unsaved`. A record without a login (of the first format, or a refresh of one) matches no observation, so a sign-in and a revoke always refuse it. `noko google auth` then does not suggest another try: it says to check the account, to run `logout` and `login` again, and that `logout` leaves Google's grant in place. Nothing is removed automatically.
8. After a successful store, `missing` is every expected need that `allows` refuses for the granted scopes. `Partial` when there is one, otherwise `Ok`. A need is left out when another missing need covers it, that is, when `allows` accepts it for the other need's scopes. At most six remain, so the command in the message stays within the limit of 8 services.

| Record before | Command asks for | Google grants | Result | Record after |
| --- | --- | --- | --- | --- |
| Gmail | `docs` | Gmail and Docs | `Ok` | Gmail and Docs |
| Gmail | `docs` | Gmail | `Partial`, missing `docs:reader` | Gmail, next generation (`partial_run`) |
| Gmail | `docs` | Docs | `Partial`, missing `gmail:reader` | Docs |
| Gmail and Docs | no `--service` | Gmail and Docs | `Ok` | the same scopes, next generation |
| Gmail and Docs | no `--service` | Gmail | `Partial`, missing `docs:reader` | Gmail |
| any or none | anything | no requested scope | `Nothing_Granted` | unchanged |

`may_replace` is true when the generation is the same, or when both records are active or rejected and have the same scopes. The second case is a refresh that ran during the sign-in.

A failure of the store step leaves a live token at Google that nobody holds. The `Unsaved` message says so and names `https://myaccount.google.com/permissions`. noko does not revoke it, because revoking one token ends every token of the same Google account and client, including a working one.

### Answer page

Fixed bytes, the same for a code and a refusal, because the result is not known yet:

```
<!doctype html><meta charset="utf-8"><title>noko</title><p>noko received the answer. Return to the terminal for the result.</p><script>history.replaceState(null,"","/")</script>
```

Headers: `Content-Type: text/html; charset=utf-8`, `Content-Length`, `Connection: close`, `Cache-Control: no-store`, `Referrer-Policy: no-referrer`, `Content-Security-Policy: default-src 'none'; script-src 'sha256-4yQlCA6sut83myo/n+J0YG9sdFWm5qA32W2S+0f011U='`.

### Token answers

Limits: body 64 KiB, total 30 s, redirects 0. Headers `Content-Type: application/x-www-form-urlencoded` and `Accept: application/json`.

| Answer | `Token_Result` | Refresh returns | Sign-in returns |
| --- | --- | --- | --- |
| 200 with valid fields | `Ok` | `.Ok` | goes on |
| 400 or 401, `error` is `invalid_grant` (also with `invalid_rapt`) | `Grant_Refused` | `.Rejected` | `Code_Refused` |
| 400 or 401, `invalid_client`, `unauthorized_client`, `deleted_client` | `Client_Refused` | `.Failed` | `Client_Refused` |
| 429, 5xx, any other status | `Service_Failed` | `.Failed` | `Service_Failed` |
| 200 with missing or bad fields, or no JSON | `Bad_Response` | `.Failed` | `Bad_Response` |
| No answer | | `.Failed`, or `.Cancelled` | `Network`, or `Cancelled` |

Valid fields: `access_token` visible ASCII, `expires_in` from 1 to 31,536,000, and `token_type` absent or `Bearer` in any case. A sign-in also needs `refresh_token` and `scope`. An empty `scope` is valid here and ends in `Nothing_Granted`; a missing one is `Bad_Response`. On a refresh a missing `refresh_token` keeps the old one. `expires_at` is `now + expires_in`, with `now` read before the request. It has to be in 1 .. 9223372036854775807, because 0 means that a record never expires: otherwise no token is published and nothing is stored (a sign-in is `Unsaved`, a refresh `Bad_Response`).

JSON is parsed into an arena over one buffer that is zeroed afterwards. Values that stay are copied into secrets. An arena that is too small is `Bad_Response`.

### Lease

`lease` reads the summary. Absent: `Not_Signed_In`. Revoked: `Revoked`. Rejected: `Sign_In_Again`. `allows` false: `Scope_Missing`, without a request. Then `auth.acquire(acquisition(...))`. `.Refresh_Failed` becomes `Client_Refused`, `Service_Failed`, `Bad_Response` or `Network` from `env.detail` and the transport result.

### Revoke

1. Read the summary. Absent or already revoked: say so and stop. Rejected: there is no token, so say that nothing can be revoked at Google and mark the record revoked.
2. `auth.revoke(..., keep_on_failure = true)`. The callback posts `token=` with the refresh token, else the access token. Before it returns it calls `say`:
   - 200: `Google confirmed: the access of "work" ended. Other noko accounts of the same Google user and client ended too.`
   - 400 with `invalid_token`: `Google no longer knew this sign-in.` This counts as success.
   - anything else: `Google did not confirm. The local sign-in of "work" is kept. Try again, or remove only the local copy: noko google auth logout --account work`. Result `Revoke_Failed`.
3. If the local step fails after Google confirmed, the message states both facts.

A crash between the two steps leaves tokens that Google refuses. The next refresh gets `invalid_grant` and ends in `Sign_In_Again`.

### Host, `odin/cmd/noko/google_darwin.odin`

- `google_main(args) -> int`. Usage and help come first and touch nothing.
- `HOME` through `approot.open_explained(home, .App, create)`, `create` only for `login`. For the other verbs an absent folder means no accounts. The store is `<App>/credentials`, opened with `auth.open`.
- SIGINT and SIGTERM call `transport.cancel`. SIGPIPE is ignored.
- `transport.client_open` with the hosts of `registry.find("google")` and no test setup.
- `open` calls `google.launch("/usr/bin/osascript", url)`. `launch` refuses a URL with any byte outside `[A-Za-z0-9._~%&=:/?-]`, starts the program with the single argument `-`, an empty environment and output to `/dev/null`, writes `open location "URL"` to its input, and waits up to 10 s. After that it kills and reaps the child and returns false.
- `main.odin` gets one route, next to `gmail`: `if len(args) >= 2 && args[1] == "google" {os.exit(google_main(args[2:]))}`.

`noko gmail`, `noko connector` and `noko send` have no entry in `odin/operator`, so `google` gets none either.

## 6. Ownership and failure paths

- `Sign_In` owns the listener, the connections, state, verifier, code, tokens, the seen and requested scopes and the expected needs. `signin_end` closes and zeroes them. `sign_in` defers it before the first step.
- The state is a `secret.Secret` too. Request heads, forms and JSON buffers are zeroed with `mem.zero_explicit` before they are freed.
- `Client_Config` belongs to the host. `Sign_In` borrows it.
- `auth.put` copies the grant, so the tokens are destroyed after it.
- `Env` holds borrowed pointers only. It serves one thread.
- `lease` returns an owned `auth.Lease`; the connector destroys it.
- Cancel before or during the exchange: `Cancelled`, nothing stored. If the request had left, the message adds that Google may already list noko.

## 7. Quint and Lean

**Quint: yes.** `odin/connectors/google/signin.qnt` models two processes, one record and one lock with cancel, timeout, wrong and late answers, a partial grant, a crash at every step, refresh and revoke. The checked draft is `signin.qnt` in this slice's notes directory. Copy it unchanged.

Results of the draft: 11 witnesses pass and 20,000 random runs of 30 steps find no violation. When `store` always writes, the checker finds a violation of `safe`.

| Invariant in the model | Design |
| --- | --- |
| `oneAnswer` | G1 |
| `noLostScope`, `revokeHolds` | G6 |
| `oneRefresher`, `refreshesNeedExpiry` | G8 |
| `generationsNeverFall` | store order |

**Replay.** `odin/connectors/google/replay/main.odin` drives a real store, real loopback listeners and the production steps. `Env.post` returns scripted bodies. The mapping:

| Action | Real step |
| --- | --- |
| `begin` | `signin_begin` with `gmail:reader`, `docs:reader` or `calendar:reader` |
| `callback` | a real connection with `code` and the right state, a wrong state, or `error=access_denied`; then `signin_poll` |
| `late` | a second connection to the same port; it must be refused |
| `timeout`, `cancel` | set `deadline` to now, or cancel; then `signin_poll` or `signin_exchange`; then `signin_end` |
| `exchange`, `store` | `signin_exchange`, `signin_store` |
| `crash` | drop the process state: close its descriptors without a store step |
| `ask`, `lock`, `refresh` | `auth.attempt_begin`, `attempt_lock`, `attempt_finish` with `google.acquisition` |
| `expire` | move the clock past `expires_at` |
| `revoke` | `google.revoke` with a scripted answer |

After every step the replay compares state, generation and scopes with `auth.inspect`, the lock owner with a probe of the lock file, and whether each listener accepts a connection. `part` returns the requested scopes that the record had at `begin`, as in the model. When there are none, the scripted `scope` is empty and `signin_exchange` must return `Nothing_Granted`. In the model this process becomes idle. `partial_run` must reach generation 2 with only the Gmail scope, and `signin_store` must return `Partial`. A stored `Partial` counts as a successful `store` step in the replay.

**Lean: none.** The only arithmetic is `now + expires_in`, bounded by the range check on `expires_in`. The base has the proof-relevant redirect and retry rules, and this slice uses neither.

## 8. Files

| File | Change |
| --- | --- |
| `odin/connectors/google/{services,client,flow,google,cli}.odin` | new |
| `odin/connectors/google/{callback,browser}_{darwin,other}.odin` | new |
| `odin/connectors/google/google_test.odin` | new, `#+test` |
| `odin/connectors/google/signin.qnt`, `replay/main.odin` | new |
| `odin/connectors/registry/family_google.odin` | new |
| `odin/connectors/auth/{store_darwin,auth_other}.odin` | `keep_on_failure` |
| `odin/cmd/noko/google_darwin.odin` | new |
| `odin/cmd/noko/main.odin` | one route |
| `tests/google_auth/{check,mutants}.py`, `driver/main.odin` | new |
| `mise.toml` | the task and one entry in `[tasks.test]` |
| `docs/migration/noko-connector-guide.md` | replace "Not there yet", add the Google lease |
| `ODIN-PACKAGES.md` | `google` in "Connector base" |

## 9. Acceptance tests

Expected values come from RFC 7636, RFC 6749, the Rust scope table and this document. They are never computed by the code under test. The Python server and browser are the authority for what was sent.

### Unit tests, 10 procedures

1. `challenge_matches_rfc7636`: verifier `dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk` gives `E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM`.
2. `scopes_match_the_rust_table`: all 13 valid needs written out, and every other pair refused.
3. `allows_supersets_only`: each row of the table; `drive.file` does not allow `drive:reader`; a prefix such as `documents.readonlyx` does not count.
4. `union_keeps_held_scopes`: sorted, no repeats.
5. `client_files`: Desktop as downloaded, Desktop with a port, Web with and without `127.0.0.1`, both kinds, neither, foreign `token_uri`, missing secret for Web, `localhost.example.com`, truncated JSON.
6. `callback_answers`: valid code; valid refusal; wrong, missing, short and repeated state; both code and error; empty code; wrong `iss`; unknown parameter ignored; POST; HTTP/2.0; `%2B` and `+`; bad percent encoding; another path; 8,193-byte value.
7. `token_answers`: each row of the token table, `expires_in` 0, negative, text and above the limit, missing scope on sign-in.
8. `replace_rule`: every pair of states with same and different generation and scopes, written as a table.
9. `arguments`: each verb, both option forms, repeats, a missing value, `--timeout` 0, 1, 600 and 601, revoke without or with another confirmation.
10. `messages_name_the_command`: exact text for `Scope_Missing`, `Sign_In_Again` and `Not_Signed_In`.

### End-to-end cases with the driver

The driver fills `transport.Options.test` with a private CA for `oauth2.googleapis.com` on `127.0.0.1`. Its `open` writes the URL to a private file, and `check.py` plays the browser. Every secret starts with `canary-`.

| Case | Expectation |
| --- | --- |
| `sign_in` | The URL has the nine parameters. The server sees one POST with the exact form. `base64url(sha256(code_verifier))`, computed in Python, equals the challenge. The page and headers match section 5, with the hash computed in Python. The record has mode 0600 and the granted scopes |
| `add_service` | The second URL asks for the union. One record, generation 2 |
| `wrong_state` | Wrong, missing and one-byte-different state get 400. No POST. The correct answer afterwards succeeds |
| `second_answer` | A second valid answer during a delayed exchange is refused at connect. One POST |
| `loopback_only` | `lsof` for the driver's pid shows one listener on `127.0.0.1`. A connection through a non-loopback address of the machine is refused; the test is reported as skipped when there is none |
| `timeout_and_cancel` | `--timeout 1` ends between 1 and 5 s with `Timed_Out`. Cancel ends within 2 s. The port is closed, no POST, no record |
| `slow_connections` | 20 idle connections do not block the answer. 32 bad answers end the sign-in |
| `denied` | `access_denied` gives exit 4. No POST, and the old record is unchanged |
| `partial_grant` | Every stored row of the table in section 5 with exit 6, its `missing` list, scopes and generation. Also a first sign-in with the default services where the server grants Gmail only: `missing` names docs and calendar, and the record has only Gmail |
| `sign_in_again` | Without `--service` on a record with Gmail and Docs, active and rejected: the URL asks for exactly the stored scopes. Exit 0, `missing` is empty, and the generation goes up by one |
| `nothing_granted` | The server returns an empty `scope`, and in a second run only a scope that was not requested. Exit 4, and the old record is unchanged byte for byte |
| `crash_before_store` | The driver is killed while the token answer is delayed, and again at a stop point between exchange and store. The old record is unchanged, and the next sign-in succeeds |
| `two_sign_ins` | Two processes add different services. The second store ends with `Changed`, and the first scopes stay |
| `refresh_during_sign_in` | A refresh raises the generation during a sign-in. The sign-in is saved |
| `one_refresh` | 6 processes with a token that is due: one POST, one access token |
| `refresh_outcomes` | `invalid_grant` gives `Sign_In_Again`, and a second call sends nothing. 503, `invalid_client`, a closed connection and a bad certificate each give their own status, and the record is unchanged |
| `missing_scope` | A lease for Calendar on a Gmail record names the command and sends nothing |
| `several_accounts` | `accounts` lists two in order, and one damaged record as `unreadable` |
| `revoke_confirmed` | At the time of the `/revoke` request the record is unchanged. The statement comes before the change. No canary remains in the store |
| `revoke_unreachable` | 503 and a closed connection: exit 5, and the record is unchanged byte for byte. `logout` then removes the tokens without a request |
| `launcher` | A fake program records its arguments and input. The arguments are `-` only. A URL with `"` is refused. A program that hangs is killed after 10 s |
| `gmail_consumer` | A lease from `google.lease` with `gmail:reader` runs the shipped Gmail profile read against a loopback Gmail server, which sees the bearer once |

### The shipped `noko`

With an isolated `HOME` and always `--no-browser`: help, usage errors, missing and unsafe client file, timeout, SIGINT, a wrong state, `access_denied`, `accounts`, and `logout` on a store that the driver prepared. The check never sends a valid `code` to the shipped binary and never runs `refresh`, `status` or `revoke` on a record with tokens, because that would contact Google.

Every case scans standard output, standard error and all files except the credential record for `canary-` and for the state and verifier. The state is allowed in the driver's URL file and in `--no-browser` output only.

### Mutation controls

Each `GOOGLE_MUTANT` must fail exactly its case. A clean run comes before and after.

| Mutant | Defect | Case |
| --- | --- | --- |
| `state_unchecked` | any state is accepted | `wrong_state` |
| `store_blind` | `put` without the seen generation | `two_sign_ins` |
| `scopes_requested` | the requested scopes are stored | `partial_grant` |
| `network_rejects` | a transport failure counts as `invalid_grant` | `refresh_outcomes` |
| `revoke_forgets` | `keep_on_failure = false` | `revoke_unreachable` |

If a mutant also fails another case, move the overlapping assertion. Do not widen the expectation.

## 10. The mise task

Insert after `verify:connector-base`, and add `"verify:google-auth"` to `[tasks.test] depends`.

The default mode is `-o:none`. `ODIN_CHECK_RELEASE=1` adds the speed pass. This is the rule that slice `noko-check-modes` introduces for all tasks; its helper is not at this base.

```toml
[tasks."verify:google-auth"]
description = "Verify noko google auth: package boundaries, Quint sign-in replay, unit tests, loopback sign-in, refresh and revoke over TLS, the real CLI without network, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-storage"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
case "${ODIN_CHECK_RELEASE:-}" in
  "") modes="none" ;;
  1) modes="none speed" ;;
  *) echo "ODIN_CHECK_RELEASE must be 1, or unset or empty" >&2; exit 2 ;;
esac
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/connectors/google --require odin/connectors/auth --require odin/connectors/transport --require odin/connectors/secret --forbid odin/connectors/registry --forbid odin/connectors/gmail --forbid odin/approot --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
python -B "$deps" odin/connectors/registry --forbid odin/connectors/google --forbid odin/connectors/auth --forbid odin/connectors/transport --forbid vendor
python -B "$deps" odin/cmd/noko --require odin/connectors/google
model=odin/connectors/google/signin.qnt
.raven/raven quint check "$model"
odin build odin/connectors/google/replay -vet -o:none -out:"$d/replay"
python -B tests/google_auth/check.py model "$d/replay" "$d/model"
for mode in $modes; do
  mkdir "$d/$mode"
  for row in google:10 registry:2 auth:5; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$d/$mode/$package-fixture.XXXXXXXX")
    out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  odin build tests/google_auth/driver -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko -vet -vet-packages:main,connector_google -o:"$mode" -out:"$d/$mode/noko"
  python -B tests/google_auth/check.py run "$d/$mode/driver" "$d/$mode/noko" "$d/$mode/run"
done
python -B tests/google_auth/mutants.py "$d/mutants"
'''
```

`check.py model` runs `quint test --match '_run$'` with ITF output, `quint run --invariant=safe` with 2,000 samples of 30 steps and seed 12345, and 20 single `--mbt` traces with seeds 1 to 20. It requires all 11 witness files by name and replays the 31 traces. It also runs the model with `val write = mayReplace(s.seen, record)` replaced by `val write = true` and requires a violation.

Cases and mutants use at most 2 workers. `mutants.py` builds only the driver, with `-o:none`.

## 11. Implementation instructions

1. Read this document, `noko-connector-guide.md`, `odin/connectors/auth/store_darwin.odin` and `tests/connector_base/{check,mutants,server}.py`. Load the `odin-coding`, `odin-package-design` and `raven-quint` skills.
2. Add `keep_on_failure := false` to `auth.revoke` in both files. In the Darwin file return `.Remote_Revoke_Failed` before `store_record` when the remote call failed and the flag is set. Run the `auth` unit tests.
3. Add `family_google.odin`. Run the `registry` unit tests.
4. Write `services.odin` as one static table plus the superset pairs. Write unit tests 2 to 4.
5. Write `client.odin` with the arena parser. Put the shared JSON helper (arena buffer, zeroed on return) in `flow.odin`. Write unit test 5.
6. Write `flow.odin`: percent encoding, form writer into one bounded buffer, `challenge_of` with `core:crypto/hash` and `base64.ENC_URL_TABLE` with `{.No_Padding}`, `callback_parse`, `token_parse`, `may_replace`. Write unit tests 1 and 6 to 8.
7. Write `callback_darwin.odin` with `core:net` and `posix.poll`. Bind `net.IP4_Loopback`. Set close-on-exec and non-blocking on the listener and on each accepted socket. Write the stub.
8. Write `google.odin`: `Env`, the default `post` through `transport.perform`, the sign-in steps, `acquisition` with the refresh callback, `lease`, `refresh`, `logout`, `revoke`, `message`. Set `env.detail` and the transport code in the refresh callback before it returns.
9. Write `browser_darwin.odin` with `os.pipe` and `os.process_start`. Close the read end after the start, write, close the write end, then `os.process_wait` with 10 s. Write the stub.
10. Write `cli.odin` and unit tests 9 and 10. Escape every string in the JSON output. In format strings write `{{` for `{`; the base found damaged JSON from this.
11. Copy `signin.qnt` from the notes directory. Write the replay and run it on the 11 witnesses first.
12. Write the driver. Operations: `login`, `lease`, `accounts`, `refresh`, `logout`, `revoke`, `launch`, `gmail`. It reads the client file from the case directory and takes no secret as an argument. The stop point between exchange and store uses the public steps, so production code gets no hook.
13. Write `google_darwin.odin` and the route in `main.odin`. No name from `transport`'s test setup may appear there.
14. Write `check.py`. Reuse `tests/connector_base/server.py` and `tests/provider_transport/loopback_tls/pki.py` by import. Do not change them.
15. Add the five mutants with `when MUTANT == "..."`, then `mutants.py`.
16. Add the mise task and the entry in `[tasks.test]`. Update the guide and `ODIN-PACKAGES.md`. Set the status line above and list differences found while implementing.
17. Run `mise run verify:google-auth`, then `verify:packages`, `verify:connector-base` and `build:noko`. Report each exit code. Check that no driver, `noko` or `osascript` process is left.

Rules while testing: isolated `HOME`, loopback only, no real browser, no `~/.noko`, at most 2 parallel jobs. Never run the shipped `noko google auth login` without `--no-browser`.

## 12. Left open

- **Which Google account it is.** The Rust scopes do not include identity, so noko knows only the local name. Showing the address needs `openid email`, a change of the consent screen. `Grant.subject` is ready for it.
- **`clients register`.** Rust copied a client file into its configuration. Here the user places the file or gives its path.
- **Other Google services.** Analytics, marketing, document OCR, YouTube and Google Cloud get table rows with their own slices.
- **gcloud and service accounts.** Rust could sign in through `gcloud` and with a service-account key. Neither is part of this item.
- **Import of Rust tokens.** Rust kept one token per product. A new sign-in is needed.
- **Removing a revoked account from the list.** `auth.delete_account` exists; no command calls it.
- **`::1` and `localhost` listeners**, Linux and Windows.
- **Root help.** `noko --help` does not list `google`, as with `gmail` and `connector`.

## 13. What only a real account can show

On 2027-01-02 one interactive consent completed within the 600-second loopback
window. A separate profile reported ready with exactly `calendar:reader`,
`drive:reader`, `gmail:reader` and `sheets:reader`. There was no Cloud
scope. Five read-only operations succeeded across those four services. One
explicit `google auth refresh` advanced expiry. Status was ready before and
after with unchanged grants. A subsequent Gmail profile read succeeded without
another login. See the dated appendix in
[Native integration observations](native-integration-observations.md).

This single run leaves the following questions open.

- That Google accepts the URL, the free-port redirect and `prompt=consent select_account` for a Desktop client.
- That a second sign-in returns a refresh token, and the exact form of partly granted scopes.
- That `osascript` opens the default browser, and that each browser removes the code from its address bar and history.
- The real answers for a revoked, expired or policy-blocked grant, and for revoking an unknown token.
- That revoking one token ends the other accounts of the same user and client.
- Refresh token lifetime. Google documents 7 days for projects in testing status, so users of such projects sign in again every week.
- The public certificate chain and DNS of `oauth2.googleapis.com`.

## 14. Review findings

- **P1, `Nothing_Granted` against `partial_run`, and `--service` left out: correct.** Step 6 compared the grant with the new needs only, so `partial_run` would have stopped at generation 1, and an empty list of needs had no rule. Steps 1, 6 and 8 now follow `signin.qnt`, which stays unchanged (11 witnesses still pass). One point goes further than the proposed fix: `missing` covers held services in every case, not only when `--service` is left out. Otherwise a user who adds Docs and unticks Gmail would lose Gmail with the result `Ok`.
- **Note on `http.Field`: no alias needed.** See section 4. The literal form was compiled with a pair of small packages of the same shape. It was not compiled against `transport` itself, because the generated TLS package is not built in this checkout.

## 15. Gekko gaps

None. This slice has no window, drawing or native text.

## 16. Differences found while implementing

- `odin/cmd/noko/service_serve.odin` also changes: `google` is added to `SERVICE_RESERVED`, because a test requires every dispatched command word there.
- `Env` has a second field for the last refresh, `code`, the transport failure. `detail` alone cannot tell a lost connection from an answer.
- `Sign_In` keeps `account` and `config`, not the whole `Sign_In_Options`, so that it holds no reference to the caller's needs.
- `cli.odin` also exports `USAGE`, `exit_of`, `write_error` and `write_json_string`, which the host uses for its own failures.
- The listener, not a new option, waits at most one second to send an answer to a browser that does not read.
- The "statement before the change" of revoke is checked by the driver: it records the stored state at each line for the user.
