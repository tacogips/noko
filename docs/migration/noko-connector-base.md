# Noko connector base

Design for slice `noko-connector-base` (audit item N08), base commit `87ed07e`. Rust reference: `3c7ee38`, read with `git show`.

Status: implemented. `mise run verify:connector-base` is the gate. Real services, public DNS, the system trust store with a real chain and a network without IPv4 stay unverified.

Differences from the text below, found while implementing:

- The `revoke_lost` mutant revokes without taking the lock, so the running refresh overwrites the revoked record. The described variant (writing the refreshed record unlocked) also broke the single-refresh case, so it was not a control for one case.
- `Acquire.wait` is in nanoseconds as `i64`.
- The Gmail gate runs under `verify:mail-collection`; there is no `verify:gmail` task.
- `download` returns a non-200, non-2xx status with code `None` and leaves no file; another 2xx is `Protocol`.
- Gmail printed `{` through `fmt`, which the pinned compiler reads as a placeholder, so `noko gmail` wrote damaged JSON and two ledger tests failed at the base commit. Both format strings are now escaped.

## 1. Outcome

Every later service connector gets three things and writes none of them again:

1. one HTTPS client that refuses unsafe targets, `odin/connectors/transport`;
2. one private credential store, `odin/connectors/auth`;
3. one registration file per family, in `odin/connectors/registry`.

The Gmail connector uses all three as proof.

### User journeys

- **Connector author.** Adds `registry/family_notion.odin` and `odin/connectors/notion/`, calls `transport.perform` with a lease from the store, and touches no file another connector author touches. The one exception is the command route in `main.odin`, one line per new command word.
- **User with two accounts.** Two Noko processes need the same expired token at the same moment. The service sees one refresh. Both processes continue with the new token.
- **User who revokes an account.** The secrets are gone from the store, and a refresh that was running at that moment cannot bring them back.

`noko gmail` keeps refusing every route in the shipped command, as today. Real sign-in is N33 and real Gmail is N34. This slice makes both possible and does not switch either on.

## 2. Verified current gap

| Fact | Where |
| --- | --- |
| The pinned client verifies certificate and host name, has bounded header, body and time, and does no redirect or retry | `vendor/odin-http-client/odin/http/tls_gate.odin:142`, `:149`; `perform.odin:14` |
| Its dialer resolves a name and connects to the first record without looking at the address. A public name that points to `127.0.0.1` is reached | `net_dialer.odin:380`; `core:net` `resolve_ip4` |
| It cannot be cancelled while a read blocks. Only a streaming callback can stop, and only after data arrived | `exchange.odin`, `stream_deliver` |
| Its `Tcp_Conn`, `Guard`, `guard_start`, `tls_wrap` and `tcp_*` procedures are public, and the guard thread reads an injectable clock | `net_dialer.odin:65`, `:73`, `:90` |
| `providertransport` has a public-address table and a cancellable resolver, but accepts five fixed provider hosts, and its gate fails if any other package under `odin/` contains its name | `odin/providertransport/policy.odin:12`; `tests/provider_transport/check.py:55-64` |
| `httpturns` accepts literal loopback only | `odin/httpturns/transport.odin:377`, `policy.odin:65` |
| `httpgrant` is a ledger of permitted model turns. It has no transport and stores no credential | `odin/httpgrant/ledger.odin` |
| `modelfetch` calls the client directly for its fixed hosts and has a private wiping allocator | `odin/modelfetch/https.odin:31`, `:244` |
| Gmail sends plain HTTP to a loopback port in fixture builds and has no transport in the shipped build | `odin/connectors/gmail/run_darwin.odin:45-72` |
| The connector host table is closed: exactly three routes times two releases | `odin/connectors/catalog/registration.odin:13-15`, `:185` |
| No Odin package stores a service credential | search for `refresh_token` under `odin/` |

What Rust did, and what this design keeps:

| Topic | Rust | Here |
| --- | --- | --- |
| Address check | One bad resolved address rejects the whole answer (`noko-httpx/src/client.rs`, `validate_addresses`) | Same |
| Redirects | Refused by default. HTTPS only, host allowlist, hop limit, no body replay | Same |
| Credentials on redirect | Stripped unless the target has the same authority and the caller opted in | Stripped on any change of authority, and never restored |
| Retry of writes | Only with a safe method and proof that nothing was sent | Also allowed with an idempotency key, as the brief asks |
| `Retry-After` above the limit | Rejected or clamped, caller's choice | Rejected. The delay is reported |
| Token store | Private files, directory `0700`, file `0600`, no extended ACL, `flock` per profile, re-read after the lock (`noko-google-auth/src/storage`) | Same |
| macOS Keychain | Not used. `--keychain-label` appears only in two lists of forbidden flags | Not used |

## 3. Decision: reuse the client's TLS and HTTP

`transport` supplies its own `http.Dialer` to `http.perform_with`. The dialer:

1. resolves the name with Libinfo's asynchronous `getaddrinfo`, in slices of at most 20 ms;
2. rejects the whole answer if one address is not public;
3. connects to a checked address, never to a name, and compares `getpeername` with it;
4. hands the socket to the pinned `http.Tcp_Conn`, `http.guard_start` and `http.tls_wrap`, with the original host name for certificate verification.

There is no second TLS or HTTP implementation. The new native code is resolution and one TCP connect.

**Cancel.** `guard_start` takes a clock. Ours returns `max(i64)` once the caller cancelled or the total time ended. The guard thread reads that clock at least every 2 ms, finds its deadline passed and shuts the socket down, so a blocked read or handshake returns. No extra thread is needed, and the guard is joined before the descriptor closes.

