# Administrator approval of a waiting device

Slice `noko-device-approve`, audit item N15, base `a7b0d28b`. Rust reference: `git show 3c7ee38:crates/services/noko-server/src/passkeys/devices.rs` (also `mod.rs`, `discoverable.rs`, `../passkey_http.rs`). It extends [the device flow](noko-legacy-web-auth-device.md), [the passkey accounts](noko-legacy-web-auth-accounts.md) and [the user commands](noko-local-user-management.md).

## 1. Verified gap

| Fact | Evidence |
| --- | --- |
| A device can start, show its code, poll and cancel. | `odin/webhost/device_darwin.odin:131` |
| Nothing in the product approves one. `approve_device` and `revoke_device` are called only by tests and by the test program `tests/web_auth_device/approve/main.odin`. | `odin/webdevice/local/store_darwin.odin:343,355` |
| An authorized poll hands out a random token that is recorded nowhere. No route accepts it and it has no end. Rust recorded an 8 hour session (`mod.rs`, `SESSION_TTL`, `commit_session`). | `store_darwin.odin:369-392`, `odin/webauth/local/service_darwin.odin:178` |
| The poll does not ask whether the user is still enabled. Rust did (`devices.rs`, `poll_device`). | `store_darwin.odin:374` |
| A waiting device cannot be refused by an administrator: `decide_revoke` needs `.Authorized`. | `odin/webdevice/webdevice.odin:138` |
| The caller reads the clock before it holds the write lock. With one process that is harmless. With a command beside the server, the other process can commit a later second first, and the store then answers 503 because its clock never runs backwards. | `device_darwin.odin:148`, `store_darwin.odin:195` |
| Passkey user names have up to 100 bytes, the device store accepts 64. | `odin/authusers/text.odin:8`, `webdevice.odin:16` |

The audit names `authcli`, `webdevice/local` and `webhost/device_darwin.odin`. A finished sign-in also needs small additions in `webdevice`, `webauth/local` and `authusers/local`. `odin/cmd/noko/main.odin` already forwards every `auth` word (`main.odin:323`) and needs no edit.

## 2. User journey

The server runs with both mounts, and the administrator uses the same private folders:

```text
NOKO_DEVICE_AUTH_ROOT=/private/device noko serve --auth-root ROOT --auth-origin http://localhost:8787
```

1. The device calls `device/start`, shows its 8 character code and polls.
2. `noko auth devices` lists it: ID, code, `waiting`, no user.
3. The administrator compares the code with the device's screen and runs `noko auth approve-device CODE kim`. This prints `Approved device ID for kim`.
4. The next poll answers `{"status":"authorized","token":...,"user":"kim"}` once. The token is a passkey session: `GET /api/v1/auth/status` with `Cookie: noko_session=TOKEN` answers `signed-in` for 8 hours.
5. `noko auth revoke-device CODE|ID` refuses a waiting device, revokes an approval that was not collected, or ends the sign-in of a used device.

### Commands

| Command | Success output | Needs |
| --- | --- | --- |
| `noko auth devices [--output text\|json]` | rows, newest first | device root |
| `noko auth approve-device DEVICE USER` | `Approved device <id> for <user>` | device root, `NOKO_WEB_ORIGIN`, configured passkey root |
| `noko auth revoke-device DEVICE` | `Refused device <id>` for a waiting one, otherwise `Revoked device <id>` | device root |

`DEVICE` is the 8 character code, in either letter case, or the 43 character ID. The length decides. A code selects only waiting devices for approval, and waiting or approved devices for revocation. A used device needs its ID, which the list and the approval print. A code shared by two selectable devices is refused.

Text rows are `ID<TAB>CODE<TAB>STATUS<TAB>USER<LF>`, with an empty last field while waiting. Text is the default. JSON is one line with keys in this order:

```json
{"devices":[{"code":"ABCD1234","expiresAt":1800000300,"id":"...","status":"waiting","user":null}],"truncated":false}
```

`status` is `waiting`, `approved` or `used`. `expiresAt` is the end of the request in Unix seconds and `null` for `used`. A used device is listed for 8 hours and 5 minutes after its start, unless it was revoked. `used` means that the token was collected. A later sign-out is not visible here. Text output reports a cut list on stderr: `noko auth: more devices exist than are shown`.

