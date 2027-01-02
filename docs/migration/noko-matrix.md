# Matrix messages become jobs, and results are posted back

Slice `noko-matrix`, item N24, base `bed8abe`. Rust reference `3c7ee38`.
Status: implemented, type checked (`odin check`), **not built, tested or proved**. N24 stays open until `verify:matrix`
passes. The Quint model was never parsed and no test, mutant or replay was run. Deviations are in section 21.

**Warning:** with a Matrix configuration, **every member of the room can start jobs, and agents have full access by
default**.

It extends [noko-specialist-serve.md](noko-specialist-serve.md). The connector rules are in
[noko-connector-guide.md](noko-connector-guide.md).

Terms: a **lane** is a thread of `serve` that talks to the homeserver. The **position** is the `next_batch` value
of the last accepted sync page. A **send** is one message posted to the room, one outbox row.

## 1. Verified gap

| Claim | Evidence at the base |
| --- | --- |
| Only a loopback fixture configuration passes validation, and it is then refused | `spec_transport_reason` (`odin/cmd/noko/specialist_exec_darwin.odin:418`), `Matrix loopback delivery is not ported` (`:638`) |
| `--workflow`, `--specialist-config` and `--variables` are checked for `serve` but never used | `specialist_exec_darwin.odin:640-650` |
| `continuations` is always empty | `specialist_exec_darwin.odin:707` |
| Outbox rows leave the store only in the mock | `deliver_mock_outbox` (`odin/specialisthost/lifecycle_darwin.odin`), called at `specialist_exec_darwin.odin:597` |
| The outbox already has the columns for a recipient, retry, fence and receipt. Nothing fills them | `SCHEMA` in `odin/specialisthost/store_darwin.odin` |
| A finished job stores its state, not its answer | `host.finish_dispatch(...)` at `specialist_exec_darwin.odin:322`; the result is released unread |
| No Matrix client exists | no `odin/connectors/matrix`; the registry has `gmail`, `google`, `web` |

Corrections to the audit (`noko-remaining.md`, rows "specialist serve" and N24):

* The continuous form exists since N23, so "only `--once`" is out of date.
* The new package cannot be called `matrix`: that is an Odin keyword. The directory is `odin/connectors/matrix`, the
  package name `connector_matrix`.
* Besides `matrix.rs` and `intake.rs`, the work covers `config.rs`, `http.rs`, `worker.rs`, `serve.rs` and the
  metadata table and trigger of `crates/core/noko-specialist`.
* Rust posts only state changes, and never gives the message text to the workflow. A plain port would not do what the
  title says. Section 4, rows 1 and 2, close this.

## 2. User journey

`transport.json`:

```json
{"matrix":{"homeserver":"https://matrix.example.org","roomId":"!abc:example.org","accountId":"noko",
           "localUserId":"@noko:example.org","accessTokenEnvironment":"NOKO_MATRIX_TOKEN"}}
```

```console
$ noko specialist serve --transport-config transport.json --workflow answer --specialist-config s.json \
    --authorize-launch --claude /abs/claude --home /abs/home --state-root jobs
specialist: matrix: first start, only messages from now on become jobs
```

In the room:

```text
Ann:   what is the capital of France?
noko:  task matrix-c4d4... is queued
noko:  task matrix-c4d4... is owned by specialist-runner and queued
noko:  task matrix-c4d4... is running
noko:  task matrix-c4d4... is completed

       Paris
Ann:   /status
noko:  matrix-c4d4...: completed
Ann:   /cancel matrix-77aa...
noko:  Cancellation requested for matrix-77aa....
```

The catalog workflow `answer` has a literal node whose whole text is `{{message}}`. A message in a thread is answered in that thread.
`--once` does one intake, runs the jobs, delivers, prints the usual JSON line and ends. Ctrl-C or SIGTERM ends the
service with `{"mode":"durable_supervised_lanes"}` and exit 0.

**Every member of the room can start jobs**, and agents have full access by default. The command help is unchanged;
this warning must stand in this document and in `noko-specialist-serve.md`. An allow list is left open.

## 3. Invariants

1. **Position and jobs move together.** Accepted messages and the new position are one transaction. It commits only
   if the stored position is still the one the request was based on.
2. **One event, one job.** The task id comes from the event id. A known event is skipped and never resets a job.
3. **Own messages start nothing.** Events of `localUserId`, notices and edits are ignored.
4. **Isolation.** `/status` and `/cancel` see only tasks of the same account, sender, room and thread.
5. **Order.** Sends of one task leave in outbox order. An unfinished send blocks only its own task.
6. **Stable transaction id.** Every repeat of a send uses the same id and body, so the homeserver drops duplicates.
7. **Fence.** Only the attempt that holds the current generation can settle a send.
8. **No blind repeat.** A send with an unknown result is repeated for 20 minutes at most, then it is `uncertain` and
   waits for `reconcile --event-id`. The time runs from the start of the first attempt with an unknown result. A later
   503, 401 or refused connection does not restart it. A crash during an attempt counts as an unknown result.
9. **The token stays private.** It goes only to the configured host, and never into a message, store, URL or reply.
10. **The network cannot stop jobs.** HTTP runs only in lanes. The main thread keeps the lease and runs jobs.
11. **Nothing foreign is sent.** Rows without a room (CLI and mock jobs) and rows of another room or account stay untouched.

## 4. Differences from Rust

| # | Rust | Here | Reason |
| --- | --- | --- | --- |
| 1 | the message body never reaches the workflow | a `literal` node whose whole text is `{{message}}` gets it | otherwise a message cannot be a job. Opt-in: without the placeholder nothing changes |
| 2 | posts only states | `completed` of a Matrix job also carries the result, up to 8 KiB | "results are posted back" |
| 3 | any network error ends the service | the lane retries after 1, 2, 4 ... 60 s and notes a new problem once | a service must survive a short outage |
| 4 | sync every 250 ms | long poll of 25 s | far fewer requests, faster reaction |
| 5 | unfiltered sync, 1 MiB | filter for this room and `m.room.message`, 50 events, 16 MiB | an unfiltered first sync easily exceeds 1 MiB and would then fail forever |
| 6 | the first sync turns old messages into jobs | the first sync only stores the position | old messages must not start full access agents. `--cursor` starts from a chosen position |
| 7 | one position under the key `matrix` | one per homeserver, user and room | a changed configuration must not reuse a foreign position |
| 8 | transaction id `outbox-N` | hash of row id, task, time and payload | `outbox-N` repeats in every new store, and the homeserver would swallow the message. Replies still show `outbox-N` |
| 9 | `m.text` | `m.notice`; incoming notices are ignored | two bots in a room would otherwise start each other's jobs endlessly |
| 10 | edits (`m.replace`) become new jobs | ignored | one request would run twice |
| 11 | an unknown result is `uncertain` at once | repeated with the same id for 20 minutes first, also across later known failures | safe because of the id, and it avoids manual work |
| 12 | 401 marks the message as permanently failed | the message stays, the service ends with exit 1 | an expired token must not discard messages |
| 13 | rows of another room are marked failed | left untouched | the old configuration may come back |
| 14 | an event that conflicts with a stored task ends intake | skipped | one event must not block the room forever |
| 15 | any port, any address | port 443 of a public DNS name | limit of the shared transport; see section 14 |
| 16 | control requests appear in `/status` | left out before the limit of 20 | they are not jobs |
| 17 | a page without `next_batch` is accepted | treated as a bad answer and retried | it would be read again forever |

Kept: configuration fields and texts, Bearer token, 30 s, no redirects, retryable statuses 408, 425, 429 and 5xx,
Retry-After up to 60 s, id forms, routes, the cut at 32768 characters, message texts, reply fields.

## 5. Packages