**Prototype evidence.** A scratch program outside the checkout, against a local TLS server with a private CA:

| Case | Result |
| --- | --- |
| Name mapped to `127.0.0.1`, certificate for that name | 200, 20 ms |
| Certificate for another name | `Tls_Validation` in the handshake |
| Server silent after the request, cancel at 300 ms | returned at 301 ms |
| Server silent in the handshake, cancel at 300 ms | returned at 303 ms |
| `@(init)` procedures in two family files | both registered without a shared edit |
| Asynchronous resolver, `localhost` | both families, one slice |

The prototype also looked up `no-such.invalid`. That name is reserved and the answer came within one slice, but I did not check whether the system asked a DNS server. Tests must resolve only `localhost` or use the injected resolver.

## 4. Invariants

Transport:

- **T1** No byte leaves before certificate and host name are verified. The only plain route is a test grant for a literal loopback address.
- **T2** Every address the client connects to was public, or was named by a test grant for that host, address and port. This holds for each redirect.
- **T3** The credential goes out only to its stated authority. After one hop to another authority it stays removed, even if a later hop returns.
- **T4** A redirect goes only to HTTPS and an allowed host. A redirect that would resend a body is refused.
- **T5** Header, body, time, redirects, attempts and pages all have limits. The total time covers every hop, wait and attempt.
- **T6** Only GET, HEAD or a request with an idempotency key is sent twice. A request is not repeated after a stream callback received data.
- **T7** A cancel ends resolution, connect, handshake, read, write and retry wait. If the call fails after a cancel, the code is `Cancelled`.
- **T8** No error, log line or formatted value contains a URL, header, body or secret.

Store:

- **S1** Directories are `0700`, files `0600`, one link, owned by the user, without extended ACL or symbolic link. Anything else is refused and never repaired.
- **S2** A reader sees the complete old or the complete new record. Each write raises the generation by one.
- **S3** At most one refresh of an account runs at a time across processes. A waiter that finds a newer usable record does not refresh.
- **S4** Revoke, delete, login and refresh of one account are serialized by the same lock. A refresh cannot restore a revoked record.
- **S5** If the lock holder dies, the lock is free and the record is the last complete one.
- **S6** A record of a newer format version is never read as valid or overwritten.

## 5. Packages

| Package | Name | May import | Must not import |
| --- | --- | --- | --- |
| `odin/connectors/secret` | `connector_secret` | core | everything in this repository |
| `odin/connectors/transport` | `connector_transport` | `secret`, `vendor/odin-http-client` | `auth`, `registry`, `odin/cmd`, `vendor/miko` |
| `odin/connectors/auth` | `connector_auth` | `secret` | `transport`, `registry`, `vendor`, `odin/cmd` |
| `odin/connectors/registry` | `connector_registry` | core | everything in this repository |

`secret` is separate because `transport` and `auth` both need it and neither may import the other. `registry` is separate so that listing families does not link TLS.

A family package imports all four and joins them. Native files are `*_darwin.odin`. Other platforms get stubs that return `.Unsupported`.

No file under `odin/` may contain the name of the provider transport package, not even in a comment, because its gate searches for it.

### 5.1 `secret`

```odin
// Printing it with fmt shows an address, never the bytes.
Secret :: distinct rawptr
MAX_BYTES :: 16 * 1024

make_secret :: proc(value: string, allocator := context.allocator) -> (Secret, bool) // copies; false when empty, too long or out of memory
expose      :: proc(s: Secret) -> string // borrowed until destroy
destroy     :: proc(s: ^Secret)          // zeroes, frees, sets nil; safe on nil
visible     :: proc "contextless" (value: string) -> bool // bytes 0x21 to 0x7e only
```

The heap block holds the allocator, the length and the bytes.

### 5.2 `transport`