| Refusal, after `noko auth: ` | Exit |
| --- | --- |
| existing usage messages; `a device is its 8 character code or its 43 character ID` | 2 |
| `NOKO_DEVICE_AUTH_ROOT is required`, `NOKO_DEVICE_AUTH_ROOT must be an absolute directory` | 2 |
| `NOKO_WEB_ORIGIN is required`, `invalid configuration` (approval only) | 2 |
| `device not found, expired or already answered` | 1 |
| `more than one device shows this code, use the device ID` | 1 |
| existing passkey store messages, for example `passkey user or credential not found`, `passkey user is disabled` | 1 |
| `device store unavailable` | 1 |
| `the device was approved but writing the result failed`, `the device was revoked but writing the result failed` | 1 |

No command prints a device secret or token. Neither can: the store holds only a digest of the secret and never the token.

### Differences from Rust

| Rust | Here | Why |
| --- | --- | --- |
| A user approves in the browser with a signed passkey assertion. | An administrator approves on the host. | This is what N15 asks for. The browser path stays open, section 9. The authority is the same as for `auth invite`: write access to the private folder. |
| An approval and its session belong to one passkey. Revoking that key ends both. | They belong to the user. `revoke-user` or `revoke-device` ends them, `revoke-key` does not. | No key takes part in the approval. The user needs no enrolled key. |
| Revocation removes an authorized device, so the poll answers 410. | The poll answers 401 once, then 410. | Existing contract of the device flow. |
| A waiting device cannot be refused. | It can. It becomes `Cancelled` and polls answer 410. | A stranger's request should not stay open for five minutes. |

Limits stay: 300 s request life, 256 open devices, 60 starts per minute, 8 h sessions, 1024 sessions, 43 character tokens.

`approve-device` trims the user name as `invite` and `revoke-user` do. In `Device_Match` the zero value is `Malformed`, so that an unset result selects nothing.

## 3. Invariants

1. A poll releases a token at most once per device. The device row is `Consumed` in the same transaction.
2. A released token has a recorded session with an end, exactly 28800 s after the poll's second. This holds when accounts are mounted (section 9 has the other case).
3. A token answers `signed-in` only if it was released, its device is `Consumed` and not revoked, its user is enabled, and `now < expires_at`.
4. After `revoke-device` or `revoke-user` returned success, no later status request answers `signed-in` for that device. A poll that commits later cannot undo it.
5. A poll that fails for a full session table or a broken store leaves the approval in place, so a retry can finish. A disabled user uses the device up.
6. At most one session row exists per device, also after a crash between the two databases.
7. The administrator commands never make the server answer 503 because of the clock.

### The order between the two databases

The device store and the session database are separate files, so no transaction covers both. The poll holds the device store's write lock for the whole exchange:

1. `BEGIN IMMEDIATE` on the device store, load the row, decide.
2. In its own transaction, delete an earlier session of this device, admit one, insert the new one, commit.
3. Mark the device `Consumed`, commit, return the token.

If the process dies between 2 and 3, a session exists whose token nobody received. The device is not `Consumed`, so that session is not valid, and the next poll replaces it. The opposite order could lose the sign-in. The lock order is always device store, then sessions. The status route holds no lock while it asks the device store, and the commands touch only the device store and `credentials.json`.

## 4. Stored format

No table or column changes, and no version change.

- `devices.status` and `devices.revoked` get one new combination: `Consumed` with `revoked = 1`. An older binary reads it as a finished device.
- `devices.user_name` may now hold 65 to 100 bytes. An older binary refuses such a row, which fails closed.
- `web_auth_sessions.cred_id` holds `device:<device id>` for a device session. A credential ID is base64url and never contains `:`. An older binary finds no such credential, deletes the row and answers `signed-out`.

## 5. Packages and public API

The type-checked core is `core-prototype.patch` in the notes folder. It passed `odin check` in a scratch copy with the base files; nothing was built or run. Add the missing comments when you apply it.