| Package | Content | Must not import |
| --- | --- | --- |
| `odin/specialist` (new file `matrix.odin`) | pure decisions | anything but `core` |
| `odin/connectors/matrix` (`connector_matrix`) | configuration, sync, send | `specialisthost`, `cmd`, `auth`, `vendor/miko` |
| `odin/connectors/registry` | field `configured_host`, new `family_matrix.odin` | unchanged |
| `odin/specialisthost` (new file `matrix_darwin.odin`) | schema and transactions | `odin/connectors` |
| `odin/specialistmatrix` (`specialist_matrix`, new) | the two lanes | `odin/cmd`, `odin/flowrun`, `auth` |
| `odin/specialistcli` (new file `message.odin`) | `{{message}}` rewrite | unchanged |
| `odin/cmd/noko` | wiring | |

`odin/specialistmatrix` exists so that a test driver can run the real lanes against loopback TLS. Only the driver fills
`transport.Test_Setup`; `cmd/noko` leaves the field out, and the gate checks that no line there sets it. No edit of `main.odin`, `odin/operator` or
`connectors/catalog` is needed.

## 6. `odin/specialist/matrix.odin`

```odin
Matrix_Route :: enum u8 {Work, Status, Cancel}

matrix_route :: proc(body: string) -> Matrix_Route       // first word, ASCII case ignored
matrix_route_name :: proc(route: Matrix_Route) -> string // "work", "status", "cancel"
matrix_cancel_target :: proc(body: string) -> string     // second word, or ""; borrowed

// has_* says whether a position is stored now and was stored at the request.
matrix_page_admit :: proc(has_now, had_then, equal: bool) -> bool // has_now == had_then && (!has_now || equal)

RESEND_WINDOW_S :: 1200
BACKOFF_MAX_MS :: 60_000

Send_Outcome :: enum u8 {
	Sent,    // receipt received
	Retry,   // certainly not posted, or a retryable status
	Refused, // permanent status, or a row that can never be sent
	Halt,    // the service cannot go on: 401, or the address is refused
	Unknown, // it may have been posted
}
Send_Next :: enum u8 {Delivered, Retry, Permanent, Uncertain}

// has_first: an earlier attempt had an unknown result. The first such attempt began age_s seconds ago.
matrix_send_admit :: proc(has_first: bool, age_s: i64) -> bool      // !has_first || age_s < RESEND_WINDOW_S
// was_unknown: an attempt before this one had an unknown result or never settled.
// age_s: since the start of the first attempt that counts, which is this one if !was_unknown.
matrix_send_next :: proc(outcome: Send_Outcome, age_s: i64, was_unknown: bool) -> (next: Send_Next, keep_first: bool)
matrix_settle_admit :: proc(delivering, generation_matches: bool) -> bool // both
matrix_backoff_ms :: proc(failures: int, retry_after_s: i64) -> i64
```

`matrix_send_next`:

| Outcome | Next | keep_first |
| --- | --- | --- |
| Sent | Delivered | no |
| Refused | Permanent | no |
| Retry or Halt, not `was_unknown` | Retry | no |
| Retry or Halt, `was_unknown`, age < window | Retry | yes |
| Retry or Halt, `was_unknown`, otherwise | Uncertain | no |
| Unknown, age < window | Retry | yes |
| Unknown, otherwise | Uncertain | no |

A known failure says only that *this* attempt posted nothing. It says nothing about an earlier unknown one, so it must
not restart the window. `Refused` after an unknown attempt stays permanent: nothing is sent again.

`matrix_backoff_ms`: with `retry_after_s >= 0` the value is `clamp(retry_after_s, 1, 60) * 1000`. Otherwise
`min(1000 << (clamp(failures, 1, 7) - 1), 60_000)`.

## 7. `odin/connectors/matrix`

`config.odin`:

```odin
Config :: struct { // strings owned by allocator
	allocator:   runtime.Allocator,
	base:        string, // "https://host[/path]" without a final slash
	host:        string, // lower case
	room, account, user, token_environment: string,
}
Config_Error :: enum u8 {None, Unreadable, Homeserver, Fields, Fixture_Token, Token_Source, Wrike, Memory}

config_parse :: proc(text: string, out: ^Config, allocator := context.allocator) -> Config_Error // out is empty on error
config_destroy :: proc(c: ^Config)
config_error_text :: proc(e: Config_Error) -> string // static
```

| Error | Text |
| --- | --- |
| Unreadable, Memory | `cannot read transport config`, `out of memory` |
| Wrike (non-null `wrike`) | `Wrike transport is not supported` |
| Homeserver | `Matrix homeserver must be an HTTPS URL` |
| Fields | `Matrix transport requires accountId, localUserId, and roomId` |
| Fixture_Token (`fixtureAccessToken` non-null) | `Matrix fixtureAccessToken needs a mock scenario` |
| Token_Source (`accessTokenEnvironment` missing or not a variable name) | `Matrix transport requires exactly one token source` |

Checks run in this order: JSON, wrike, homeserver, fields, token. Fields are nonblank text, at most 512 bytes,
without control characters. The homeserver has scheme `https`, no user, query, fragment, backslash, `%`, space or
control character, at most 2048 bytes, and no port or `:443`. The host must pass the same rule as a registry host
(lower-cased DNS name with a dot, not an address). A variable name matches `[A-Za-z_][A-Za-z0-9_]*`, at most 128
bytes. Unknown fields are ignored. No text quotes a value.

`client.odin`:

```odin
SERVICE :: "matrix"
TIMELINE_LIMIT :: 50
BODY_CHARACTERS :: 32768
LONG_POLL_MS :: 25_000
MAX_POSITION :: 4096

Session :: struct { // everything borrowed
	config: ^Config,
	client: ^transport.Client,
	token:  secret.Secret,
	cancel: ^transport.Cancel,
}

Event :: struct {id, sender, thread, body: string}
Page :: struct { // temporary allocator
	next:    string,
	events:  []Event, // room order
	limited: bool,    // the server left out older messages
}
Poll_End :: enum u8 {Page, Retry, Halt, Cancelled}
Poll_Report :: struct {
	end: Poll_End, status: int, code: transport.Code,
	retry_after_s: i64, // -1 if none
}

Send_Report :: struct {
	outcome: sp.Send_Outcome, receipt: string, // temporary allocator
	status: int, code: transport.Code, retry_after_s: i64,
}

poll :: proc(s: ^Session, since: string, wait_ms: int) -> (Page, Poll_Report)
send :: proc(s: ^Session, txn, thread, text: string) -> Send_Report

page_parse :: proc(body: []u8, room, user: string) -> (Page, bool) // pure
receipt_parse :: proc(body: []u8) -> (string, bool)                // pure
encode :: proc(b: ^strings.Builder, value: string) -> bool         // all of the value or nothing
sync_url :: proc(c: ^Config, since: string, wait_ms: int) -> (string, bool)
send_url :: proc(c: ^Config, txn: string) -> (string, bool)
send_body :: proc(thread, text: string) -> string                  // empty when it cannot be built
```

A URL value is 1 to 512 bytes without control characters and is percent encoded. Each URL and body is built in one
temporary allocation of its full size. A failed allocation sends nothing: `poll` answers `Retry` and `send` answers
`Retry`, both with the code `Memory`, and the next attempt has the same bytes and transaction id.

The import `sp "../../specialist"` is only for `Send_Outcome`.

**Sync.** `GET {base}/_matrix/client/v3/sync?timeout={wait_ms}&filter={F}` and `&since={position}` if not empty.
`since` is encoded like every URL value but with the limit `MAX_POSITION`. `F` is the encoded text below; the
room is written as a JSON string:

```json
{"account_data":{"types":[]},"presence":{"types":[]},"room":{"account_data":{"types":[]},"ephemeral":{"types":[]},"rooms":["ROOM"],"state":{"types":[]},"timeline":{"limit":50,"types":["m.room.message"]}}}
```