```odin
MUTANT :: #config(CONNECTOR_MUTANT, "") // empty in every shipped build

Cancel :: struct { flag: u32 }              // atomic
cancel :: proc "contextless" (c: ^Cancel)   // callable from any thread or signal handler

// Test only. Never filled by a command; the gate checks this.
Test_Grant :: struct { host: string, address: [4]u8, port: u16, plain: bool } // address must be in 127.0.0.0/8
Test_Setup :: struct {
	grants:  []Test_Grant,
	roots:   ^cert_store.Store, // private CA; nil keeps the system roots
	ctx:     rawptr,
	resolve: proc(ctx: rawptr, host: string, out: []Address) -> int, // replaces DNS, not the address check
	sleep:   proc(ctx: rawptr, d: time.Duration),                    // replaces the retry wait
	wall:    proc(ctx: rawptr) -> i64,                               // Unix seconds, for HTTP dates
	dialed:  proc(ctx: rawptr, a: Address, port: u16),               // observes each connect
}

Options :: struct {
	hosts:    []string, // lower-case names the client may contact, borrowed
	any_host: bool,     // public web reader; credentials are then refused
	test:     ^Test_Setup,
}

Client :: struct { /* private: options, backing allocator, wiping allocator */ }
client_open  :: proc(c: ^Client, o: Options, allocator := context.allocator) -> Code // fills in place; do not move
client_close :: proc(c: ^Client)

Credential :: struct {
	host:   string, // the one authority that may receive it
	header: string, // for example "Authorization"
	prefix: string, // for example "Bearer "
	value:  secret.Secret,
}

Limits :: struct {
	body, error_body:           u64,           // 16 MiB, 64 KiB
	connect, head, idle, total: time.Duration, // 10 s, 30 s, 30 s, 120 s; total at most 1 h
	redirects:                  int,           // 0 returns a 3xx as an ordinary response; at most 10
	attempts:                   int,           // 1 to 5
	max_retry_wait:             time.Duration, // 30 s
}
default_limits :: proc() -> Limits // redirects 0, attempts 1

Request :: struct {
	method:          http.Method,
	url:             string, // https://host/path?query; never put a secret here
	headers:         []http.Field,
	body:            http.Source,
	credential:      Maybe(Credential),
	idempotency_key: string, // sent as Idempotency-Key when not empty
	limits:          Limits,
	stream:          http.Stream_Proc, // optional; receives only a 2xx body
	stream_user:     rawptr,
	cancel:          ^Cancel, // may be nil
}

Delivery :: enum u8 { Not_Sent, Answered, Unknown } // Unknown: a write may have happened

Failure :: struct {
	code:        Code,
	delivery:    Delivery,
	status:      int, // last HTTP status, 0 if none
	attempts:    int,
	hops:        int,
	retry_after: i64, // seconds; set with Rate_Limited
}

Code :: enum u8 {
	None, Unsupported, Invalid_Request, Host_Refused, Address_Refused, Resolution, Connect,
	Tls_Validation, Tls_Protocol, Timeout, Cancelled, Io, Protocol, Too_Large, Redirect_Refused,
	Redirect_Limit, Encoding, Rate_Limited, Stopped, File, Memory,
}
code_text :: proc(c: Code) -> string // fixed text

Response :: struct { status: int, body: []u8, count: u64, /* private: inner */ }
header           :: proc(r: ^Response, name: string) -> (string, bool)
response_destroy :: proc(r: ^Response)

perform  :: proc(c: ^Client, r: Request) -> (Response, Failure)
download :: proc(c: ^Client, r: Request, path: string) -> (bytes: u64, status: int, f: Failure)

// Pagination: guards one loop. The caller fetches and processes one page at a time.
Pager :: struct { max_pages, pages: int, max_bytes, bytes: u64, /* private: seen digests */ }
Page_Step :: enum u8 { More, Done, Cycle, Limit, Memory }
pager_open    :: proc(p: ^Pager, max_pages: int, max_bytes: u64, allocator := context.allocator)
pager_advance :: proc(p: ^Pager, next: string, page_bytes: u64) -> Page_Step // empty next is Done
pager_close   :: proc(p: ^Pager)
```

Rules the signatures do not show:

- **Allowed host.** Lower-case the host, drop `:443`, then compare. Another port, an IP literal or `http` needs a test grant with the same host and port. `host` in a plain grant is the literal address.
- **Caller headers.** `Authorization`, `Proxy-Authorization`, `Cookie`, `Host`, `Idempotency-Key` and the credential's own header name are `Invalid_Request`. They belong in the typed fields.
- **Credential.** `credential.host` must equal the request authority, else `Invalid_Request`. With `any_host` a credential is `Invalid_Request`.
- **Non-2xx.** A status such as 404 is a `Response` with code `None` and a body up to `error_body`. With `stream` or `download`, a non-2xx body is never passed to the stream or the file.
- **Encoding.** No `Accept-Encoding` is sent. A `Content-Encoding` other than `identity` is `Encoding`.
- **Stream stop.** If the callback stops, the code is `Stopped`.
- **Memory.** Give the client the wiping allocator, so request heads are zeroed when freed. TLS worker buffers are outside our control.
- **Proxy.** Proxy variables are ignored, as in Rust.

**Download.** Create `.<leaf>.<random>.part` beside the target with mode `0600`, `O_EXCL` and `O_NOFOLLOW`. Pass it to the client as its `File` sink, so the body is written in chunks of at most 64 KiB. Accept only 200. Then `fsync`, rename with `RENAME_EXCL` and sync the directory. An existing target is `File` and stays unchanged. On failure the part file is removed. A retry truncates the part file and starts at zero.

**Redirect (pure, `policy.odin`).**

```odin
Hop_Facts :: struct { status: int, has_body, target_https, target_allowed, same_authority, live: bool, hop, max_hops: int }
Hop :: struct { refuse: Code, to_get, keep_credential: bool }
hop_next :: proc "contextless" (f: Hop_Facts) -> Hop
```

The checks run in this order:

1. target not HTTPS: `Redirect_Refused`;
2. target not allowed: `Host_Refused`;
3. `hop >= max_hops`: `Redirect_Limit`;
4. 307 or 308 with a body: `Redirect_Refused`.

Otherwise follow. `keep_credential = live && same_authority`. For 301, 302 and 303, any method except HEAD becomes GET without a body. When the authority changes, only `Accept`, `Accept-Language` and `User-Agent` are kept.

Only 301, 302, 303, 307 and 308 are redirects. Exactly one `Location` is accepted, in the form `https://…`, `//host/…`, `/path` or `?query`. A fragment is removed. Any other relative form, user information or a value above 8 KiB is `Redirect_Refused`. A redirect without `Location` is an ordinary response. For a plain test grant, `target_https` is true if the target is itself a plain grant.

**Retry (pure, `policy.odin`).**

```odin
Retry_Facts :: struct { repeatable, delivered: bool, code: Code, status, attempt, attempts: int, retry_after, max_wait_ms, remaining_ms: i64 } // retry_after in seconds, -1 if absent
Retry :: struct { again: bool, wait_ms: i64, limited: bool }
retry_next :: proc "contextless" (f: Retry_Facts) -> Retry
```