```odin
// odin/webdevice (pure)
USER_MAX :: 100
decide_exchange :: proc(issued: Error) -> (next: Status, revoked: bool, err: Error)
decide_withdraw :: proc(r: Record, now: i64) -> (next: Status, revoked: bool, err: Error)

// odin/webdevice/local, store_darwin.odin
CLOCK_NOW :: min(i64) // read the system clock after the write lock is held
Issuer :: struct {
	issue: proc(data: rawptr, token, device_id, user: string, now: i64) -> wd.Error,
	data:  rawptr,
}
poll :: proc(s: ^Store, id, secret: string, now: i64, issuer := Issuer{}) -> (result: Polled, err: wd.Error)

// odin/webdevice/local, admin_darwin.odin (new)
DEVICE_ROWS_MAX :: 1024
USED_LIST_SECONDS :: 28800 + 300
Device_Row, Device_List
devices :: proc(s: ^Store, now: i64, limit := DEVICE_ROWS_MAX, allocator := context.allocator) -> (list: Device_List, err: wd.Error)
listed :: proc(l: ^Device_List) -> []Device_Row
row_user :: proc(r: ^Device_Row) -> string
release_devices :: proc(l: ^Device_List)
withdraw_device :: proc(s: ^Store, id: string, now: i64) -> (next: wd.Status, err: wd.Error)
signed_in :: proc(s: ^Store, id: string) -> (active, ok: bool)

// odin/authusers/local, passkey_darwin.odin
find_enabled_user :: proc(service: ^Service, name: string, allocator := context.allocator) -> (id: au.Id, err: Error)
check_user :: proc(service: ^Service, user_id: au.Id, allocator := context.allocator) -> (name: string, active: bool, err: Error)

// odin/webauth/local, device_darwin.odin (new)
DEVICE_SUBJECT :: "device:"
Device_Check :: struct {
	signed_in: proc(data: rawptr, device_id: string) -> (active, ok: bool),
	data:      rawptr,
}
issue_device_session :: proc(service: ^Service, token, device_id, user_name: string, now: i64, allocator := context.allocator) -> wa.Error
// service_darwin.odin: one trailing parameter
status :: proc(service: ^Service, token: string, now: i64 = 0, allocator := context.allocator, devices := Device_Check{}) -> (name: string, err: wa.Error)

// odin/authcli, devices_darwin.odin (new)
Device_Match :: enum u8 {Found, Missing, Ambiguous, Malformed}
match_device :: proc(rows: []wdl.Device_Row, selector: string, waiting_only: bool) -> (id: [wd.TOKEN_LEN]u8, match: Device_Match)
render_devices :: proc(rows: []wdl.Device_Row, truncated: bool, output: Output, b: ^strings.Builder)
```

Allowed imports: `authcli` adds `webdevice` and `webdevice/local`. `webhost` composes `webdevice/local` with `webauth/local` through the two callback records, so neither store package imports the other. `authcli` must not import `webhost` or `webauth`. `webdevice` stays pure.

`devicelocal.approve_code` and `withdraw_code` find and change the device under one write lock and one clock reading. They consider the unexpired, unrevoked devices that show the code, waiting ones for approval and waiting or approved ones for withdrawal, and visit live rows only, so the listing limit hides no second match. Each returns the committed ID and a selection of none, one or several. `noko auth approve-device` and `revoke-device` use them for every 8 character code and report a store failure before the selection. `match_device` checks only the shape of the argument there.

### Decisions

| `decide_exchange` input | next | revoked | error |
| --- | --- | --- | --- |
| `None` | Consumed | false | None |
| `Unauthorized` | Consumed | true | Unauthorized |
| `Capacity` | Authorized | false | Capacity |
| `Expired`, `Invalid_Request`, `Store_Unavailable` | Authorized | false | Store_Unavailable |

| `decide_withdraw` record | next | revoked | error |
| --- | --- | --- | --- |
| Pending, `now < expires_at` | Cancelled | kept | None |
| Authorized, `now < expires_at` | Authorized | true | None |
| Consumed, at any time | Consumed | true | None |
| Cancelled, or an open one at or after `expires_at` | kept | kept | Expired |

### Ownership and failure paths

- `Device_List` owns one buffer of `limit` rows, released by `release_devices` with its stored allocator. Rows hold their text inline. The buffer is allocated before the transaction starts, so a failed allocation leaves no open transaction.
- `poll` builds its result in a local that is wiped after the return copy. The issuer borrows token, ID and user for the call only.
- `Issuer.data`, `Device_Check.data` and `Device_Host.accounts` are borrowed. `serve` closes the device host before the accounts on the normal path (`serve_darwin.odin:871-873`), and the defers run in the same order on an early return, because `device_close` is deferred later.
- A failure of the issuer rolls the device store back. A refused user is committed as used and revoked.
- One thread owns the server's stores. No thread is added.
- A status request for a device session with an unmounted device store answers `signed-out` and keeps the row. A failed device lookup answers 503.