Limits: `attempts = 1`, `redirects = 0`, `body = 16 MiB`, `head = 40 s`, `idle = 30 s`, `total = 60 s`. With
`wait_ms = 0` head and total are 30 s. 50 events of at most 64 KiB, tripled by `\u` escapes, stay below 16 MiB.

**Page.** Check UTF-8, then parse into the temporary allocator. The document must be an object with a text `next_batch`
of 1 to 4096 bytes. A missing room is an empty page. An event is taken only if all of these hold, otherwise it is skipped:
An absent `rooms`, `join`, room section, `timeline`, `events` or `limited` means nothing there. One that is present with
another JSON type, `null` included, makes the answer bad: it is retried and the position does not advance. Rooms other
than the configured one are not examined.

* `type` is `m.room.message`; `event_id` has 1 to 512 bytes, `sender` 1 to 512, both without control characters;
* `sender` is not `user`; `content.body` is text, not blank, without U+0000;
* `content.msgtype` is not `m.notice`; `content.m.relates_to.rel_type` is not `m.replace`.

The body is cut after 32768 characters. The thread is `event_id` of a relation with `rel_type` `m.thread` and the same
id limits; any other relation gives an empty thread.

| Sync answer | End |
| --- | --- |
| 2xx and a good page | Page |
| 408, 425, 429, 5xx, or 2xx with a bad page | Retry |
| any other status, also 3xx | Halt |
| code `Host_Refused`, `Address_Refused`, `Invalid_Request`, `Unsupported` | Halt |
| code `Cancelled` | Cancelled |
| any other code | Retry |

**Send.** `PUT {base}/_matrix/client/v3/rooms/{room}/send/m.room.message/{txn}` with `Content-Type: application/json`
and `{"body":TEXT,"msgtype":"m.notice"}`, plus
`"m.relates_to":{"event_id":THREAD,"rel_type":"m.thread"}` for a thread. Total 30 s, response body 1 MiB. Leave
`idempotency_key` empty: the transaction id is in the path.

| Send answer | Outcome |
| --- | --- |
| 2xx with a receipt: text, starts with `$`, 2 to 512 bytes, no white space or control character | Sent |
| 2xx without one | Unknown |
| 401 | Halt |
| 408, 425, 429, 5xx | Retry |
| any other status | Refused |
| failure with `delivery == .Not_Sent` and code `Host_Refused` or `Address_Refused` | Halt |
| any other failure with `.Not_Sent` | Retry |
| any other failure | Unknown |

Both calls destroy the `transport.Response` on every path. With one attempt the transport returns 429 as a response,
so read `Retry-After` with `transport.header`. Accept 1 to 9 digits; anything else is -1, as in Rust.

**Registry.** `Family` gets `configured_host: bool, // the user's configuration names the one host`. In
`table_validate`, such a row needs `any_host == false`, no `hosts`, no `credential_hosts` and a nonempty
`credential_header`. All other rows keep their rules. `family_matrix.odin`: id `matrix`, title `Matrix`, header
`Authorization`, prefix `Bearer `, operations `sync` (Read) and `message_send` (Send), both with scope `room`. The
lane package gives `transport.client_open` exactly `{config.host}`, and the credential names the same host.

## 8. `odin/specialisthost`

### 8.1 Schema

Append to `EXTENSION_TABLES` (rename it `EXTENSIONS`):

```sql
CREATE TABLE IF NOT EXISTS specialist_intake_metadata (task_id TEXT PRIMARY KEY, account_id TEXT NOT NULL, actor_id TEXT NOT NULL, room_id TEXT NOT NULL, thread_id TEXT NOT NULL, route TEXT NOT NULL, source_event_id TEXT NOT NULL)
CREATE TABLE IF NOT EXISTS specialist_matrix_sends (seq INTEGER PRIMARY KEY, first_sent_at TEXT NOT NULL, latched INTEGER NOT NULL DEFAULT 0)
CREATE TRIGGER IF NOT EXISTS specialist_outbox_recipient AFTER INSERT ON specialist_outbox WHEN EXISTS(SELECT 1 FROM specialist_intake_metadata WHERE task_id=NEW.task_id) BEGIN UPDATE specialist_outbox SET (account_id,actor_id,room_id,thread_id)=(SELECT account_id,actor_id,room_id,thread_id FROM specialist_intake_metadata WHERE task_id=NEW.task_id) WHERE seq=NEW.seq; END
CREATE INDEX IF NOT EXISTS specialist_outbox_matrix_room ON specialist_outbox(room_id,account_id) WHERE room_id IS NOT NULL AND state NOT IN ('delivered','permanent_failure')
CREATE INDEX IF NOT EXISTS specialist_outbox_matrix_task ON specialist_outbox(task_id) WHERE room_id IS NOT NULL AND state NOT IN ('delivered','permanent_failure')
```

Three more indexes keep the job looks away from ended tasks:

```sql
CREATE INDEX specialist_tasks_state ON specialist_tasks(state,task_id)
CREATE INDEX specialist_continuations_task ON specialist_continuations(task_id,id)
CREATE INDEX specialist_dispatches_task ON specialist_dispatches(task_id,state)
```

The settlement listing and `next_dispatchable` name the first one with `INDEXED BY`; only write stores run them.
The other looks work without an index, so a store opened read only needs none.

A write open looks for all ten objects by name, without regard to ASCII case. An owned name that is another kind of
object, that more than one object holds (SQLite lets a trigger share the name of an index or a table), or an index or
the trigger with another definition, is `Foreign_Store` and nothing is added. Tables are admitted by name. The missing
objects are added in one writer transaction that looks again, so a rival upgrade is accepted and a failure adds
nothing. A current store is only read. The stored format is otherwise unchanged; an older binary ignores the indexes.

**Trap.** `get_cursor` uses `extensions_present` today. With the other objects in that count, an older store opened read only would look
as if it had no position, and the mock would replay its events. Add `cursors_present(db)`, which looks only for
`specialist_provider_cursors`, and use it in `get_cursor`. It matches that name without regard to ASCII case, as SQLite
and the writer do, so a table of another spelling does not hide its position.

`specialist_matrix_sends` holds the time of the first attempt whose result may be unknown. The outbox has no column for
it, and `created_at` is wrong: after a long outage every row would be too old at its first attempt. `latched` is 1 when
an attempt *before* the current one had an unknown result or never settled. Settle needs it, because the row itself
also exists during a first attempt. Between attempts a row exists only for a send with an unknown result.
`fence` and `reconcile_delivery` remove the row in the same transaction as they end the retries. `reconcile_delivery`
also removes a row that an earlier fence left behind.

### 8.2 `matrix_darwin.odin`

```odin
Matrix_Scope :: struct {account, room: string}

Matrix_Event :: struct {
	id, task_id, actor, thread, body: string,
	route: sp.Matrix_Route,
}

Matrix_Page :: struct {
	key:     string, // name of the position
	old:     string, // the stored position that the request saw
	has_old: bool,
	next:    string,
	events:  []Matrix_Event,
}

Matrix_Send :: struct { // temporary allocator
	seq, generation: i64,
	event_id, txn, thread, text: string,
}

matrix_task_id :: proc(event_id: string) -> string // "matrix-" and 48 hex digits of SHA-256(event_id)
matrix_position_key :: proc(base, user, room: string) -> string // "matrix:" + deterministic_id({base, user, room})

// Appends the ids of the new events to accepted (temporary allocator texts).
// .Conflict means that the position moved. Nothing is written then.
matrix_accept :: proc(store: ^Store, scope: Matrix_Scope, page: Matrix_Page, accepted: ^[dynamic]string) -> Status

// routing is a canonical object with body "". Returns the continuation ids it changed, by id.
matrix_route_waiting :: proc(store: ^Store, scope: Matrix_Scope, routing: string) -> ([dynamic]string, Status)

matrix_send_waiting :: proc(store: ^Store, scope: Matrix_Scope) -> (waiting: bool, status: Status) // read only
// expired: how many sends this call set to uncertain.
matrix_send_begin :: proc(store: ^Store, scope: Matrix_Scope) -> (send: Matrix_Send, found: bool, expired: int, status: Status)
matrix_send_settle :: proc(store: ^Store, seq, generation: i64, outcome: sp.Send_Outcome, receipt: string, retry_ms: i64) -> (sp.Send_Next, Status)
```