- Repeatable: GET, HEAD or an idempotency key.
- Retried statuses: 429, 502, 503, 504.
- Retried codes: `Resolution`, `Connect`, `Io`, and `Timeout` while total time remains.
- Everything else ends at once, including TLS failures, refused addresses and hosts, limits and cancel.
- Wait: `Retry-After` if present, else `500 ms * 2^(attempt-1)`, at most 10 s.
- If the wait is above `max_retry_wait` or the remaining time, do not wait. A 429 or 503 with `Retry-After` then gives `Rate_Limited` and `retry_after`. Otherwise the last response or failure is returned.
- `Retry-After` is decimal seconds or an IMF-fixdate. A past date is 0. Another form counts as absent. A number too large for `i64` counts as `max(i64)`.

**Addresses (pure, `address.odin`).** `address_public(Address) -> bool`, deny by default:

- IPv4 denied: `0/8 10/8 100.64/10 127/8 169.254/16 172.16/12 192.0.0/24 192.0.2/24 192.88.99/24 192.168/16 198.18/15 198.51.100/24 203.0.113/24 224/3`.
- IPv6 allowed only in `2000::/3`, minus `2001::/23 2001:db8::/32 2002::/16 3ff0::/12`. Mapped, NAT64, unique-local, link-local and scoped addresses are therefore denied.

More than 64 records is `Address_Refused`, and an empty answer is `Resolution`. Checked addresses are tried in order, at most four, within the connect limit. That is not a retry in the sense of T6, because nothing was sent.

### 5.3 `auth`

```odin
Store :: struct { dir: i32, /* private: identity */ }
open  :: proc(root: string, create: bool) -> (Store, Status) // absolute path without links; create makes only the last part
close :: proc(s: ^Store)

Status :: enum u8 {
	Ok, Unsupported, Invalid, Absent, Revoked, Login_Required, Busy, Cancelled, Refresh_Failed,
	Remote_Revoke_Failed, Conflict, Unsafe, Corrupt, Too_New, Too_Large, IO, Ambiguous, Memory,
}
status_text :: proc(s: Status) -> string

Grant :: struct { // input and callback view; everything borrowed
	subject, scopes, client_id:          string, // not secret
	access, refresh_key, client_private: secret.Secret,
	expires_at:                          i64, // Unix seconds, 0 never expires
}
Summary :: struct { state: State, generation: u64, expires_at: i64, subject, scopes: string } // no secret

put     :: proc(s: ^Store, service, account: string, g: Grant, expect: Maybe(u64) = nil) -> (generation: u64, st: Status)
inspect :: proc(s: ^Store, service, account: string, allocator := context.allocator) -> (Summary, Status)
list    :: proc(s: ^Store, service: string, allocator := context.allocator) -> (accounts: []string, st: Status) // sorted
delete_account :: proc(s: ^Store, service, account: string) -> Status

Refreshed :: struct { access, refresh_key: secret.Secret, expires_at: i64 } // store takes ownership; nil refresh_key keeps the old one
Refresh_Result :: enum u8 { Ok, Rejected, Failed, Cancelled }
Refresh_Proc :: proc(ctx: rawptr, g: ^Grant, out: ^Refreshed) -> Refresh_Result
Revoke_Proc  :: proc(ctx: rawptr, g: ^Grant) -> bool

Acquire :: struct {
	service, account: string,
	now:              proc(ctx: rawptr) -> i64, // Unix seconds; read again after the lock
	refresh:          Refresh_Proc,
	cancelled:        proc(ctx: rawptr) -> bool,
	ctx:              rawptr,
	rejected:         u64,           // generation the service answered 401 to, or 0
	wait:             time.Duration, // for the lock, default 30 s
}
Lease :: struct { access: secret.Secret, generation: u64, expires_at: i64 }
acquire       :: proc(s: ^Store, a: Acquire) -> (Lease, Status)
lease_destroy :: proc(l: ^Lease)

revoke :: proc(s: ^Store, service, account: string, remote: Revoke_Proc, ctx: rawptr) -> Status
```

**Names.** `service` and `account` match `[a-z0-9][a-z0-9_-]{0,63}`. Upper case is refused, because the default macOS file system does not distinguish case. An email address goes into `subject`.

**Files.** `<root>/<service>/<account>.cred` and `<account>.lock`. The lock file is never removed, because removing it would let two processes lock different files. Format, one line per field, fixed order, no other lines:

```
noko-credential 1
generation 7
state active
service gmail
account work
subject me@example.test
scopes …
client-id …
client-private …
expires-at 1766650000
access …
refresh …
end
```

Empty values are allowed for optional fields. Tokens must pass `secret.visible`. Other values are valid UTF-8 without control characters. The file is at most 96 KiB. A missing `end`, another order, or a service or account that differs from the path is `Corrupt`. Buffers that held a record are zeroed.

**Write.** Under the lock: remove leftover `.<account>.*.tmp`, create a new one with `O_EXCL` and `0600`, write, `F_FULLFSYNC`, close (a failed close is `IO` and nothing is renamed), compare the directory identity again, rename, sync the directory. A failure after the rename is `Ambiguous`.

**Last generation.** A record holds a generation up to 9223372036854775807. At that value `put`, a refresh and `revoke` answer `Too_Large` before the service is asked, a notice is given or anything is written; identity and admission conflicts are answered first, and a fresh token is still supplied.