## 6. Quint model

The order between two databases with a crash deserves a model. `odin/webdevice/session.qnt` holds it. A lost poll is a poll whose session was stored and whose device commit did not happen. The public API can reproduce that: an issuer that stores the session and then answers `Store_Unavailable`.

```quint
module device_session {
  var op: str
  var inToken: int
  var out: str
  var device: str     // waiting, approved, used, cancelled
  var revoked: bool
  var enabled: bool
  var session: int    // token of the stored row, 0 for none
  var minted: int
  // Ghost history for the invariant.
  var delivered: int
  var withdrawn: bool
  var disabled: bool

  def valid(t: int): bool = t > 0 and session == t and device == "used" and not(revoked) and enabled

  action record(name: str, t: int, result: str, d: str, r: bool, e: bool, s: int, m: int, given: int): bool = all {
    op' = name,
    inToken' = t,
    out' = result,
    device' = d,
    revoked' = r,
    enabled' = e,
    session' = s,
    minted' = m,
    delivered' = given,
    withdrawn' = (withdrawn or (name == "withdraw" and result == "ok")),
    disabled' = (disabled or name == "disable"),
  }

  action init = all {
    op' = "init", inToken' = 0, out' = "ok", device' = "waiting", revoked' = false, enabled' = true,
    session' = 0, minted' = 0, delivered' = 0, withdrawn' = false, disabled' = false,
  }

  action approve: bool = {
    val ok = device == "waiting" and enabled
    record("approve", 0, if (ok) "ok" else "refused", if (ok) "approved" else device,
           revoked, enabled, session, minted, delivered)
  }

  action withdraw: bool = {
    val ok = device != "cancelled"
    record("withdraw", 0, if (ok) "ok" else "refused", if (device == "waiting") "cancelled" else device,
           if (device == "approved" or device == "used") true else revoked, enabled, session, minted, delivered)
  }

  action disable: bool = record("disable", 0, "ok", device, revoked, false, session, minted, delivered)

  action poll: bool =
    if (device == "waiting") record("poll", 0, "pending", device, revoked, enabled, session, minted, delivered)
    else if (device != "approved") record("poll", 0, "expired", device, revoked, enabled, session, minted, delivered)
    else if (revoked or not(enabled)) record("poll", 0, "unauthorized", "used", true, enabled, session, minted, delivered)
    else record("poll", 0, "authorized", "used", false, enabled, minted + 1, minted + 1, minted + 1)

  // The session is stored, then the device commit is lost.
  action pollLost: bool = all {
    device == "approved" and not(revoked) and enabled and minted < 3,
    record("pollLost", 0, "unavailable", device, revoked, enabled, minted + 1, minted + 1, delivered),
  }

  action status(t: int): bool = all {
    t <= minted,
    record("status", t, if (valid(t)) "signed-in" else "signed-out", device, revoked, enabled,
           if (session == t and not(valid(t))) 0 else session, minted, delivered),
  }

  action step = {
    nondet t = 1.to(4).oneOf()
    any { approve, withdraw, disable, poll, pollLost, status(t) }
  }

  val safe = and {
    out == "signed-in" implies (inToken == delivered and not(withdrawn) and not(disabled)),
    valid(session) implies session == delivered,
    device == "used" and not(revoked) implies delivered > 0,
  }

  run signIn_run = init.then(poll).then(approve).then(poll).expect(out == "authorized").then(status(1))
    .expect(out == "signed-in").then(poll).expect(out == "expired")
  run refused_run = init.then(withdraw).then(approve).expect(out == "refused").then(poll).expect(out == "expired")
  run revokedEarly_run = init.then(approve).then(withdraw).then(poll).expect(out == "unauthorized")
    .then(poll).expect(out == "expired")
  run revokedLate_run = init.then(approve).then(poll).then(withdraw).then(status(1)).expect(out == "signed-out")
  run disabledEarly_run = init.then(approve).then(disable).then(poll).expect(out == "unauthorized")
  run disabledLate_run = init.then(approve).then(poll).then(disable).then(status(1)).expect(out == "signed-out")
  run lost_run = init.then(approve).then(pollLost).then(status(1)).expect(out == "signed-out")
    .then(poll).expect(out == "authorized").then(status(1)).expect(out == "signed-out")
    .then(status(2)).expect(out == "signed-in")
  run lostUnseen_run = init.then(approve).then(pollLost).then(poll).expect(out == "authorized")
    .then(status(1)).expect(out == "signed-out").then(status(2)).expect(out == "signed-in")
}
```