**`matrix_accept`**, one immediate transaction:

1. Read the position for `key`. `sp.matrix_page_admit` false: roll back, `.Conflict`.
2. For each event: skip it if a task with `task_id` or a continuation with id `event.id` exists. Otherwise insert, in
   this order, metadata, task, continuation. The metadata comes first so that the trigger also fills the first outbox row.
   Principal: `deterministic_id({account, actor, room, thread})`. Request hash: `request_hash(principal, body)`.
3. `Work`: task `queued`, version 0. The payload is `json_object('body',?,'route','work')`.
4. `Status` and `Cancel`: insert the task directly as `cancelled`, version 1. The insert trigger writes one row.
   Update that row (`max(seq)` of the task) to operation `control` and payload `json_object('message',?)`. The continuation has the
   route name, so it is never dispatched.
5. Store `next`, commit. Fill `accepted` only after the commit succeeded.

Every insert and update must change exactly one row, otherwise `.Store_Failed`.

`/status` text: the lines of
`SELECT t.task_id || ': ' || t.state FROM specialist_tasks t JOIN specialist_intake_metadata m ON m.task_id=t.task_id WHERE t.principal=?1 AND m.route='work' ORDER BY t.created_at DESC,t.rowid DESC LIMIT 20`,
or `No visible tasks.`

`/cancel <id>`: the task must exist with the same principal and route `work`. Split `cancel` into `cancel` and a
private `cancel_locked` without begin and finish, and use the latter. Text `Cancellation requested for <id>.`; for a
missing target, foreign task or refused transition `No visible task was cancelled. Use /cancel <taskId>.` The three
cases look the same on purpose. A store failure rolls the page back.

**`matrix_route_waiting`**, one transaction, at most 200 rows per call:

```sql
SELECT c.id FROM specialist_continuations c JOIN specialist_tasks t ON t.task_id=c.task_id JOIN specialist_intake_metadata m ON m.task_id=t.task_id WHERE t.state='queued' AND m.route='work' AND m.account_id=?1 AND m.room_id=?2 AND CASE WHEN json_valid(c.payload) THEN COALESCE(json_extract(c.payload,'$.route')='work',0) ELSE 0 END ORDER BY c.id LIMIT 200
UPDATE specialist_continuations SET payload=json_set(?2,'$.body',json_extract(payload,'$.body')) WHERE id=?1
```

The caller repeats while a call returns 200 ids. The new payload has no `route`, so a repeat changes nothing.

**`matrix_send_begin`**, one transaction. The oldest unfinished row of each task is its head; `?3` is now:

```sql
SELECT o.seq FROM specialist_outbox o WHERE o.room_id=?1 AND o.account_id=?2 AND o.room_id IS NOT NULL AND o.state NOT IN ('delivered','permanent_failure') AND NOT EXISTS(SELECT 1 FROM specialist_outbox p WHERE p.task_id=o.task_id AND p.seq<o.seq AND p.room_id IS NOT NULL AND p.state NOT IN ('delivered','permanent_failure')) AND (o.state='pending' OR (o.state='retryable_failure' AND o.next_retry_at<=?3) OR (o.state='delivering' AND o.stale_after<?3)) ORDER BY o.seq LIMIT 1
```

The state names must stay literals: SQLite uses a partial index only then. `matrix_send_waiting` runs the same
statement without a transaction, so an idle service takes no write lock.

Read the row, then its age: now minus `first_sent_at`, 0 without a row in `specialist_matrix_sends`. If
`sp.matrix_send_admit` is false, set `uncertain`, delete the first-sent row and look for the next head, at most 200 times per call.
Otherwise set `delivering`, `generation+1`, `event_id='outbox-N'`, `stale_after` = now + 60 s, and write the first-sent
row, which must change exactly one row:

```sql
INSERT INTO specialist_matrix_sends(seq,first_sent_at,latched) VALUES(?1,?2,0) ON CONFLICT(seq) DO UPDATE SET latched=1
```

This happens *before* the request, so a crash keeps the time. A row that is already there comes from an unknown result
or from an attempt that never settled; it keeps its `first_sent_at` and is latched.

`txn = deterministic_id({event_id, task_id, created_at, payload})`. Text: `$.message` if it is text, else for operation `ownership`
`task T is owned by O and S`, else `task T is S` (`O` is `nobody` for a null owner).

**`matrix_send_settle`**, one transaction. Read state and generation; `sp.matrix_settle_admit` false: roll back,
`.Delivery_Fence`. Read `first_sent_at` and `latched`; begin wrote them, so a missing row is `.Store_Failed`. Then
`sp.matrix_send_next(outcome, now - first_sent_at, latched)`:

| Next | Row |
| --- | --- |
| Delivered | `delivered`, `remote_receipt_id`, both times NULL |
| Retry | `retryable_failure`, `next_retry_at` = now + `retry_ms` rounded up to seconds, `stale_after` NULL |
| Permanent | `permanent_failure` |
| Uncertain | `uncertain` |

Delete the first-sent row unless `keep_first`; otherwise leave it unchanged, and the next begin latches it. So a
homeserver that is down for hours does not make rows uncertain if every attempt had a known failure. If one attempt was
unknown, the row becomes `uncertain` 20 minutes after that attempt began, whatever the later answers were.

| Attempts | First-sent row | Result |
| --- | --- | --- |
| Retry, Retry, ... for hours | deleted each time | repeated until it is sent |
| Unknown, then Retry or Halt before 20 minutes | kept with the first time | repeated |
| Unknown, then Retry or Halt, then 20 minutes over | kept until then | `uncertain` in begin or in settle |
| crash, stale, then Retry | kept with the time of the crashed attempt | as after Unknown |

### 8.3 `finish_dispatch`

Add a last parameter `answer := ""`. After the task update, still in the transaction, if `succeeded` and `answer` is
not empty:

```sql
UPDATE specialist_outbox SET payload=json_set(payload,'$.message',?2) WHERE seq=(SELECT max(seq) FROM specialist_outbox WHERE task_id=?1) AND room_id IS NOT NULL
```

`?2` is `task T is completed`, an empty line and the answer. Zero changed rows is right for a CLI job. The caller passes
only valid UTF-8 without U+0000.

## 9. `odin/specialistmatrix`

```odin
package specialist_matrix

Note_Proc :: #type proc(text: string) // one full line without a line end; called from both lanes

Settings :: struct { // borrowed until close
	config:         ^mx.Config,
	root:           string, // job root
	open_directory: proc(path: string) -> i32,
	routing:        string, // canonical object, or "" without --workflow
	position:       string, // --cursor, or ""
	test:           ^transport.Test_Setup, // nil in every command
	note:           Note_Proc,
}

Halt :: enum u32 {None, Store, Sync_Refused, Send_Refused, Address, Unreachable, Memory}
halt_text :: proc(h: Halt) -> string

Lane_Kind :: enum u8 {Intake, Delivery}

Lane :: struct {
	thread: ^thread.Thread,  // owned by the main thread
	store:  host.Store,      // used only by the lane while it runs
	client: transport.Client,
	first, second: [dynamic]string, // --once report, context.allocator; read after join or stop. Stays empty without once
}

Lanes :: struct { // must not move between open and close
	settings: Settings,
	token:    secret.Secret,
	cancel:   transport.Cancel,
	halt:     u32, // atomic Halt; the first one stays
	hosts:    [1]string,
	lanes:    [Lane_Kind]Lane,
}

open :: proc(l: ^Lanes, s: Settings, token: string) -> Halt // copies the token; nothing is left behind on failure
start :: proc(l: ^Lanes, kind: Lane_Kind, once: bool) -> bool
done :: proc(l: ^Lanes, kind: Lane_Kind) -> bool
halted :: proc(l: ^Lanes) -> Halt
join :: proc(l: ^Lanes, kind: Lane_Kind) // waits and releases the thread
stop :: proc(l: ^Lanes)                  // cancel, then join both; safe twice
close :: proc(l: ^Lanes)                 // stop, then stores, clients, lists, token
```