**Pure decision (`decide.odin`).**

```odin
State :: enum u8 { Absent, Active, Rejected, Revoked }
View  :: struct { state: State, generation: u64, expires_at: i64, refreshable: bool }
Next  :: enum u8 { Use, Lock, Refresh, Absent, Login_Required, Revoked }
decide :: proc "contextless" (v: View, now: i64, rejected: u64, locked: bool) -> Next
```

- Absent, Rejected and Revoked map to `Absent`, `Login_Required` and `Revoked`.
- An active record is usable if `rejected` is not its generation, and `expires_at` is 0 or more than 60 s after `now`. Usable gives `Use`.
- Otherwise a record that cannot be refreshed gives `Login_Required`.
- Otherwise `Lock` without the lock and `Refresh` with it.

`acquire` reads, decides, takes the lock if told to (`flock`, exclusive, non-blocking, polled every 20 ms with cancel and limit), reads the time and the record again, decides again and only then calls `refresh`. It exposes its steps as `attempt_begin`, `attempt_lock`, `attempt_finish` and `attempt_abandon`, so that the replay can interleave two clients in one process.

| Refresh result | Stored | Returned |
| --- | --- | --- |
| Ok | new tokens, generation + 1 | lease |
| Rejected | state `rejected`, generation + 1. Waiters stop instead of asking again | `Login_Required` |
| Failed, Cancelled | nothing | `Refresh_Failed`, `Cancelled` |

**Revoke.** Under the lock: call `remote` with the tokens, then always write state `revoked` without any secret. If `remote` failed, return `Remote_Revoke_Failed`; the local secrets are gone all the same. The remote call comes first, so that a crash between the two steps cannot leave a live token that nobody can revoke. A later `put` may log in again and continues the generation.

**Delete** removes the record under the lock and keeps the lock file.

### 5.4 `registry`

```odin
Effect :: enum u8 { Read, Write, Send, Delete }
Operation :: struct { id: string, effect: Effect, scope: string }
Family :: struct {
	id, title:                          string, // id: [a-z0-9][a-z0-9_-]{0,63}, also the store's service name
	hosts:                              []string, // for transport.Options.hosts
	credential_hosts:                   []string, // subset of hosts
	credential_header, credential_prefix: string,
	operations:                         []Operation,
}
add      :: proc "contextless" (f: ^Family) // only from @(init) in a family file
find     :: proc(id: string) -> (^Family, bool)
all      :: proc(out: []^Family) -> int // sorted by id; init order is not defined
validate :: proc() -> Registry_Error // None, Too_Many, Duplicate, Bad_Id, Bad_Host, Bad_Operation
```

`find` returns nothing while `validate` fails, so a bad table grants nothing. The limit is 64 families; the overflow is latched. A row is data and conveys no authority.

`connectors/catalog` stays closed and unchanged. It describes local document handlers with release snapshots, which is a different contract. `noko connector list` therefore still names no online service; `tests/connectorhost/cli_oracle.py:512` requires that.

## 6. Gmail as proof

`odin/connectors/gmail/run_darwin.odin`:

- `Env` gains `client: ^transport.Client` and `bearer: secret.Secret`. The host owns both.
- `fetch` keeps its budget and ledger code in the same order. It builds one `transport.Request` for both builds with `redirects = 0` and `attempts = 1`, so one reservation still pays for exactly one request.
- With `env.client` set, the base is `https://` plus the first host of the registry family `gmail`.
- Without it, `when FIXTURE` and a port open a client with one plain grant for `127.0.0.1` and use `env.token`. The existing fixture driver needs no change.
- `transport_present` is `env.client != nil || (FIXTURE && env.port > 0)`.
- Status mapping stays: 401 and 403 are `Auth` also when reading their body failed, `Too_Large` is `Limit`, `Timeout` is `Timeout`, `Cancelled` is `Cancelled`, a refused encoding is `Bad_Response`, other failures are `Transport`.
- `process_main` still passes an empty `Env`. No shipped route opens a client.

`tests/gmail/check.py` has one rule about the text `when !FIXTURE`. It becomes: `127.0.0.1` appears only after `when FIXTURE {` in that file. The rule is as strict as before.

## 7. Failure and ownership

| Situation | Result |
| --- | --- |
| Client allocation fails before the dial | `Memory`, `Not_Sent` |
| POST without key, connection lost after the request | `Io`, `Unknown`, one attempt |
| Cancel in a retry wait | `Cancelled`, within 20 ms |
| Download target exists | `File`, no request sent |
| Process killed while refreshing | Lock free, old record intact. If the service already rotated the refresh token, the user must sign in again. Rust has the same gap |
| Refresh succeeded, record not written | `IO` or `Ambiguous`, no lease |
| Disk full | `IO`, old record intact, temporary file removed |

The caller owns every slice in a `Request` until `perform` returns, the client until no response of it remains, and the store until no `acquire` runs. `Response` and `Lease` are released with their procedures. `perform` is synchronous. Several threads may share one client, because it is not changed after opening.

**Risk stated for the owner.** Tokens are plain text in private files, as in Rust. Any program running as the same user, and any backup of the home directory, can read them. Overwriting does not erase old blocks on APFS. A Keychain backend can replace the file layer later without changing the API.

## 8. Proofs and models

**Lean**, `odin/connectors/transport/proofs/Hop.lean`, without `sorry` or added axioms:

- `credential_only_home`: along any list of hops, if the credential is still kept, every authority so far equals the stated one. Induction over the list.
- `credential_never_returns`: once dropped, it stays dropped.
- `wait_bounded`: an approved wait is at most `max_wait_ms` and at most `remaining_ms`.
- `requests_bounded`: total requests are at most `attempts * (max_hops + 1)`.

The Lean file and a small Odin program print the same table of decisions and `cmp` compares them: `hop_next` over statuses 301, 302, 303, 307, 308, both values of the five booleans, and `(hop, max_hops)` in `(0,0) (0,1) (1,1) (1,2)`, which is 5 × 32 × 4 = 640 rows; and `retry_next` over the rows of table B in section 9. The proof covers these two functions only, not sockets.

**Quint**, `odin/connectors/auth/refresh.qnt`: two clients, one record, one lock. Actions: `begin`, `lock`, `finish` with ok, rejected or failed, `revoke`, `login`, `expire`, `crash`. Invariants:

- a client refreshes only while it holds the lock, so at most one refreshes;
- generations never fall;
- after `revoke`, only `login` makes the record active;
- the number of successful refreshes is at most the number of expiries plus rejected generations.

Witness runs: `reuse_run`, `rejected_run`, `revoke_during_wait_run`, `crash_run`, `forced_run`, `login_after_revoke_run`. The replay in `odin/connectors/auth/replay` drives a real store in `RAVEN_RUN_DIR` through the attempt procedures and compares state, generation, lock owner and refresh count after every step. A crash is replayed by closing the lock descriptor.

## 9. Acceptance

`tests/connector_base/` holds `check.py`, `server.py` (scripted TLS server on `127.0.0.1`, certificates from `tests/provider_transport/loopback_tls/pki.py`), `driver/`, `vectors/` and `mutants.py`. Expected values are written by hand from this document. The server records plaintext requests, connections and times, and is the authority for "what was sent".

**A. Transport, real sockets.** Hosts `api.connector.test` and `other.connector.test`, each with its own certificate and a grant to a loopback port.

| Case | Expected |
| --- | --- |
| GET with a bearer | 200, one request, header present once |
| Certificate for another name, expired, unknown CA, system roots | `Tls_Validation`, `Not_Sent`, 0 plaintext bytes |
| Name resolves to `127.0.0.1`, `10.0.0.1`, `169.254.169.254`, `::1`, `fe80::1`, or to `8.8.8.8` plus `10.0.0.1` in either order; no grant | `Address_Refused`, 0 connects |
| `localhost` through the native resolver, no grant | `Address_Refused`, 0 connects |
| Allowed host redirects to an allowed name that resolves to `10.0.0.1` | `Address_Refused`, 1 connect |
| Redirect api → other | 200, bearer seen by api only |
| Redirect api → other → api | bearer only in the first of three requests |
| Redirect to `http://`, to a host not listed, 307 with a body | `Redirect_Refused`, `Host_Refused`, `Redirect_Refused`; 1 request |
| Endless redirect, `redirects = 3` | `Redirect_Limit`, 4 requests |
| Caller sets `Authorization` or `Cookie`; credential for another host | `Invalid_Request`, 0 connects |
| Server silent after the request, or silent in the handshake; cancel at 300 ms; head limit 10 s | `Cancelled`, 300 to 1000 ms |
| One byte every 100 ms, `total = 1 s` | `Timeout`, 1.0 to 2.0 s |
| Body of 1025 bytes with limit 1024, with length and chunked | `Too_Large` |
| Header of 70 000 bytes | `Protocol` or `Too_Large`, no response returned |
| `Content-Encoding: gzip` | `Encoding` |
| Download of 64 MiB | SHA-256 equal, mode `0600`, resident memory grows by less than 16 MiB |
| Download cut at half, target exists, 404 | no target or target unchanged, no `.part` file left |
| Three pages with cursors `a`, `b`, empty; then a cursor that repeats | `More More Done`; `Cycle` |

**B. Retry, waits recorded by the injected sleep.**

| Request and answers | Requests | Waits in ms | Result |
| --- | --- | --- | --- |
| GET 503, 503, 200; 3 attempts | 3 | 500, 1000 | 200 |
| GET 503 ×3; 3 attempts | 3 | 500, 1000 | 503 response |
| GET 429 with `Retry-After: 2`, 200 | 2 | 2000 | 200 |
| GET 503 with a date 3 s after the injected wall time, 200 | 2 | 3000 | 200 |
| GET 429 with `Retry-After: 120`, limit 30 s | 1 | none | `Rate_Limited`, 120 |
| POST 503, no key, 3 attempts | 1 | none | 503 response |
| POST connection lost, no key | 1 | none | `Io`, `Unknown` |
| POST 503, key `k-1`, 200 | 2 | 500 | 200, same key twice |
| GET 500; GET 404 | 1 | none | response |
| Stream: 10 bytes, then connection lost | 1 | none | `Io`, 10 bytes delivered |

**C. Store, real processes.** The driver reads secrets from standard input. Its refresh callback posts through `transport` to the TLS server.