`tests/device_approve/replay` reads each witness, performs every step on real stores through the public API and compares `out`. It receives the operation and token number only. `disable` calls `authlocal.revoke_user`, `approve` first asks `find_enabled_user` as the command does. It keeps each minted token through an issuer that copies it and then calls `issue_device_session`. Time advances by one second per step.

Lean is not needed: both new decisions are finite tables, and the native tests list every row. The proof of the old decisions is unchanged.

## 7. Tests

`tests/device_approve/suite/suite_test.odin` (`#+test`, `#+build darwin`, package `device_approve_suite`) uses only public APIs. New tests stay out of `odin/authcli`, `odin/webdevice`, `odin/webdevice/local` and `odin/webauth/local`, because their gates pin exact test lists. The private folder comes from `#config(DEVICE_APPROVE_TEST_ROOT, "")`, and each test creates its own subfolders. Constants: `T = 1_800_000_000` s, `S = 1_000_000_000`, account origin `http://localhost:8787`, device origin `http://127.0.0.1:40001`. The expectations below come from this document's tables, not from the code.

| Test | Steps and expected result |
| --- | --- |
| `decisions_follow_their_tables` | Every row of both tables, with withdrawal at `expires_at - 1` and at `expires_at`. |
| `an_approved_device_gets_a_session_that_ends` | Start `T`, approve `T+1`, poll `T+2`. Status at `(T+2)*S` is `kim`, at `(T+28802)*S - 1` is `kim`, at `(T+28802)*S` is empty. A second poll is `Expired`. Repeat approval with a 100 byte name. |
| `withdrawal_works_in_every_state` | Waiting: `Cancelled`, approval and poll `Expired`. Approved: poll `Unauthorized`, then `Expired`. Used: `Consumed`, and status turns from `kim` to empty. Used and long past its request life: still succeeds. A repeat succeeds. Unknown ID: `Expired`. |
| `a_disabled_user_cannot_finish` | Approve, `revoke_user`, poll `Unauthorized`, then `Expired`, and the device is not listed. A signed-in device turns to signed out after `revoke_user`. A second user stays signed in. |
| `a_lost_exchange_can_be_repeated` | The issuer stores the session, then answers `Store_Unavailable`. The poll fails and the next poll succeeds. Only then ask for the status: the first token gives empty, the second `kim`. An earlier status request would delete the first row and hide a leftover. |
| `a_full_session_table_keeps_the_approval` | Accounts opened with `max_sessions = 1`. Device A signs in. B's poll is `Capacity`. After `logout` of A, B's poll is `Authorized`. |
| `device_sessions_need_their_device_store` | Status without a check is empty, then with the check `kim`: the row was kept. A check that answers `ok = false` gives `Unavailable`. A passkey session row is not affected by the check. |
| `the_list_shows_open_and_used_devices` | Three devices started at `T`, `T+1`, `T+2`: used, approved, waiting. The order is waiting, approved, used. `limit = 2` gives two rows and `truncated`. At `T+301` only `T+2` and the used one remain, at `T+29100` the used one is gone. |
| `the_clock_is_read_under_the_lock` | With `before` and `after` read around `start(CLOCK_NOW)`, the listed `expires_at` lies in `[before+300, after+300]`. An operation at `after - 100` is refused and one with `CLOCK_NOW` succeeds. |
| `failed_allocations_leave_no_transaction` | `devices` with `mem.nil_allocator()` is `Store_Unavailable`, the next call with the heap succeeds. The same for `issue_device_session` followed by a successful one. |
| `selectors_find_one_device` | ID, code, lower case code, unknown code, two rows with one code (`Ambiguous`), waiting only against approved rows, a used row by code (`Missing`), 0, 7, 9 and 42 characters (`Malformed`), a 43 character text with a bad character (`Malformed`). |
| `device_commands_parse_and_render` | Grammar of the three verbs with too few and too many words, `--` before a code that starts with `-`, `--output` accepted for `devices` and refused for the others, unchanged results for the four old verbs. Exact text and JSON for waiting, approved and used rows, a quoted user name and an empty list. |

`tests/device_approve/journey.py` drives the real `noko` over loopback with private folders:

1. Invite `kim`, serve with both mounts, start, list, approve by lower case code, poll, status `signed-in`, revoke by ID, status `signed-out`.
2. Refuse a waiting device by code; poll 410. Approve it again: exit 1.
3. Unknown user, disabled user, unknown device, wrong length, missing and relative device root, missing origin: exact stderr and exit, and the device still polls `pending`.
4. Restart on the same port: a signed-in device stays signed in. Restart without the device root: signed out. Restart with it: signed in again.
5. While one thread polls a waiting device 200 times, run `noko auth devices` 20 times. Require a pending reply or an exact service-unavailable response backed by a matching listener SQLITE_BUSY step, restored timeout and an overlapping command. A held writer must produce that refusal and polling must recover after release. Separately run 20 commands followed by 10 idle polls each on the stock executable and require all 200 pending replies.
6. Neither output nor any file below the two stores contains a secret or token.

### Mutation controls

Each control edits one text in a scratch copy, compiles the suite, and must fail in the named test. A compile error does not count.

| Control | File | Change | Failing test |
| --- | --- | --- | --- |
| `capacity_uses_up` | `webdevice.odin` | `case .Capacity: return .Authorized, false` to `.Consumed, false` | `a_full_session_table_keeps_the_approval` |
| `used_stays_signed_in` | `webdevice.odin` | `return .Consumed, true, .None` to `.Consumed, false, .None` | `withdrawal_works_in_every_state` |
| `poll_ignores_user` | `webauth/local/device_darwin.odin` | `case .Missing, .Disabled: return .Unauthorized` to `case .Disabled: case .Missing: return .Unauthorized` | `a_disabled_user_cannot_finish` |
| `session_ignores_device` | `webauth/local/service_darwin.odin` | `if current {found, active` to `if current \|\| !current {found, active` | `withdrawal_works_in_every_state` |
| `sessions_pile_up` | `webauth/local/device_darwin.odin` | `DELETE FROM web_auth_sessions WHERE cred_id=?1` to `... WHERE cred_id=?1 AND expires_at<0` | `a_lost_exchange_can_be_repeated` |

The Quint model has its own control: in `withdraw`, `(device == "approved" or device == "used")` becomes `device == "approved"`, and `safe` must fail.

## 8. Files and task

New: `odin/webdevice/local/admin_darwin.odin`, `odin/webdevice/session.qnt`, `odin/webauth/local/device_darwin.odin`, `odin/authcli/devices_darwin.odin`, `tests/device_approve/check.py`, `journey.py`, `suite/suite_test.odin`, `replay/main.odin`.

Changed: `odin/webdevice/webdevice.odin`, `odin/webdevice/local/store_darwin.odin`, `odin/authusers/local/passkey_darwin.odin`, `odin/webauth/local/service_darwin.odin`, `odin/webhost/device_darwin.odin`, `odin/webhost/auth_darwin.odin`, one call in `odin/webhost/serve_darwin.odin`, `odin/authcli/cli_darwin.odin`, the `USAGE` constant in `tests/auth_users/cli.py`, three older documents, `mise.toml`.

Append `"verify:device-approve"` to `[tasks.test]` `depends`, and add after `verify:web-auth-device`:

```toml
[tasks."verify:device-approve"]
description = "Verify administrator approval of waiting devices: package boundaries, Quint witnesses with production replay, native tests of both stores and the command, mutation controls, and the real noko serve and noko auth over loopback"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
root=$(python3 -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
trap 'rm -rf "$run"' EXIT
export TMPDIR="$run" TMP="$run" TEMP="$run"
python -B tests/device_approve/check.py
'''
```

## 9. Left open

- **Approval by the user's own passkey** (`login/options` with a `deviceID`) stays 503. It cannot work with the present origins: the device store is pinned to `http://127.0.0.1:PORT`, while passkeys need an HTTPS name or `http://localhost:PORT`, so no page can call both. The page itself is N65.
- **A server with the device root but without accounts** keeps its old contract: an approved poll returns a token that no route accepts. There is no session store to record it in. The existing gate `verify:web-auth-device` pins this.
- The status and logout routes are the only ones that read a session. Guarding other routes is not part of this slice.
- `Consumed` and `Cancelled` rows are never deleted, as before.
- The approval trusts the configured passkey root. If the server uses another `--auth-root`, the poll finds no such user and answers 401.

Gekko gaps and code shared between Emaki and Bukko: none, the slice has no window code.

## 10. Implementation instructions