| Halt | Text |
| --- | --- |
| Store | `specialist service lost its store or lease` |
| Sync_Refused | `Matrix sync was refused; check homeserver, token and --cursor` |
| Send_Refused | `Matrix refused the access token` |
| Address | `Matrix homeserver address is not allowed` |
| Unreachable (`--once` only) | `Matrix homeserver did not answer` |
| Memory | `out of memory` |
| Cursor_Conflict (`--once` only) | `another service moved the Matrix position; nothing was taken` |

`open` opens both stores with `.Write` (the caller created the store) and both clients on the main thread.

Only a lane started with `once` appends to `first` and `second`. A continuous service would otherwise grow with every message.

**Intake lane.** Each step runs under `runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()`.

1. Once: route waiting continuations if `routing != ""`.
2. Read the stored position. `since` = `settings.position` for the first good page if given, else the stored one.
3. `poll` with 0 ms if `once` or if `since` is empty, else 25 s.
4. `Page`: without any `since` drop the events and note `first start, only messages from now on become jobs`. If
   `limited` and `since` is not empty, note `older messages were left out`. Map the events and call `matrix_accept`. `.Conflict`: nothing
   of the page is stored and `settings.position` is used up. With `once` set `Cursor_Conflict` and end. Otherwise
   continue from the stored position (counts as a failure for the backoff). Route again if events were accepted.
5. `Retry`: with `once` set `Unreachable` and end. Otherwise note a new problem and wait `matrix_backoff_ms`.
6. `Halt`: `Address` for an address or host code, else `Sync_Refused`. `Cancelled`: end.

**Delivery lane.** Loop: `matrix_send_waiting`; if nothing waits, end with `once`, else wait 250 ms. Otherwise begin,
send, settle. `Retry` passes `matrix_backoff_ms(failures, retry_after_s)`; `failures` counts consecutive unsuccessful sends in the
lane. After a `Retry` or `Unknown` the lane itself also waits that time, so that a backlog of many tasks does not hammer a failing
server. With `once` it ends instead and sets `Unreachable`. `Refused` notes `a message was refused` with the status, `Uncertain` notes
`delivery of outbox-N is uncertain, see specialist reconcile`, whichever outcome led to it. If begin reports `expired > 0`, the
lane notes `N deliveries are uncertain, see specialist reconcile`, also when `found` is false. `Halt` settles the row first, then sets `Address` or `Send_Refused`.
`.Delivery_Fence` from settle is not an error: another process owns the row now.

On cancel a running request returns `Cancelled`. The row is settled as `Retry` (`.Not_Sent`) or `Unknown`, with
`retry_ms` 1000, before the lane ends.

Waits are slices of at most 50 ms that look at `cancel`. Notes start with `specialist: matrix: ` and contain only
fixed text, a status number, a count, `transport.code_text` and `outbox-N`. A problem is noted when its text differs from the last one of the lane;
one success clears that.

## 10. `odin/cmd/noko`

New file `specialist_matrix_darwin.odin`:

```odin
Spec_Matrix :: struct {
	active: bool,
	config: mx.Config,
	routing: string,           // context.allocator
	lanes:  matrix_lanes.Lanes, // stays in the frame of specialist_serve
}
spec_matrix_config :: proc(ctx: ^Spec_Context, m: ^Spec_Matrix) -> string // reason; writes nothing
spec_matrix_open :: proc(ctx: ^Spec_Context, m: ^Spec_Matrix) -> string
spec_matrix_run_lane :: proc(m: ^Spec_Matrix, lease: ^Spec_Lease, kind: matrix_lanes.Lane_Kind) -> string // --once
spec_matrix_close :: proc(m: ^Spec_Matrix)
```

* `spec_matrix_config` reads the file with `job_read_config`, parses it and reads the token with
  `os.lookup_env_alloc` to check that it is set, 1 to 16384 visible bytes. Otherwise
  `Matrix access token is unavailable from accessTokenEnvironment`. `spec_matrix_open` reads it again and
  zeroes its copy after `open`. `--cursor` must have 1 to 4096 bytes and no
  control character, the rule of `sync_url`: `invalid --cursor`.
* Routing: `cli.canonical` of `{"body":"","specialistConfig":TEXT,"variables":V,"workflow":W}`, where TEXT is the
  file text as a JSON string and V defaults to `{}`.
* The lanes' notes go to standard error through `spec_matrix_note_to`, which never waits for its reader, so a
  lane can always be joined while the lease is held. One lane at a time takes the stream: the lock is tried 10
  times, a millisecond apart, and a lane that cannot get it drops the line. The descriptor first gets
  `F_SETNOSIGPIPE`, so that a closed reader is a refused write and no signal, and is then made nonblocking.
  Nothing is written unless both hold. A refused write ends the line. Both settings are then put back, flags
  first; an interrupted flag call is made at most 4 times. No signal handler is touched.
* `spec_matrix_run_lane` starts one lane with `once`, then loops: `flowrun.darwin_wait(nil, 100)`, renew the lease,
  on a signal `transport.cancel`. It joins and returns the halt text. HTTP can take longer than the 5 s lease, so it must not run on the main thread.

Changes in `specialist_exec_darwin.odin`:

* `specialist_serve`: with `--mock-scenario`, `spec_transport_reason` stays as it is. Without it, use
  `spec_matrix_config`. The check runs before the store is created.
* `--once` with Matrix skips `spec_queued_work` in the preflight, because new jobs arrive later. After the lease,
  orphans and signals: settle cancels, intake lane, `spec_queued_work`, `spec_queued_pass`, settle cancels, delivery lane. A
  fatal preflight starts and sends nothing, and a broken run ends the pass. Delivery
  runs also when a job failed, so that the room hears of it; the first reason is reported and the exit code is 1. After an intake failure nothing else runs.
* Fill `continuations`, `acceptedInbound` and `deliveries` from the lanes. Without Matrix the reply is unchanged.
* Continuous: open and start both lanes before `spec_service`, close them after it and **before** `release_lease`.
  If a start fails, close everything and return `out of memory`.
* `spec_prepare` passes the text `body` of an unbound payload to `job_admit_workflow`.
* `spec_run`: on success pass `flowrun.result_bytes` as `answer`. It is the raw text of the last node, copied at
  `odin/flowrun/run.odin:619`. Post nothing if it is blank, not valid UTF-8 or contains U+0000. Cut it to 8192 bytes
  at a character boundary and add `...` when cut.

`specialist_service_darwin.odin`: `spec_service` gets `m: ^Spec_Matrix`. In each iteration, right after the signal
check, `halted(&m.lanes)` other than `None` returns its text. A running job is not cancelled by a halt; it ends first.
Commits of a lane change `PRAGMA data_version` of the main connection, so new jobs and `/cancel` are noticed within 100 ms.

`specialist_jobs_darwin.odin`: `job_admit_workflow` and `job_admit_once` get `message: ^Job_Message = nil`:

```odin
Job_Message :: struct {text: string, refused: bool, memory: mem.Allocator} // memory is a test seam
```