| Case | Expected |
| --- | --- |
| Six processes acquire one expired record; the server answers after 300 ms | 1 token request, six equal leases, generation 2 |
| Six processes report generation 2 as rejected | 1 token request, generation 3 |
| The holder is killed during its refresh, a second process waits | second completes, 2 token requests, generation 2, no leftover temporary file |
| Service answers `invalid_grant`, six processes | 1 token request, all `Login_Required` |
| Service slower than the lock wait; cancel while waiting | `Busy`; `Cancelled` within 500 ms |
| Revoke while another process refreshes | ends `Revoked`; the token bytes occur in no file under the root |
| Remote revoke fails | `Remote_Revoke_Failed`, token bytes gone |
| Accounts `work` and `home` | independent, both listed, deleting one keeps the other |
| 200 `put` against 2000 `inspect` in another process | each read is a complete record, generations never fall |
| Mode `0644` file, `0755` directory, symbolic link, hard link, extended ACL | `Unsafe`, nothing changed |
| Format version 2; truncated file; name `Work`, `../x`, empty | `Too_New`, `Corrupt`, `Invalid`; file unchanged |

**D. Secrets.** Each run uses canary tokens. No canary may occur in standard output, standard error, any argument list, any file outside `*.cred`, or in the output of `fmt.println` for a `Secret`, `Credential`, `Grant`, `Lease`, `Request` and `Failure`. The driver also asserts deliberately while holding a lease, and its crash output is searched.

**E. Gmail.** The driver builds the shipped configuration, without `GMAIL_FIXTURE`. It takes a lease from the store, opens a client for the `gmail` family with a grant to the TLS server, and calls `gmail.run` for `profile`. Expected: one request `GET /gmail/v1/users/me/profile…` with host `gmail.googleapis.com` and the bearer, and exit 0. With an expired record the token server receives one request first. With the server's certificate for another name: status `transport`, 0 plaintext bytes. The real `noko gmail profile --account work` still answers `denied` and opens no connection.

**F. Mutation controls.** `mutants.py` builds the driver with `-define:CONNECTOR_MUTANT=…`. Each must build, and exactly the named case must fail:

| Mutant | Case that must fail |
| --- | --- |
| `credential_follows` keeps the credential on every hop | redirect api → other |
| `address_unchecked` skips `address_public` | resolves to `10.0.0.1`, connects observed |
| `no_reread` refreshes after the lock without reading again | six processes, 6 token requests |
| `retry_unsafe` treats every method as repeatable | POST 503 without key |
| `revoke_lost` writes the refreshed record without holding the lock | revoke during refresh |

For `address_unchecked`, `dialed` records the address and the test build stops before connecting, so nothing leaves the machine. A clean run comes before and after the mutants.

**Source rules** in `check.py`:

- no file under `odin/cmd` or `odin/connectors` outside `transport` names `Test_Setup` or `Test_Grant`, except Gmail's `when FIXTURE` block and `*_test.odin`;
- `transport` and `auth` contain no environment read, process start or log call;
- `tls.` and `cert_store` occur in `transport` only for `http.tls_wrap` and the test roots;
- the files of `registry` are `registry.odin`, `registry_test.odin` and `family_*.odin`.

## 10. The mise task

Insert after `verify:gmail`, and add `"verify:connector-base"` to the end of `depends` in `[tasks.test]`:

```toml
[tasks."verify:connector-base"]
description = "Verify the connector base: package boundaries, Lean redirect and retry proofs with production vectors, Quint refresh replay, native tests, TLS loopback transport, multi-process credential store, Gmail as consumer and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/connectors/secret --forbid odin/connectors/auth --forbid odin/connectors/transport --forbid vendor --forbid odin/cmd
python -B "$deps" odin/connectors/registry --forbid odin/connectors/auth --forbid odin/connectors/transport --forbid odin/connectors/gmail --forbid vendor --forbid odin/cmd
python -B "$deps" odin/connectors/transport --require odin/connectors/secret --require vendor/odin-http-client --forbid odin/connectors/auth --forbid odin/connectors/registry --forbid vendor/miko --forbid vendor/raven --forbid odin/cmd
python -B "$deps" odin/connectors/auth --require odin/connectors/secret --forbid odin/connectors/transport --forbid odin/connectors/registry --forbid vendor --forbid odin/cmd
python -B "$deps" odin/connectors/gmail --require odin/connectors/transport --require odin/connectors/registry --forbid odin/connectors/auth --forbid odin/cmd
for mode in none speed; do
  for row in secret:N1 registry:N2 transport:N3 auth:N4; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$d/$package-fixture.XXXXXXXX")
    out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$package-$mode" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
done
.raven/raven lean prove odin/connectors/transport/proofs/Hop.lean
.raven/raven quint check odin/connectors/auth/refresh.qnt
odin build tests/connector_base/vectors -vet -out:"$d/vectors"
odin build odin/connectors/auth/replay -vet -out:"$d/replay"
odin build tests/connector_base/driver -vet -debug -out:"$d/driver-debug"
odin build tests/connector_base/driver -vet -o:speed -out:"$d/driver-speed"
odin build odin/cmd/noko -vet -debug -out:"$d/noko"
python -B tests/connector_base/check.py proofs "$d/vectors" "$d/replay" "$d/proofs"
python -B tests/connector_base/check.py run "$d/driver-debug" "$d/noko" "$d/run-debug"
python -B tests/connector_base/check.py run "$d/driver-speed" "$d/noko" "$d/run-speed"
python -B tests/connector_base/mutants.py "$d/mutants"
'''
```

Replace `N1` to `N4` with the real test counts. `check.py proofs` compares the Lean and Odin tables and replays the traces.

## 11. Implementation instructions

Work in this order. Each step compiles and is tested before the next.