1. Read the safety skill, then sections 2, 3, 5 and 6 of its guide. Check that `git apply --check` accepts `core-prototype.patch`, and apply it. It covers steps 2 to 6. Review each hunk against this document and write the comments it lacks: one per exported name, plus the lock order at `poll`.
2. `webdevice.odin`: `USER_MAX`, `decide_exchange`, `decide_withdraw`. The older gate replaces the texts `return .Consumed, .Authorized, .None` and `return now < expires_at`, so each must still occur exactly once.
3. `store_darwin.odin`: `begin` returns the time it used, and every operation uses that value after it. Keep `approve_device`, `revoke_device` and all signatures; only `poll` gains a parameter with a default. Remove `set_status` if nothing uses it any more. Correct the package comment, which says that nobody calls the approval.
4. `admin_darwin.odin` and the two procedures in `passkey_darwin.odin`.
5. `webauth/local`: the new file and the branch in `status`. Leave the credential path as it is.
6. `webhost`: `device_open` takes the accounts, `device_handle` passes `CLOCK_NOW` and the issuer, the status route passes the check. A nil device host gives an empty check.
7. `cli_darwin.odin`: add the actions `Devices`, `Approve_Device`, `Revoke_Device`, and `second: string, has_second: bool` to `Command`. A helper `place(command: ^Command, arg: string) -> bool` stores the first word, then the second for `Approve_Device` only, and otherwise reports `too many arguments`. Use it in the literal and the plain branch. After parsing without help, require 0 words for `Users` and `Devices`, 2 for `Approve_Device`, 1 for the rest, or report `invalid arguments`. Allow `--output` for `Users` and `Devices`.
8. The usage line becomes `Usage: noko auth <invite|users|revoke-user|revoke-key|devices|approve-device|revoke-device>`. Print the options line for `Users` and `Devices`. For the device verbs also print `Device commands use the store named by NOKO_DEVICE_AUTH_ROOT.` For approval add `Arguments: <CODE|DEVICE_ID> <USER>`, for revocation `Arguments: <CODE|DEVICE_ID>`, before that sentence. Help needs no environment.
9. In `process_main`, after help, send the device verbs to `run_device(command) -> int`. Move the origin, config and store opening into one private procedure that both paths call, with the same order of errors. The authusers service borrows its root, so the owner of the root string must outlive it: use a struct with a `close` procedure.
10. `devices_darwin.odin`: `run_device` checks the device root first (`admitted_path(root, 1)`), then the selector's shape, then for approval the accounts and `find_enabled_user`, then attaches the store. Use `CLOCK_NOW` for every store call. An ID is used directly. A code is looked up in `devices`. `approve_device` and `withdraw_device` decide again under the lock, so a change in between is refused and not overwritten. Print after the commit. Close the store on every path.
11. `match_device` folds ASCII lower case in the selector only. `render_devices` writes user names with `au.write_json_string` in JSON. `.Pretty`, the zero value, renders text for devices.
12. Write the suite, the replay, `session.qnt` from section 6, `journey.py` and `check.py`. Follow `tests/web_auth_device/gate.py`: `check_modes` for modes, a log per stage, foreground children. Stages: dependency rules of section 5, the suite with its exact count of 12 and fatal bad memory, Quint check, witnesses, invariant and its control, replay of the eight witnesses, the mutation controls, the `noko` build and the journey. Use `scratch_tree` from `tests/launch_profiles/sources.py` for the controls.
13. Update `USAGE` in `tests/auth_users/cli.py`, the usage line in `noko-local-user-management.md:45`, and the open points in `noko-legacy-web-auth-device.md` and `noko-legacy-web-auth-accounts.md`, with a link to this file. Add the mise task.
14. Run the type check. `odin/webhost` and `odin/cmd/noko` cannot be checked in this checkout: `vendor/odin-http-client/.raven/tls` is generated by `build:http-tls`, which is not allowed now. The base fails the same way. Check both in a scratch copy: copy `odin`, `tests` and `vendor/odin-http-client` to `$TMPDIR`, link the other `vendor` folders, and copy a prepared `.raven/tls` from another slice's checkout, read only. This worked for the design. Do not change `vendor/`.
15. In `notes/implementation.md`, list the suite, model, replay, controls and journey as NOT RUN. Likely trouble in the build phase: the Quint syntax, the timing of the 200 polls, and the two older gates that build these packages.