`job_admit_once` first compiles the verified bytes as today. With a message it calls `cli.fill_message`; if something
was filled it releases the first plan and compiles the new text. If that fails, `refused` is set and the reason is
`the message is blank, or longer than 4096 bytes`. The job then waits, visible on stderr, and its sender can cancel it. It is
never cut: half an instruction is dangerous for a full access agent. A body that cannot be decoded or filled is a lack of
memory: it ends the preflight, also when refused jobs are skipped, and nothing is launched.

`odin/specialistcli/message.odin`:

```odin
MESSAGE_PLACEHOLDER :: "{{message}}"
// Replaces the text of each literal node that is exactly the placeholder. source is a workflow that already compiled.
fill_message :: proc(source, message: string, out: ^strings.Builder) -> (filled: bool, ok: bool)
```

It works on canonical text: walk `nodes` with `json_elements`, and for `kind` `literal` and `text` equal to the
placeholder write everything up to the text value, the message with `write_string`, and go on after it. The values are
slices of the document, so their offsets come from the pointers. The message is data: it cannot add nodes or keys.

## 11. Ownership and failure

| Object | Owner | Released |
| --- | --- | --- |
| `Spec_Matrix`, `Lanes` | frame of `specialist_serve` | `spec_matrix_close`, after both threads are joined |
| lane thread | main thread | `join`: `thread.destroy` waits, then frees |
| thread argument `Lane_Work {lanes: ^Lanes, kind, once}` | passed by value with `create_and_start_with_poly_data` | `// lifetime:` the frame outlives the join |
| lane store and client | opened and closed by the main thread, used only by the lane between | `close` |
| token | `Lanes.token` | `secret.destroy` after the joins. Both lanes only read it |
| report texts | `Lane.first`, `second`, context allocator | `close` |

Start the threads without an `init_context`. `core/thread/thread_unix.odin:52` then destroys their temporary allocator at the end. No procedure returns a temporary text out of a guard. Named results are not assigned in a `defer`.

| Failure | Effect |
| --- | --- |
| crash before the accept commit | the page is read again, nothing is lost |
| crash after it | the position is stored with the jobs |
| crash between begin and settle | the row is `delivering`; after 60 s it is sent again with the same id, for at most 20 minutes from that begin |
| unknown result, then the server refuses connections or answers 503 or 401 | the 20 minutes go on, then the row is `uncertain` |
| position moved (second service) | nothing written, read again |
| store failure in a lane | `Halt.Store`, exit 1 |
| lease lost | the main loop ends, the lanes stop. A late settle is fenced, a late accept fails the position check |
| second lane cannot start | the first is cancelled and joined |
| signal during a long poll | main loop ends, `stop` cancels the request; accepted jobs stay queued, open sends stay in the store |
| `reconcile` without arguments while a send is stale | it becomes `uncertain`, as for every fenced row |

## 12. Quint and Lean

**Quint** `odin/specialist/matrix.qnt`, module `specialist_matrix`. State: `events` (count on the server), `position`,
`fetched` (none, or old and new position of a page in flight), `runs` (event to number of jobs), one send with
`state`, `generation`, `attempt` (generation of the request in flight), `posted` (set of transaction ids at the server), the first-sent row as `first`, `latched` and
`expired`, plus `op` and `outcome`. At most 3 events and 3 generations.

Two ghost variables describe the truth without the first-sent row: `unknown` becomes true when an attempt settles as
`Unknown`, or when a stale attempt is superseded by a new `begin`, and `late` becomes true when 20 minutes pass after that. No admission or settle decision reads them. If the
invariant used `first` or `expired`, deleting the row too early would hide the fault.

Actions: `arrive`, `fetch`, `accept`, `rival_accept` (another process moves the position), `crash`, `begin`,
`settle(Sent|Retry|Halt|Refused|Unknown)`, `stale`, `expire` (20 minutes pass: `expired` if `first`, `late` if `unknown`).
`Sent` needs a post by this attempt, `Unknown` and `stale` may or may not have one, `Retry`, `Halt` and `Refused` have none.
`begin` without a first-sent row sets `first`, `latched = false`, `expired = false`; with one it sets `latched`.

Invariants: `runs` is at most 1 for each event; every event up to `position` has run once; `posted` has at most one element; a
settle with an old generation changes nothing; `begin` never starts an attempt while `unknown` and `late` are both true, whatever known failures came in between.

Witness runs: `accept_run`, `rival_run`, `crash_run`, `unknown_then_sent_run`, `late_settle_run`, `expired_run`,
`unknown_retry_expired_run` (begin, Unknown, begin, Retry, expire, begin ends as `uncertain`), `crash_retry_expired_run` (the same with
`stale` for Unknown) and `known_retry_run` (begin, Retry, expire, begin is admitted).
`odin/specialist/matrix_replay/main.odin` replays the traces and takes every decision from `matrix_page_admit`, `matrix_send_admit`,
`matrix_send_next` and `matrix_settle_admit`, in the style of `service_replay`. Its mutant `SPECIALIST_MUTANT=blind_position` ignores
`equal` and must end with `STATE_MISMATCH` on `rival_run`.

**Lean**: none. The decisions are small finite tables, and the only arithmetic (`matrix_backoff_ms`) is checked over its
whole relevant range by a native test. The proofs in `Specialist.lean` are not affected.

## 13. Acceptance tests

Expected values come from this document, the Matrix specification or Python's `hashlib`, never from production output.
Fixed values, computed with Python:

* `matrix_task_id("$one")` = `matrix-c4d49a215ddc1f918ab02580802df054593a0ae905e76c54`
* `deterministic_id({"acc","@u:x","!r:x",""})` = `9ebdf85a9461276fcd53cd6944d9984e822b54845c07eb59b46de34df833574b`
* `matrix_position_key("https://matrix.example.test","@bot:x","!r:x")` = `matrix:a9ac2db25a53e70c1969947a5e9e36cf1888a261ecf5ff4ce8883f139905ae13`

### 13.1 Native

`odin/specialist/matrix_test.odin`, 4 tests (package 16 → 20):
`routes_use_the_first_word` (`/STATUS`, leading space, `/statusx` is work, cancel target), `pages_need_the_same_position`,
`send_results_follow_the_table` (all outcomes at ages 0, 1199, 1200, each with and without `was_unknown`), `backoff_is_bounded` (1, 2, 4, 8, 16, 32, 60, 60 s; Retry-After 0, 5, 61, max i64).

`odin/connectors/matrix/matrix_test.odin`, 7 tests:
`configuration_is_checked` (every error; no text contains a value), `urls_are_encoded` (base path; `!r:x` gives `%21r%3Ax`; a slash in an id), `filter_names_only_this_room` (decode and
compare), `pages_keep_only_requests` (own sender, notice, edit, other room, blank, U+0000, state event, thread, order), `long_bodies_are_cut_at_a_character` (32769 times `あ`), `bad_pages_are_refused` (no `next_batch`,
array, bad UTF-8, 4097 bytes), `receipts_are_checked`.

`odin/specialisthost/matrix_darwin_test.odin`, 9 tests (package 6 → 15):