1. Run `mise run build:http-tls`. Create `secret/secret.odin` and `secret_test.odin` (copy, limits, wiping with a recording allocator, `fmt` output). Every test file starts with `#+test`.
2. Create `transport/policy.odin` with `hop_next`, `retry_next`, `parse_retry_after`, `resolve_location` and the authority helpers, and `transport/address.odin`. No IO. Tests: each prefix at first, last and both neighbour addresses, all location forms, date limits.
3. Write `proofs/Hop.lean` and `tests/connector_base/vectors/main.odin`. Compare the tables now, before any socket code.
4. Create `transport/resolve_darwin.odin`: one `getaddrinfo_async_start` with `socktype` stream and no family, wait with `mach_msg` in slices of at most 20 ms, copy the records, `freeaddrinfo` in the callback. After a delivered callback the port is consumed and must not be cancelled. Without a delivery, cancel it. Reject a nonzero IPv6 scope.
5. Create `transport/dial_darwin.odin`. State per hop is a struct on the stack of the hop procedure: client, cancel, `total_end`, and the refusal code. The clock is `max(i64)` if cancelled or `now >= total_end`, else the tick. Connect: `CLOEXEC`, `SO_NOSIGPIPE`, non-blocking, `poll` at most 20 ms, `SO_ERROR`, blocking again, `getpeername`. Allocate `http.Tcp_Conn`, set `sock` and `allocator`, call `http.guard_start(&tcp.guard, sock, connect_end, {now = clock, user = state})`, then `http.tls_wrap`. If `guard_start` fails, call `http.tcp_close`. After `tls_wrap` fails, the socket is already closed. On success set `conn.start` and call `conn.set_deadline` with the head limit. For a plain grant build `http.Conn` from the public `tcp_*` procedures and the same clock.
6. Create `transport/transport.odin`: validation, attempt loop, hop loop, `decide` callback, mapping of errors. Order for a failed hop: cancel, then our refusal code, then total time, then the client's error. The `decide` callback copies `Location` or `Retry-After` into fixed buffers and rejects the head when another hop or attempt follows. Put the wiping allocator into `Client`, since responses free through it.
7. Create `transport/file_darwin.odin`, `transport/pager.odin` and `transport/transport_other.odin`.
8. Write `server.py`, the transport part of `driver` and tables A and B. Run them before starting the store.
9. Create `auth/decide.odin`, `auth/record.odin` (encode, decode, zero buffers), `auth/fs_darwin.odin` (walk without links, owner, mode, links, ACL; follow `odin/connectors/host/fs_darwin.odin`), `auth/store_darwin.odin` and `auth/auth_other.odin`.
10. Write `refresh.qnt` and the replay, then tables C and D.
11. Create `registry/registry.odin`, `registry_test.odin` and `family_gmail.odin`: hosts and credential host `gmail.googleapis.com`, header `Authorization`, prefix `Bearer `, and one operation per entry of `gmail.Operation` with effect `Read` and the read-only scope.
12. Change Gmail as in section 6 and adapt the one rule in `tests/gmail/check.py`. Do not change its counts, traces or expected request numbers. Write table E.
13. Write `mutants.py`, then add the mise task and the entry in `[tasks.test]`.
14. Write `docs/migration/noko-connector-guide.md`, at most two pages: the four packages in one sentence each; a complete example family file; an example fetch with lease, client, credential and mapping of failures; how to page, download and send with an idempotency key; a checklist (no secret in URL, argument, environment or error; `Send` and `Write` need their own permission; no hardcoded model name; agent steps keep full access as default; tests use `Test_Setup` and loopback only); what to do on 401 (acquire once with `rejected`, then stop). Add one paragraph to `ODIN-PACKAGES.md`.
15. Run, in this order and in the foreground with at most two jobs: `mise run verify:connector-base`, `mise run verify:gmail`, `mise run build:noko`, `mise run verify:packages`, `python -B tests/provider_transport/check.py`, `python -B scripts/check-test-tags.py`, `git diff --check HEAD`. Record exit codes and log paths in the notes. Report a check that did not run as not run.

Do not edit `odin/cmd/noko/main.odin` or `odin/operator`; this slice needs neither. Do not edit `odin/approot`, `odin/providertransport`, `odin/connectors/catalog`, `odin/connectors/host` or `vendor/`.

## 12. Deliberately open

- **Default store location.** `auth.open` takes an absolute path. The proposed default is `HOME/.noko/nokoapp/connectors`. `odin/approot` belongs to the slice `noko-run-defaults` now, so N33 adds the area.
- **Sign-in, OAuth forms and token parsing** (N33), real Gmail (N34), and a command to list, revoke or delete accounts. Until then the store has no user interface.
- **Moving `modelfetch` and plugin downloads to this transport.** Both work today, and their gates pin the current behaviour.
- **Connection reuse, HTTP/2, compression, resumed downloads, proxies and random jitter** for retries.
- **Path-relative redirects** such as `next/page` are refused.
- **IPv6-only networks with NAT64** are refused, as in Rust.
- **Linux and Windows** return `Unsupported`.

What stays unverified even when every check passes: real services, public DNS, the system trust store with a real certificate chain, and behaviour on a network without IPv4.

### Duplication seen

- The public-address table now exists here and in the provider transport, whose gate forbids importing it. Merge them when that gate is next revised.
- A wiping allocator exists in `odin/modelfetch/https.odin:31` and here.
- Walking a private directory exists in `odin/connectors/host`, `odin/localconfig` and `odin/configtoml`, and now in `auth`.

### Gekko gaps

None. This slice has no window, drawing or input code, and I read no Emaki or Bukko source, so I cannot list duplicates between them.