1. `page_and_position_commit_together`: two events; four rows of facts; a stale `old` gives `.Conflict` and changes no row.
2. `known_events_are_skipped`: the same page again; versions and row counts are equal.
3. `control_is_scoped`: another sender, thread or room sees nothing and cancels nothing; one outbox row per control request.
4. `older_store_keeps_its_position`: drop the five new objects, open with `.Read`; `get_cursor` still finds the mock position; `.Write` restores all seven.
5. `routing_keeps_the_body`: quotes, line break, non-ASCII and `1.50` in the variables survive; a second call returns nothing.
6. `heads_keep_order`: an `uncertain` row blocks its task only; foreign room and CLI rows are never returned.
7. `old_generation_cannot_settle`: begin, make it stale, begin again; settling the first gives `.Delivery_Fence`.
8. `unknown_sends_expire`. The test moves `next_retry_at`, `stale_after` and `first_sent_at` into the past with SQL.
   * Unknown, begin: same `txn`. With `first_sent_at` 21 minutes ago the next begin finds nothing, `expired` is 1, the row is `uncertain`.
   * Unknown, begin, Retry: `retryable_failure`, and `first_sent_at` is still the first value. 21 minutes ago: begin gives `uncertain`.
   * Unknown, begin, then `first_sent_at` 21 minutes ago while in flight: settling with Retry, and in a second row with Halt, gives `uncertain` directly.
   * Begin, stale, begin, Retry: `first_sent_at` is still that of the attempt that never settled.
   * Begin, Retry without an unknown attempt: no first-sent row. With `created_at` 21 minutes ago the next begin finds the send and `latched` is 0.
9. `answer_is_posted_once`: the completed row of a Matrix job has the answer; that of a CLI job is unchanged.

`odin/specialistcli`, 1 test (8 → 9) `message_fills_only_whole_literals`: text with quotes and `"},{"id":"x"`,
a partial placeholder, an agent node, no placeholder.

`odin/connectors/registry`: extend `shipped_table_is_valid` (find `matrix`) and `bad_tables_grant_nothing`
(`configured_host` with a host, with `any_host`, without a header). Its count stays 2.

### 13.2 `tests/matrix/check.py`

`model <replay> <mutant> <dir>` runs the witnesses and 50 random traces. Each witness is read once and compared state by
state (action, argument, `posts`, outcome, position, send state) with its run in `matrix.qnt`, written out in the script.
Every replay, named and random, must exit 0 with exactly `replay ok <states of the trace>`. The mutant must exit 1 with
exactly `STATE_MISMATCH step 7 field outcome` on the rival witness.

Both Matrix scripts refuse optimized Python before any work. `mutations.py` runs both refusal probes inside its job
record, so `jobs.json` holds their exits even when one is refused. A driver is terminated, waited for, killed and waited for
again, whether or not a signal was taken; an unconfirmed exit keeps the case's own failure as the cause, and no further
case starts. A failure report that holds the driver, fixture or environment token is withheld.

`run <driver> <noko> <dir>` uses the TLS server of `tests/connector_base/server.py`, `Pki` and the fixtures of
`tests/specialist_lifecycle/check.py`. The driver (`tests/matrix/driver/main.odin`) reads a JSON file with the
configuration text, port, CA, root, routing, position and mode, reads the token from standard input, fills `Test_Setup` and runs the lanes: `once-intake`, `once-delivery`, or
`serve` until SIGTERM. The Python server is the authority for what was sent. Python reads the store itself with `sqlite3`.

| Case | Expectation |
| --- | --- |
| `first_start` | a page with two messages: no task, position stored, note; the next page gives a job |
| `message_to_job` | exact method, path, decoded filter, `since`, Bearer header; task, payload, metadata |
| `control` | `/status` and `/cancel` answered as `m.notice` in the thread |
| `redeliver` | the server posts and closes without an answer, then answers 503, then 200; three requests with the same path and body; one event at the server |
| `unauthorized_send` | 401: exit with the text of `Send_Refused`, the row is `retryable_failure` |
| `sync_refused` | 400 and 302 end the lane with one request; no request reaches the redirect target |
| `outage` | 503 twice, 429 with Retry-After 1, then good; one note for each new problem, the job arrives |
| `foreign_rows` | rows of another room stay `pending`; no request |
| `stop_during_long_poll` | the server holds the answer; SIGTERM ends the driver in less than 5 s |
| `secrets` | the token is in no file below the root, no output and no request but the header |
| `cli_refusals` | real `noko`: missing variable, fixture token, both token fields, http, `https://127.0.0.1`, port 8443, `wrike`; exit 1, no store created, no value quoted. The address rule for names is covered by `verify:connector-base` |
| `cli_message` | real `noko`, no network: Python inserts an accepted, routed job for a workflow with `{{message}}`; `serve --once` without transport completes it, and the newest payload's message is `task T is completed\n\n` and the message |

A real `noko` cannot reach the loopback server, because no command fills `Test_Setup`. The combined path of lanes and
job run in one process is therefore not tested end to end. This is stated in the report, not hidden.

### 13.3 Mutation controls, `tests/matrix/mutations.py`

It works like `tests/specialist_serve/mutations.py`: copy `specialist`, `specialisthost`, `specialistcli`, link
`vendor`, show the clean tree passes, then apply one change at a time. Each must compile and fail its test: exit 1 and
the runner's one summary with exactly that qualified test failed. A crash, trap, signal, timeout or memory-only failure
is no rejection. The clean runs need the complete success summary with every declared, or every named, test.

| Mutant | Change | Failing test |
| --- | --- | --- |
| `position_not_compared` | `matrix_page_admit` returns true | `page_and_position_commit_together` |
| `old_store_replays` | `get_cursor` uses `extensions_present` again | `older_store_keeps_its_position` |
| `no_fence` | `matrix_settle_admit` ignores the generation | `old_generation_cannot_settle` |
| `endless_resend` | `matrix_send_admit` returns true | `unknown_sends_expire` |
| `forget_unknown` | `matrix_send_next` treats `was_unknown` as false | `unknown_sends_expire` |
| `latch_lost` | the conflict branch in `matrix_send_begin` sets `latched=0` | `unknown_sends_expire` |
| `visible_to_all` | the principal leaves out the actor | `control_is_scoped` |

### 13.4 Existing checks that must change

* `tests/specialist_lifecycle/check.py`: `NATIVE_TESTS` becomes `{"odin/specialist": 20, "odin/specialistcli": 9}`. In
  `transport_cases` the calls without a mock now get the texts of section 7. For the two loopback URLs replace `b"not ported"` by
  `b"must be an HTTPS URL"`. The first loop must still show exit 1 and no token.
* `tests/specialist_serve/check.py`: `NATIVE_TESTS` becomes `{"odin/specialist": 20, "odin/specialisthost": 15}`.
* `store_cases` counts tables named `specialist_%`: the first count stays 6 only if the case also drops the two new tables; the second becomes 10.
  Drop `specialist_intake_metadata` and `specialist_matrix_sends` there. The trigger names the first one, so drop `specialist_outbox_recipient` before.

## 14. Task `verify:matrix`

Add it behind `[tasks."verify:specialist-serve"]`, and `"verify:matrix"` directly behind `"verify:specialist-serve"` in `[tasks.test] depends`.

```toml
[tasks."verify:matrix"]
description = "Verify Matrix intake and delivery of noko specialist serve: package boundaries, a Quint model with production replay and a mutant, native tests, loopback TLS lanes, the real CLI without network and source mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/specialist --forbid odin/specialisthost --forbid odin/connectors --forbid odin/cmd --forbid vendor
python -B "$deps" odin/connectors/matrix --require odin/connectors/transport --require odin/connectors/secret --require odin/specialist --forbid odin/connectors/auth --forbid odin/specialisthost --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
python -B "$deps" odin/connectors/registry --forbid odin/connectors/transport --forbid odin/cmd --forbid vendor
python -B "$deps" odin/specialisthost --require odin/specialist --forbid odin/connectors --forbid odin/cmd --forbid vendor/miko
python -B "$deps" odin/specialistmatrix --require odin/connectors/matrix --require odin/connectors/registry --require odin/specialisthost --forbid odin/connectors/auth --forbid odin/flowrun --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
python -B "$deps" odin/cmd/noko --require odin/specialistmatrix
if grep -rn 'Test_Setup' odin/cmd odin/specialistmatrix | grep -v 'odin/specialistmatrix/lanes_darwin.odin'; then echo "a command names the test setup"; exit 1; fi
if grep -rnE 'test[[:space:]]*=' odin/cmd/noko/specialist_matrix_darwin.odin; then echo "a command fills the test setup"; exit 1; fi
.raven/raven quint check odin/specialist/matrix.qnt
odin build odin/specialist/matrix_replay -vet $check_plain -out:"$d/replay"
odin build odin/specialist/matrix_replay -vet $check_plain -define:SPECIALIST_MUTANT=blind_position -out:"$d/replay-mutant"
python -B tests/matrix/check.py model "$d/replay" "$d/replay-mutant" "$d/model"
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in specialist:20 specialisthost:15 specialistcli:9 connectors/matrix:7 connectors/registry:2; do
    package="${row%:*}"; count="${row#*:}"; name=$(basename "$package")
    fixture=$(mktemp -d "$d/$mode/$name-fixture.XXXXXXXX")
    out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$name-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  odin build tests/matrix/driver -vet -o:"$mode" -out:"$d/$mode/driver"
  python -B tests/matrix/check.py run "$d/$mode/driver" "$check_noko" "$d/$mode/run"
done
python -B tests/matrix/mutations.py "$d/matrix-mutations"
'''
```

`open_store` refuses a root below a directory that others can write. If `$d` is below one, use the private directory rule
of `scratch_tmp` in `tests/specialist_serve/mutations.py`.

## 15. Files

New: `odin/specialist/{matrix.odin,matrix_test.odin,matrix.qnt,matrix_replay/main.odin}`,
`odin/connectors/matrix/{config.odin,client.odin,matrix_test.odin}`, `odin/connectors/registry/family_matrix.odin`,
`odin/specialisthost/{matrix_darwin.odin,matrix_darwin_test.odin}`, `odin/specialistmatrix/lanes_darwin.odin`,
`odin/specialistcli/{message.odin,message_test.odin}`, `odin/cmd/noko/specialist_matrix_darwin.odin`,
`tests/matrix/{check.py,mutations.py,driver/main.odin}`.

Changed: `odin/connectors/registry/{registry.odin,registry_test.odin}`,
`odin/specialisthost/{store_darwin.odin,lifecycle_darwin.odin}`,
`odin/cmd/noko/{specialist_exec_darwin.odin,specialist_service_darwin.odin,specialist_jobs_darwin.odin}`,
`tests/specialist_lifecycle/check.py`, `tests/specialist_serve/check.py`, `mise.toml`, and these documents:

* `noko-legacy-specialist-compatibility.md` and `noko-cli-specialist-lifecycle.md`: the loopback rule now holds only with a mock scenario; link here.
* `noko-specialist-serve.md`: outbox rows with a room are delivered; link and room warning.
* `noko-connector-guide.md`: one line about `configured_host`.

Not touched: `flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `vendor/`, `main.odin`.

## 16. Implementation steps

1. Read `AGENTS.md`, the `odin-coding` skill, the shared `odin-safety` skill and guide, and this document. Build-free phase: use only
   `odin check` and `typecheck.py`. Run nothing else, and list every test, model and task as NOT RUN.
2. Write `odin/specialist/matrix.odin` and its tests (section 6). Check the package.
3. Write `matrix.qnt` and `matrix_replay` (section 12). Trace each witness by hand against the replay.
4. Add `configured_host`, `family_matrix.odin` and the registry test rows.
5. Write `odin/connectors/matrix` and its tests (section 7). Build text with `strings.Builder`; write JSON strings with
   an own escape procedure or `core:encoding/json`, never by joining raw text.
6. Extend the schema, add `cursors_present`, change `get_cursor`, split `cancel` (8.1, 8.2). Read every use of `EXTENSION_TABLES`.
7. Write `matrix_darwin.odin` and its tests, then the `answer` parameter (8.2, 8.3). `query` returns at most 6 columns.
8. Write `fill_message` and its test, then the `Job_Message` path (section 10).
9. Write `odin/specialistmatrix` (section 9). Check first that `vendor/odin-http-client` and its TLS binding keep no unguarded
   global state between two clients; if they do, guard `perform` with one mutex only if a long poll does not then block delivery, else stop and report.
10. Wire `cmd/noko` (section 10). Go through each return of `specialist_serve` and show that lanes are joined before stores close and before the lease is released.
11. Write the driver, `check.py` and `mutations.py`. Each mutation text must occur exactly once in its file.
12. Update the existing checks (13.4), `mise.toml` (section 14) and the documents.
13. Run `typecheck.py` and the safety check with the base commit. Repair findings or explain them with `// safety:`.
14. Write `notes/implementation.md`: each test, model and mutant as NOT RUN, and what most likely needs attention.

If time runs out, the order above is also the priority: steps 2 to 7 are useful alone, but step 10 must not be half done.
`--transport-config` keeps its refusal until lanes and wiring are complete.

## 17. Left open

* Wrike and tracker delivery (N40).
* Token storage in `connectors/auth` and a sign-in command. Today the token comes from the environment.
* Homeservers on other ports or private addresses. The shared transport refuses them.
* Fetching messages that a `limited` page left out, with `/messages`.
* Encrypted rooms: their events are ignored.
* An allow list of senders, and several rooms in one service.
* A reply in the room when a message is too long for `{{message}}`. The operator sees it on stderr.
* Several jobs at the same time, `variables` inside `noko-local-v1`, import of a Rust store.
* The four state messages of each job are kept from Rust. A quieter mode would be a new option.

## 18. Assumptions to check in the build phase

* The Matrix specification does not say how long a homeserver remembers transaction ids. 20 minutes is a cautious guess.
  If a server forgets earlier, a message can appear twice; no job runs twice.
* A clock set back lengthens the 20 minutes by the same amount.
* The SQL above was run on synthetic rows with Python's SQLite 3.53.1: the recipient trigger, the head query and its two
  indexes, `json_set` with `1.50`, and the answer update. The shipped SQLite is 3.55.0. `matrix_accept` as a whole was not run, nor was the
  `ON CONFLICT` statement for the first-sent row, which was added in the revision.

## 19. Gekko gaps

None. This slice has no user interface, and no duplicated Emaki or Bukko code was seen in the files read.

## 20. Review record

Review 1 had one P1 finding: a known failure after an unknown attempt deleted the first-sent row, so the 20 minutes
began again. It was right. Corrected with `latched` and `was_unknown` in sections 3, 6, 8, 11, 12 and 13. One detail
differs from the proposal: settle does not write `latched`, because the next begin sets it for every row it finds.
That also covers a crash, where settle never runs. Both non-blocking notes (`--cursor` control characters,
report lists only with `once`) are included. Added while revising: begin reports expired sends, so that a lane
never makes a send `uncertain` without a note.

## 21. Deviations in the implementation

None of these was built or tested.

* **Ghost `unknown` (section 12).** The reviewed rule set it as soon as an attempt goes stale. That breaks the invariant
  for a correct implementation: begin, stale, the same generation settles `Retry`, expire, begin. The ghost is now set
  only when a new `begin` supersedes a stale attempt.
* **`--once` and refused jobs.** The Matrix pass skips a queued job that the preflight refuses, runs the others and
  reports the first reason. Otherwise one too long room message would block every later `--once`.
* **Pause between pages.** A continuous intake lane waits 250 ms after a successful page, so that a server which
  ignores long polling is not asked without a break.
* `registry.valid_host` is no longer private: the Matrix configuration uses it. Opening a lane also requires
  `registry.find` to know the `matrix` family.
* `serve` also refuses `--variables` without the two routing options, and an empty `--workflow`, with
  `serve routing requires --workflow and --specialist-config`, as Rust does.
* The `specialisthost` tests in `verify:matrix` use a fixture directory under `DARWIN_USER_TEMP_DIR`, removed afterwards.
